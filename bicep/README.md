# Bicep subscription-vending starter

[Documentation index](../docs/README.md) | [Operator guide](../docs/operators/run.md)

This package is the Bicep engine for the subscription-vending accelerator. It
wraps the official Azure Verified Modules pattern
`br/public:avm/ptn/lz/sub-vending:0.8.0` and preserves the repository's existing
YAML subscription contract.

The starter is marked `Available`. The template, request compiler, shared
GitHub Actions routing, discovery, and bootstrap platform rendering have been
validated through a real EA subscription vend and a governed networking and
RBAC deployment.

## Build the template

```powershell
az bicep build --file ./bicep/main.bicep
```

## Compile a request

The compiler combines a YAML request with platform configuration and emits an
ARM deployment parameters file.

```powershell
Install-Module powershell-yaml -RequiredVersion 0.4.12 -Scope CurrentUser
Import-Module ./bicep/SubscriptionVending.Bicep.psm1

New-BicepSubscriptionParameters `
  -RequestPath ./landingzones/sandbox/dev-sandbox-platform-001.yaml `
  -PlatformPath ./bicep/platform.json `
  -OutputPath ./bicep/out/dev-sandbox-platform-001.parameters.json
```

For local testing, copy `platform.example.json` to `platform.json` and replace
its placeholders. Bootstrap is prepared to render `platform.json`
automatically when the Bicep starter is enabled.

`platform.json`, compiled request parameters, and generated ARM templates are
ignored locally.

## Allocate addresses from an IPAM pool

Add `ipamPools` to `bicep/platform.json` as shown in
[platform.example.json](platform.example.json). Map each approved key to the
full resource ID of an existing Azure Virtual Network Manager IPAM pool.
Use the key, not the resource ID, in the request:

```yaml
network:
  enabled: true
  ipam:
    pool: testing
    prefixLength: 24
  subnets:
    app:
      prefixLength: 26
```

This requests 256 IPv4 addresses for the spoke and 64 of those for `app`.
Each subnet inherits the spoke's pool. Use integer prefix lengths from 2 to
29. The compiler checks that all subnets fit in the spoke. Azure determines
whether the pool has enough free space at deployment.

Omit `addressSpace` and subnet `address_prefixes` in IPAM mode. The compiler
rejects raw subnet pool allocations. For static addressing, keep the existing
CIDR fields and omit `ipam` and `prefixLength`. Terraform supports only the
static option. Upgrades preserve `platform.json`, so existing installations
only need to add `ipamPools` if they want to use IPAM.

## Current parity boundary

The compiler currently covers subscription creation, management-group
placement, governed tags, billing-scope selection, resource-provider
registration, subscription- or resource-group-scoped role assignments, one
requested managed identity, one spoke virtual network, hub peering, and one
subscription budget.

Subnet normalization supports one address prefix, service endpoints,
delegation, private endpoint network policies, default outbound access, IPAM
allocations, and custom network security groups with security rules.

The AVM 0.8.0 public subnet type declares multiple prefixes and additional
advanced properties, but its internal sub-vending wrapper does not forward
them to the VNet module. The compiler therefore rejects multiple prefixes and
unsupported subnet properties rather than silently dropping them. Terraform
requests can continue using its AVM's wider subnet contract.

Role-assignment normalization supports principal type, description, relative
resource-group scope, and the conditional-assignment shapes exposed by the
pinned AVM. The shared YAML schema remains extensible for Terraform AVM input,
but the Bicep compiler rejects properties that version 0.8.0 cannot preserve.

The upstream Bicep AVM accepts one budget threshold type per deployment. The
accelerator disables that limited budget path and deploys one subscription
budget through `modules/budget.bicep`, preserving the Terraform starter's
separate actual and forecast notifications.

## Resource provider registration

The Bicep bootstrap wizard offers three choices for explicit registration:

| Choice | `resourceProviders` in `platform.json` | Effect |
|---|---|---|
| Disabled (recommended for new setups) | `{}` | Skips the AVM registration script and its supporting infrastructure. Ensure required providers are registered separately before deploying workloads. |
| Default | Omitted | Registers the standard list in [default-resource-providers.json](default-resource-providers.json). |
| Custom | `{"Microsoft.Network": [], "Microsoft.Storage": []}` | Registers only the selected namespaces. Each array lists optional provider features. |

Default and Custom use an Azure deployment script with supporting identity,
storage and private networking resources. Disabled does not unregister any
providers. Existing configurations without this field still use the standard
list. After repository handoff, edit `bicep/platform.json` in the seeded
repository rather than rerunning bootstrap to change registration.

## Other platform settings

Hub peering defaults `hubNetworkUseRemoteGateways` to `false`. Set it to
`true` in `platform.json` only when the hub VNet has a virtual network gateway
configured for gateway transit. The upstream AVM defaults this setting to
`true`, which causes peering creation to fail for gateway-less hubs.

The wrapper also exposes `existingSubscriptionId` for non-creating validation
and future adoption scenarios. Normal vending leaves it empty and creates a
new subscription alias.

Platform configuration keeps management groups as full resource IDs. The
request compiler passes the final name segment to the AVM because version
0.8.0 currently requires the bare management-group identifier when creating
the subscription association.

## Cloud validation status

The wrapper has been validated at management-group scope against an existing
subscription in an ALZ hierarchy, using `existingSubscriptionId` so no
subscription alias was created.

Cloud validation found and fixed two issues that were not visible during
offline compilation:

- Disabled networking must pass a null VNet name to the upstream module.
- Management-group resource IDs must be normalized to their final name
  segment before association.

The final what-if with platform-managed provider registration produced only
the expected management-group association, subscription tag, and budget
operations. No deployment was applied.

Budget parity was also validated against the existing Sandbox subscription.
The resulting budget contained the expected `actual50`, `actual90`, and
`forecast100` notification thresholds in one resource.

Networking and RBAC parity were validated with a second non-creating what-if.
It produced only the expected network resource group, VNet, subnets, custom
and default NSGs, bidirectional hub peering, resource-group-scoped role
assignment, management-group association, and tag operations. The payload
confirmed the single address prefix, service endpoints, delegation, private
endpoint policies, custom security rules, disabled default outbound access,
role-assignment description, and requested relative scope. No deployment was
applied.
