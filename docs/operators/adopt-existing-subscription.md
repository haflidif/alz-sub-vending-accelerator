# Adopting an existing subscription

[Documentation](../README.md) | [Run](run.md)

**Audience:** platform operators who want an existing Azure subscription
managed through the vending repository, instead of creating a new one.

Both engines support adoption. Set `subscriptionId` in the request and the
accelerator manages the landing-zone resources (management group placement,
tags, networking, budget, role assignments, and the optional managed
identity) on that subscription. No subscription alias is created.

## Requirements

- The subscription is `Enabled` and belongs to the same Entra tenant as the
  vending identities.
- The subscription is already somewhere under the ALZ root management group.
  Moving a subscription in from outside the ALZ hierarchy is a platform-admin
  task, done before the request is submitted.
- Moving the subscription between child management groups needs role
  assignment write on the subscription. The deployment identity has that only
  when bootstrap granted it User Access Administrator
  (`grant_user_access_administrator`). Otherwise, place the subscription in
  the target management group first.
- No other request in the repository uses the same `subscriptionId`. PR
  validation rejects duplicates.

## Request

```yaml
# landingzones/corp/erp-legacy.yaml
archetype: corp
subscriptionId: abcdef12-3456-7890-abcd-ef1234567890
location: westeurope
owner: erp-platform@contoso.com
workload: Production
```

Adopted subscriptions keep their existing name and billing, so `aliasName`,
`displayName`, and `billingScopeKey` are not allowed. The subscription ID must
be lowercase. Resource names (resource groups, budget, managed identity) use
the request filename, as for a new subscription. `workload` still sets the
environment tag.

## What the pipeline checks

Before the engine runs, a preflight step:

1. Confirms the subscription is visible, enabled, and in the same tenant.
2. Confirms it sits under the ALZ root management group.
3. Reads the `vendingrequest` tag on the subscription:
   - Another request name: the run fails. One request owns a subscription.
   - This request name: a rerun, so the conflict checks are skipped.
   - Missing: the run checks that the resource groups and budget the request
     would create do not already exist. Any existing one fails the run, so
     nothing is overwritten. An unexpected Azure response also fails the run.
4. On apply only, writes `vendingrequest=<request name>` to the subscription
   before deploying. A failed deployment can then be retried safely. Previews
   never write to Azure.

The PR comment states when a request adopts an existing subscription, and the
deployment receipt records `lifecycle: adopted`.

## Differences from created subscriptions

- Tags are merged onto the subscription. Existing tags that are not part of
  the request are kept.
- `NetworkWatcherRG` is not created or managed for adopted subscriptions.
- `vendingrequest` is a reserved tag key. Requests cannot set it in `tags:`.

## Retiring an adopted subscription

Removing the request never cancels an adopted subscription, in either engine.
Landing-zone resources follow the normal
[retirement runbook](retire-subscription.md), but skip the cancellation step
unless the subscription owner asks for it. Tags written by the accelerator
stay on the subscription. Remove the `vendingrequest` tag manually before the
subscription can be adopted by a different request.
