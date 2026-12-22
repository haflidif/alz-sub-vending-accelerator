#Requires -Version 7.2
# Checks that an adopted subscription is safe to manage before preview or
# deployment. Does nothing for requests that create a new subscription.
# With -Claim (deployment only), tags the subscription with the
# vendingrequest marker so retries and other requests can tell who owns it.
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $RequestPath,
  [Parameter(Mandatory)] [string] $RootManagementGroupId,
  [Parameter(Mandatory)] [string] $TenantId,
  [switch] $Claim
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SubscriptionAdoption.psm1') -Force
if (-not (Get-Module -ListAvailable powershell-yaml)) {
  Install-Module powershell-yaml -RequiredVersion 0.4.12 -Scope CurrentUser -Force
}
Import-Module powershell-yaml

$request = Get-Content -LiteralPath $RequestPath -Raw | ConvertFrom-Yaml
if ($request -isnot [System.Collections.IDictionary]) { throw "$RequestPath is not a YAML mapping." }
$requestName = [System.IO.Path]::GetFileNameWithoutExtension($RequestPath)

$result = Test-SubscriptionAdoption -Request $request -RequestName $requestName `
  -RootManagementGroupId $RootManagementGroupId -TenantId $TenantId -Claim:$Claim

if ($env:GITHUB_OUTPUT) { "lifecycle=$($result.Lifecycle)" | Add-Content -LiteralPath $env:GITHUB_OUTPUT }
if ($result.Lifecycle -eq 'created') {
  Write-Host "$requestName creates a new subscription. No adoption checks needed."
  return
}

$summary = @(
  '## Existing subscription adoption', '',
  '| Field | Value |', '| --- | --- |',
  "| Request | $requestName |",
  "| Subscription ID | $($result.SubscriptionId) |",
  "| Current management group | $($result.ParentManagementGroup) |",
  "| Previously adopted by this request | $($result.Rerun) |",
  "| Marked as adopted in this run | $($result.Claimed) |"
)
if ($result.Errors.Count -gt 0) {
  $summary += @('', '### Adoption blocked', '')
  $summary += @($result.Errors | ForEach-Object { "- $_" })
}
if ($env:GITHUB_STEP_SUMMARY) { $summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY }
$summary | Write-Output
foreach ($message in $result.Errors) { Write-Host "::error::$message" }
if ($result.Errors.Count -gt 0) { throw 'Existing subscription adoption checks failed.' }
