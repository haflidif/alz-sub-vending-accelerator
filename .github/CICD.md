# `.github/` — CI/CD machinery

The skeleton ships everything CI needs to validate PRs, apply changed
subscription requests on merge, and explicitly deploy shared changes. GitHub
Actions only — **no external runners, no
shared service-principal secrets**. Auth is OIDC →
UAMI federation; every workflow runs inside the operator's tenant.

## Files

| Path | Purpose |
|---|---|
| [`workflows/pr-validate.yml`](workflows/pr-validate.yml) | Runs on every PR. Validates YAML and accelerator contracts, discovers affected subscriptions, then runs Terraform plan or Bicep validate/what-if and posts the preview as a PR comment. |
| [`workflows/apply.yml`](workflows/apply.yml) | Runs on `push` to `main` and `workflow_dispatch`. Automatically deploys changed request YAML files. Shared engine, platform, schema, and delivery changes require an explicit `mode=all` run. |
| [`scripts/discover-subs.sh`](scripts/discover-subs.sh) | Single bash script consumed by **both** workflows. Emits a `matrix` JSON listing every `(sub_path, archetype, name, state_key)` to operate on. |
| [`dependabot.yml`](dependabot.yml) | Weekly updates for GitHub Actions pins, monthly updates for the `terraform/` and `bootstrap/` providers. |
| [`PULL_REQUEST_TEMPLATE.md`](PULL_REQUEST_TEMPLATE.md) | PR description scaffold — change type + per-track checklists. |
| `CODEOWNERS` | **Rendered by `bootstrap/` from `bootstrap/templates/CODEOWNERS.tftpl`** — not in this skeleton checkout. Auto-requests reviews from the operator-chosen team(s) for each path. |

## Trigger matrix

| Event | Workflow | Mode | Selection |
|---|---|---|---|
| `pull_request` to `main` | `pr-validate.yml` | always `changed` | Changed request YAML files, or every request when selected-engine/shared delivery files change |
| `push` to `main` | `apply.yml` | `changed` | Request YAML files changed between `before` and `sha`, unless the same merge contains a shared change. Shared changes emit guidance and select no subscriptions. |
| `workflow_dispatch` (apply) | `apply.yml` | `changed` / `single` / `all` | Operator-selected. `single` needs `sub_path`; `all` re-applies every `landingzones/*/*.yaml`. |

## `discover-subs.sh` — modes

Single source of truth for "which subscriptions does this run touch?"

| Mode | Inputs | Behaviour |
|---|---|---|
| `changed` | `BASE`, `HEAD`, `INCLUDE_SHARED_CHANGES` env vars | Selects changed request YAML files. When `INCLUDE_SHARED_CHANGES=true`, selected-engine, workflow, discovery-script, or schema changes select every request for preview. |
| `single` | `SUB_PATH` env var | Exactly one sub. Accepts either `landingzones/corp/prod-corp-erp-001.yaml` OR the `.yaml`-less stem (`landingzones/corp/prod-corp-erp-001`). |
| `all` | (none) | `find landingzones -mindepth 2 -maxdepth 2 -type f -name '*.yaml'` |

Output written to `$GITHUB_OUTPUT`:
- `matrix=<json>` — `{"include":[{"sub_path":"…","archetype":"…","name":"…","state_key":"…/….tfstate"}]}`
- `count=<int>` — used by downstream jobs as `if: needs.discover.outputs.count != '0'`
- `shared_changed=<bool>` — lets the push workflow explain why no automatic fleet deployment occurred

`state_key` is always `<archetype>/<name>.tfstate`. Production uses it in
`terraform init -backend-config="key=…"`; preview downloads the same blob
into a local snapshot. Per-sub state isolation is enforced here.
Bicep ignores this compatibility field.

`VENDING_ENGINE` must be `terraform` or `bicep`. A change to Terraform
runtime `.tf` files selects all requests in a Terraform repository. A change
to Bicep templates, the request compiler, `platform.json`, or
`default-resource-providers.json` selects all requests in a Bicep repository.
Shared workflows, discovery logic, and the request schema select all requests
for PR preview in either engine.

On a `push` event, `apply.yml` sets `INCLUDE_SHARED_CHANGES=false`. The same
shared changes therefore select no subscriptions after merge. The workflow
publishes a summary directing the operator to run `mode=all` explicitly. This
also blocks co-committed request YAML files from deploying under the changed
shared implementation.

## How the `apply.yml` matrix runs

1. **`discover` job** — runs `discover-subs.sh`, emits the matrix.
2. **`shared-change-notice` job** — on a shared push, records that deployment
   was intentionally deferred and explains how to run `mode=all`.
3. The matching engine job fans out over the matrix, with at most five
   subscriptions in parallel:
   - Logs into Azure via `azure/login@v3` using the deployment UAMI, whose
     only federated credential matches the production environment.
   - Runs the adoption preflight. For requests with `subscriptionId` it checks
     the subscription and claims it with the `vendingrequest` tag. See
     [adopting an existing subscription](../docs/operators/adopt-existing-subscription.md).
   - Terraform initializes the per-sub backend, creates a saved plan, applies
     it, and captures structured outputs and operation events locally.
   - Bicep compiles the YAML request, starts `az deployment mg create`
     asynchronously, and reports the Azure provisioning state every 30
     seconds.

Both engines use the same result gate and publish a job summary plus
`deployment-receipt.json`. A successful Azure deployment alone is not enough:
required subscription identifiers and registration results must be present.
The Bicep gate also checks the AVM's failed-provider and failed-feature outputs.
Terraform failures retain resource addresses from structured operation events.
Failed Bicep deployments are inspected recursively for failed child operations.

After a successful engine run, the gate verifies that the requested resource
providers and features are actually Registered. It waits up to ten minutes
for asynchronous registration before reporting a partial result. Terraform
registration targets come from its applied state, and Bicep targets come from
the compiled parameters or bundled defaults. No registration writes occur in
this verification step. Failed verification is explicit, not treated as
successful configuration.

| Status | Meaning | Operator action |
|---|---|---|
| `Ready` | Engine execution succeeded, required result evidence is valid, and required registrations are complete | Review the receipt before handoff |
| `Partial` | A subscription or completed resource operation exists, but required configuration or evidence is incomplete | Inspect every listed failure; correct inputs or permissions where needed |
| `RetryableFailure` | No completed resources are known and a recognized transient failure occurred | Wait for any in-flight operation, then explicitly retry |
| `TerminalFailure` | No completed resources are known and the error is not recognized as transient, or evidence is invalid | Investigate and correct the cause before rerunning |

Every status except `Ready` fails the job. `retryable` indicates a recognized
transient condition, not permission to retry automatically. Policy, permission,
and template errors require correction. `Partial` does not promise that the
subscription is usable, and a missing subscription ID does not prove that
Azure created nothing.

Receipts contain run/commit identity, lifecycle status, subscription identifiers,
registration checks, and failed resource targets/error codes. They are retained
for seven days with the existing artifact retention policy. This is a per-run
record, not the long-term receipt store or notification integration planned
separately. Raw Terraform outputs/events, state, binary plans, Azure response
bodies, diagnostic messages, and arbitrary tags are not uploaded. Error
messages can contain sensitive provider payloads; use access-controlled
workflow logs and Azure deployment records for those details.

To retry, use **Actions > Apply > Run workflow**, select `main`, set
`mode=single`, and enter the same request path. Keep the request name, alias,
and Terraform state key unchanged. Check that any timed-out Azure deployment
has finished first. The retry reconciles the request normally and requires
production approval; it does not create a new request or bypass the gate.

The `production` GitHub Environment gates every job in this matrix —
required reviewers are configured by `bootstrap/` from
`production_reviewer_user_ids` / `production_reviewer_team_ids`.

## OIDC subject claims (federated credentials)

`bootstrap/` creates separate preview and deployment UAMIs, each with one
federated credential. There is no branch-only credential on either identity:

| Display name | Subject | Used by |
|---|---|---|
| `github-pull-request` (preview UAMI) | `repo:<owner>/<repo>:pull_request` | PR previews |
| `github-env-production` (deployment UAMI) | `repo:<owner>/<repo>:environment:production` | approved production jobs in `apply.yml` |

If you rename `main` or the production environment, both the FIC subject
and the workflow YAML must change in lock-step.

## Required repo variables

`bootstrap/` writes these as Actions repository variables on the seeded
repo:

| Variable | Source | Used by |
|---|---|---|
| `AZURE_PREVIEW_CLIENT_ID` | `azurerm_user_assigned_identity.preview.client_id` | PR login and Terraform preview |
| `AZURE_DEPLOYMENT_CLIENT_ID` (production environment only) | `azurerm_user_assigned_identity.pipeline.client_id` | Production login and Terraform apply |
| `AZURE_TENANT_ID` | Platform sub's tenant ID | `azure/login@v3` + `terraform init -backend-config=tenant_id=` |
| `AZURE_SUBSCRIPTION_ID` | `platform_subscription_id` | `azure/login@v3` + `terraform init -backend-config=subscription_id=` |
| `VENDING_ENGINE` | Selected starter | Workflow routing and discovery validation |
| `ALZ_ROOT_MANAGEMENT_GROUP_ID` | ALZ root management group | Bicep validation, what-if, and deployment scope |
| `AZURE_DEPLOYMENT_LOCATION` | Bootstrap deployment location | Bicep management-group deployment location |
| `BACKEND_RESOURCE_GROUP_NAME` | Terraform only: platform state SA's RG | `terraform init` |
| `BACKEND_STORAGE_ACCOUNT_NAME` | Terraform only: platform state SA name | `terraform init` |
| `BACKEND_CONTAINER_NAME` | Terraform only: runtime state container | `terraform init` |

Plus `AZAPI_RETRY_GET_AFTER_PUT_MAX_TIME=60m` (env-level only, not a
repo variable) — covers slow subscription-alias propagation.

## Read-only previews

Preview has Reader access to the ALZ management group, platform subscription,
and connectivity scope. It has no SubscriptionCreator, Contributor, User
Access Administrator, or state-write grants.

Terraform downloads the current state blob with Storage Blob Data Reader,
uses an ephemeral local backend, and runs `plan -refresh=false -lock=false`.
Missing blobs represent new requests; denied access is an error, not an
empty-state fallback. Local state and saved plans are never uploaded.
Provider auto-registration is disabled in preview.

This is a speculative comparison against saved state, not a drift check.
Terraform can still read data sources during planning. The AVM module's
tenant-scoped subscription aliases cannot reliably be refreshed with Reader
alone. See [the upstream API limitation](https://github.com/hashicorp/terraform-provider-azurerm/issues/27265).
Production always creates a new, fully refreshed remote-state plan after
approval. It never applies the PR plan.

Bicep uses `--validation-level ProviderNoRbac` for both validate and what-if
(Azure CLI 2.76.0 or later), plus a custom role containing only
`Microsoft.Resources/deployments/validate/action` and
`Microsoft.Resources/deployments/whatIf/action`. Preview does not prove the
deployment identity's billing or write permissions. ARM can also leave
new-subscription-dependent resources unevaluated; review what-if diagnostics.

PR workflows can read state, which can contain sensitive data. Restrict
contributors to trusted users, review workflow changes, and do not approve
untrusted fork workflows merely to get a preview.

## Migrate existing identities

Upgrading runtime files does not create identities or change their trusts.
Coordinate this migration in a maintenance window before accepting new
requests:

1. Preserve the existing bootstrap state and inputs. Confirm the source
   handoff is complete (`repository_source_handoff_complete = true`) and no
   `github_repository_file` resources remain managed. Do not reseed files.
2. From an updated accelerator source, review a bootstrap plan using that
   saved state. It must retain `azurerm_user_assigned_identity.pipeline`
   and its billing grants, create the preview UAMI and read-only roles,
   remove the deployment UAMI's branch and PR credentials, remove the
   legacy repository `AZURE_CLIENT_ID`, and set the two new client-ID
   variables. Apply the reviewed control-plane plan.
3. Upgrade the generated workflows and helper scripts through a reviewed
   PR. Until both sides are updated, old previews intentionally fail rather
   than use deployment permissions. Do not restore the old PR credential.
4. Verify the deployment UAMI has only the production-environment trust.
   Check for manually added or organization-level legacy variables and
   credentials too. Grant billing roles only to `uami_principal_id`, never
   `preview_principal_id`.
5. Verify a Terraform state-based plan or Bicep what-if with the preview
   identity. Then run one approved `Apply` on `main`. Never test separation
   by running PR code under the deployment identity.

Keep the production environment restricted to the default branch with
required reviewers. Bootstrap uses an explicit branch policy, so disabling
branch protection does not allow PR refs to enter production. The shipped Apply jobs also restrict execution to
`main`; customized branch/environment names must be updated consistently.
Rolling back workflows must not restore shared identity trust. If necessary,
pause vending until both control-plane and runtime configuration agree.

## Required status checks

`bootstrap/` configures branch protection on the default branch with
two required check contexts (matches `pr-validate.yml` job names exactly):

```
PR Validate / YAML schema validation
PR Validate / PR Validate Result
```

Renaming either job in `pr-validate.yml` requires updating
`branch_protection_required_status_checks` in `bootstrap/terraform.tfvars`
(or directly in the seeded repo's branch protection settings if you don't
re-run `bootstrap/`).

## Dependabot cadence

| Ecosystem | Directory | Schedule |
|---|---|---|
| `github-actions` | `/` | weekly |
| `terraform` | `/terraform` | weekly |
| `terraform` | `/bootstrap` | monthly |

Teams with stricter change-management windows usually slow these
down — see
[Tuning Dependabot cadence](../docs/operators/run.md#tuning-dependabot-cadence).

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `Expected — Waiting for status to be reported` on a PR that doesn't touch `landingzones/` | The `plan` matrix has `count=0` so the job didn't run. The required check `PR Validate Result` should still report. | Confirm the `PR Validate / PR Validate Result` check appears; if not, branch protection is referencing a job name that doesn't exist (rename mismatch). |
| `AADSTS70021: No matching federated identity record found` | The workflow's subject claim doesn't match any FIC on the UAMI. | Re-check `repo:<owner>/<repo>:…` in the FIC vs the workflow's trigger context. If you renamed `main` or the `production` environment, update the FIC. |
| Preview succeeds in PR but `apply` blocks forever | No reviewer has approved the `production` environment. | Settings → Environments → `production` → review the run, or update the environment reviewers in GitHub Settings. |
| The only reviewer cannot approve their own deployment | Self-review prevention is enabled, as intended. | While the job is pending, a repository administrator can select **Start all waiting jobs**, choose the environment, enter an audit comment, and confirm the per-run bypass. |
| `Error: state blob is already locked` | A previous `apply` job died without releasing the lease. | Azure portal → state SA → container → blob → break lease. Or `terraform force-unlock <lock-id>` from a workstation that has access. |
| Preview identity is missing or login fails after an upgrade | Runtime files were upgraded without the control-plane migration | Follow [Migrate existing identities](#migrate-existing-identities); never fall back to the deployment identity |
| `Partial` with `RegistrationIncomplete` | A provider or feature is still registering | Check Azure provider/feature registration and the receipt, then retry the same request explicitly |
| `Partial` with `RegistrationFailed` | A provider or feature registration failed or its state is unknown | Inspect the named provider/feature and correct the cause before retrying |
| `MissingRequiredOutput` or `InvalidDeploymentEvidence` | Required result evidence is missing or malformed | Fix the engine/output contract; do not treat the subscription as Ready |
| `mode=single` workflow_dispatch fails with `not found: …` | `SUB_PATH` doesn't resolve to a real file. | `discover-subs.sh` will append `.yaml` if missing — check the typed path and the actual filename. |

## See also

- [Operator guide](../docs/operators/bootstrap.md) for initial setup
- [Consumer walkthrough](../docs/consumers/first-subscription.md) for your first subscription
- [Bootstrap reference](https://github.com/haflidif/alz-sub-vending-accelerator/blob/main/bootstrap/README.md)
- [`docs/state-storage.md`](../docs/state-storage.md) — backend container + per-sub key
- [GitHub OIDC with Azure](https://docs.github.com/actions/deployment/security-hardening-your-deployments/configuring-openid-connect-in-azure)
