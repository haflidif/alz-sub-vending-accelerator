$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repositoryRoot = Resolve-Path (Join-Path $PSScriptRoot '../..')
Import-Module (Join-Path $repositoryRoot '.github/scripts/SubscriptionAdoption.psm1') -Force

function Assert-Equal {
  param($Expected, $Actual, [string] $Message)
  if ($Expected -ne $Actual) { throw "$Message Expected '$Expected', got '$Actual'." }
}

$sub = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
$tenant = '11111111-1111-1111-1111-111111111111'

function New-Responder {
  param([hashtable] $Overrides = @{}, [System.Collections.Generic.List[string]] $Calls)
  $routes = @{
    "GET /subscriptions/${sub}?api-version=2022-12-01" = @{ StatusCode = 200; Content = @{ state = 'Enabled'; tenantId = $tenant } }
    'GET /providers/Microsoft.Management/managementGroups/alz/descendants?api-version=2023-04-01' = @{ StatusCode = 200; Content = @{
        value = @(@{ type = 'Microsoft.Management/managementGroups'; name = 'alz-corp'; properties = @{ parent = @{ id = '/providers/Microsoft.Management/managementGroups/alz' } } })
        nextLink = 'https://management.azure.com/page2' } }
    'GET https://management.azure.com/page2' = @{ StatusCode = 200; Content = @{
        value = @(@{ type = 'Microsoft.Management/managementGroups/subscriptions'; name = $sub; properties = @{ parent = @{ id = '/providers/Microsoft.Management/managementGroups/alz-online' } } }) } }
    "GET /subscriptions/$sub/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" = @{ StatusCode = 200; Content = @{ properties = @{ tags = @{ team = 'x' } } } }
    "GET /subscriptions/$sub/resourcegroups/rg-app-network?api-version=2021-04-01" = @{ StatusCode = 404; Content = $null }
    "GET /subscriptions/$sub/providers/Microsoft.Consumption/budgets/app-monthly?api-version=2023-05-01" = @{ StatusCode = 404; Content = $null }
    "PATCH /subscriptions/$sub/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" = @{ StatusCode = 200; Content = @{} }
  }
  foreach ($key in $Overrides.Keys) { $routes[$key] = $Overrides[$key] }
  {
    param($Method, $Path, $Body)
    $key = "$Method $Path"
    $Calls.Add($key)
    if (-not $routes.ContainsKey($key)) { throw "Unexpected ARM call: $key" }
    [pscustomobject]$routes[$key]
  }.GetNewClosure()
}

function Invoke-Adoption {
  param([hashtable] $Overrides = @{}, [switch] $Claim, [hashtable] $Request)
  $calls = [System.Collections.Generic.List[string]]::new()
  if (-not $Request) {
    $Request = @{ archetype = 'corp'; subscriptionId = $sub; network = @{ enabled = $true }; budget = @{ amount = 10 } }
  }
  $result = Test-SubscriptionAdoption -Request $Request -RequestName 'app' -RootManagementGroupId 'alz' `
    -TenantId $tenant -Claim:$Claim -ArmRequest (New-Responder -Overrides $Overrides -Calls $calls)
  [pscustomobject]@{ Result = $result; Calls = $calls }
}

try {
  $created = Invoke-Adoption -Request @{ archetype = 'corp' }
  Assert-Equal 'created' $created.Result.Lifecycle 'Requests without subscriptionId must create.'
  Assert-Equal 0 $created.Calls.Count 'Creating requests must not call Azure.'

  $ok = Invoke-Adoption -Claim
  Assert-Equal 'adopted' $ok.Result.Lifecycle 'Lifecycle must be adopted.'
  Assert-Equal 0 $ok.Result.Errors.Count "Clean adoption must pass: $($ok.Result.Errors -join '; ')"
  Assert-Equal 'alz-online' $ok.Result.ParentManagementGroup 'Paged descendants must find the parent.'
  Assert-Equal $true $ok.Result.Claimed 'Claim must tag the subscription.'

  $preview = Invoke-Adoption
  Assert-Equal $false $preview.Result.Claimed 'Preview must never write tags.'
  Assert-Equal 0 @($preview.Calls | Where-Object { $_ -like 'PATCH *' }).Count 'Preview must not PATCH.'

  $rgExists = Invoke-Adoption -Claim -Overrides @{ "GET /subscriptions/$sub/resourcegroups/rg-app-network?api-version=2021-04-01" = @{ StatusCode = 200; Content = @{} } }
  Assert-Equal 1 $rgExists.Result.Errors.Count 'Existing network RG must block adoption.'
  Assert-Equal $false $rgExists.Result.Claimed 'Blocked adoption must not claim.'

  $forbidden = Invoke-Adoption -Overrides @{ "GET /subscriptions/$sub/providers/Microsoft.Consumption/budgets/app-monthly?api-version=2023-05-01" = @{ StatusCode = 403; Content = $null } }
  Assert-Equal $true ($forbidden.Result.Errors[0] -like '*HTTP 403*') 'Unknown probe results must fail closed.'

  $otherOwner = Invoke-Adoption -Overrides @{ "GET /subscriptions/$sub/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" = @{ StatusCode = 200; Content = @{ properties = @{ tags = @{ vendingrequest = 'other' } } } } }
  Assert-Equal $true ($otherOwner.Result.Errors[0] -like "*already adopted by request 'other'*") 'Another request marker must block adoption.'

  $rerun = Invoke-Adoption -Claim -Overrides @{
    "GET /subscriptions/$sub/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" = @{ StatusCode = 200; Content = @{ properties = @{ tags = @{ vendingrequest = 'app' } } } }
    "GET /subscriptions/$sub/resourcegroups/rg-app-network?api-version=2021-04-01" = @{ StatusCode = 200; Content = @{} }
  }
  Assert-Equal 0 $rerun.Result.Errors.Count 'A rerun must not treat its own resources as conflicts.'
  Assert-Equal $true $rerun.Result.Rerun 'Rerun must be detected.'
  Assert-Equal 0 @($rerun.Calls | Where-Object { $_ -like '*rg-app-network*' }).Count 'Rerun must skip conflict probes.'

  $outside = Invoke-Adoption -Overrides @{ 'GET https://management.azure.com/page2' = @{ StatusCode = 200; Content = @{ value = @() } } }
  Assert-Equal $true ($outside.Result.Errors[0] -like '*is not under management group*') 'Subscriptions outside the ALZ hierarchy must be rejected.'

  $disabled = Invoke-Adoption -Overrides @{ "GET /subscriptions/${sub}?api-version=2022-12-01" = @{ StatusCode = 200; Content = @{ state = 'Disabled'; tenantId = $tenant } } }
  Assert-Equal $true ($disabled.Result.Errors[0] -like "*'Disabled'*") 'Disabled subscriptions must be rejected.'

  $missing = Invoke-Adoption -Overrides @{ "GET /subscriptions/${sub}?api-version=2022-12-01" = @{ StatusCode = 404; Content = $null } }
  Assert-Equal $true ($missing.Result.Errors[0] -like '*not visible*') 'Invisible subscriptions must be rejected.'

  $identity = Get-AdoptionPlannedResource -Request @{ managedIdentity = @{ name = 'id'; resourceGroupName = 'rg-custom' } } -RequestName 'app' -SubscriptionId $sub
  Assert-Equal 'rg-custom' $identity[0].Name 'Custom identity RG must be probed.'

  Write-Host 'Subscription adoption tests passed.' -ForegroundColor Green
}
finally {
  Remove-Module SubscriptionAdoption -ErrorAction SilentlyContinue
}
