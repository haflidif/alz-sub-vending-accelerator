Set-StrictMode -Version Latest

$script:MarkerTag = 'vendingrequest'

function Invoke-AdoptionArmRequest {
  param(
    [Parameter(Mandatory)] [string] $Method,
    [Parameter(Mandatory)] [string] $Path,
    [System.Collections.IDictionary] $Body
  )
  $token = & az account get-access-token --resource https://management.azure.com/ --query accessToken --output tsv --only-show-errors
  if ($LASTEXITCODE -ne 0 -or -not $token) { throw 'Could not get an Azure Resource Manager token. Check the Azure login step.' }
  $uri = if ($Path -like 'https://*') { $Path } else { "https://management.azure.com$Path" }
  $request = @{
    Method = $Method
    Uri = $uri
    Headers = @{ Authorization = "Bearer $token" }
    SkipHttpErrorCheck = $true
  }
  if ($Body) {
    $request.Body = $Body | ConvertTo-Json -Depth 10
    $request.ContentType = 'application/json'
  }
  $response = Invoke-WebRequest @request
  $content = $null
  if ($response.Content) {
    try { $content = $response.Content | ConvertFrom-Json -AsHashtable } catch { $content = $null }
  }
  [pscustomobject]@{ StatusCode = [int] $response.StatusCode; Content = $content }
}

function Get-AdoptionPlannedResource {
  param(
    [Parameter(Mandatory)] [System.Collections.IDictionary] $Request,
    [Parameter(Mandatory)] [string] $RequestName,
    [Parameter(Mandatory)] [string] $SubscriptionId
  )
  $base = "/subscriptions/$SubscriptionId"
  $planned = [System.Collections.Generic.List[object]]::new()
  $network = $Request['network']
  if ($network -is [System.Collections.IDictionary] -and $network['enabled'] -eq $true) {
    $planned.Add([pscustomobject]@{ Kind = 'Resource group'; Name = "rg-$RequestName-network"; Path = "$base/resourcegroups/rg-$RequestName-network?api-version=2021-04-01" })
  }
  $identity = $Request['managedIdentity']
  if ($identity -is [System.Collections.IDictionary]) {
    $name = if ($identity['resourceGroupName']) { [string] $identity['resourceGroupName'] } else { "rg-$RequestName-identity" }
    $planned.Add([pscustomobject]@{ Kind = 'Resource group'; Name = $name; Path = "$base/resourcegroups/$([uri]::EscapeDataString($name))?api-version=2021-04-01" })
  }
  if ($Request['budget'] -is [System.Collections.IDictionary]) {
    $planned.Add([pscustomobject]@{ Kind = 'Budget'; Name = "$RequestName-monthly"; Path = "$base/providers/Microsoft.Consumption/budgets/$RequestName-monthly?api-version=2023-05-01" })
  }
  $planned.ToArray()
}

function Test-SubscriptionAdoption {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)] [System.Collections.IDictionary] $Request,
    [Parameter(Mandatory)] [string] $RequestName,
    [Parameter(Mandatory)] [string] $RootManagementGroupId,
    [Parameter(Mandatory)] [string] $TenantId,
    [switch] $Claim,
    [scriptblock] $ArmRequest = { param($Method, $Path, $Body) Invoke-AdoptionArmRequest -Method $Method -Path $Path -Body $Body }
  )

  $subscriptionId = [string] $Request['subscriptionId']
  if (-not $subscriptionId) {
    return [pscustomobject]@{ Lifecycle = 'created'; SubscriptionId = $null; ParentManagementGroup = $null; Rerun = $false; Claimed = $false; Errors = @() }
  }

  $errors = [System.Collections.Generic.List[string]]::new()
  $result = [ordered]@{ Lifecycle = 'adopted'; SubscriptionId = $subscriptionId; ParentManagementGroup = $null; Rerun = $false; Claimed = $false }

  $subscription = & $ArmRequest 'GET' "/subscriptions/${subscriptionId}?api-version=2022-12-01" $null
  if ($subscription.StatusCode -ne 200) {
    $errors.Add("Subscription $subscriptionId is not visible to this identity (HTTP $($subscription.StatusCode)). It must exist in this tenant and sit under management group '$RootManagementGroupId'.")
    return [pscustomobject]($result + @{ Errors = $errors.ToArray() })
  }
  if ($subscription.Content['state'] -ne 'Enabled') {
    $errors.Add("Subscription $subscriptionId is '$($subscription.Content['state'])'. Only Enabled subscriptions can be adopted.")
  }
  if ($subscription.Content['tenantId'] -and $subscription.Content['tenantId'] -ne $TenantId) {
    $errors.Add("Subscription $subscriptionId belongs to another tenant.")
  }

  # The subscription must already be inside the ALZ hierarchy. Moving it in
  # from outside is an admin decision, not something a request should do.
  $found = $false
  $url = "/providers/Microsoft.Management/managementGroups/$RootManagementGroupId/descendants?api-version=2023-04-01"
  $seen = [System.Collections.Generic.HashSet[string]]::new()
  while ($url -and -not $found) {
    if (-not $seen.Add($url)) { $errors.Add('Management group descendants paging repeated a page.'); break }
    $page = & $ArmRequest 'GET' $url $null
    if ($page.StatusCode -ne 200) {
      $errors.Add("Could not list descendants of management group '$RootManagementGroupId' (HTTP $($page.StatusCode)).")
      break
    }
    foreach ($item in @($page.Content['value'])) {
      if ($item['type'] -eq 'Microsoft.Management/managementGroups/subscriptions' -and $item['name'] -eq $subscriptionId) {
        $found = $true
        $result.ParentManagementGroup = (([string] $(try { $item['properties']['parent']['id'] } catch { '' })) -split '/')[-1]
        break
      }
    }
    $url = $page.Content['nextLink']
  }
  if (-not $found -and $errors.Count -eq 0) {
    $errors.Add("Subscription $subscriptionId is not under management group '$RootManagementGroupId'. Ask a platform admin to move it into the ALZ hierarchy first.")
  }

  $tags = & $ArmRequest 'GET' "/subscriptions/$subscriptionId/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" $null
  $claimedBy = $null
  if ($tags.StatusCode -eq 200) {
    $tagMap = $(try { $tags.Content['properties']['tags'] } catch { $null })
    if ($tagMap -is [System.Collections.IDictionary]) { $claimedBy = $tagMap[$script:MarkerTag] }
  }
  elseif ($tags.StatusCode -ne 404) {
    $errors.Add("Could not read subscription tags (HTTP $($tags.StatusCode)).")
  }

  if ($claimedBy -and $claimedBy -ne $RequestName) {
    $errors.Add("Subscription $subscriptionId is already adopted by request '$claimedBy'. Retire that request or remove its $($script:MarkerTag) tag first.")
  }
  elseif ($claimedBy -eq $RequestName) {
    $result.Rerun = $true
  }
  else {
    # First adoption: never take over resources that someone else created.
    foreach ($resource in Get-AdoptionPlannedResource -Request $Request -RequestName $RequestName -SubscriptionId $subscriptionId) {
      $probe = & $ArmRequest 'GET' $resource.Path $null
      if ($probe.StatusCode -eq 200) {
        $errors.Add("$($resource.Kind) '$($resource.Name)' already exists in subscription $subscriptionId. Rename or remove it before adoption.")
      }
      elseif ($probe.StatusCode -ne 404) {
        $errors.Add("Could not check $($resource.Kind) '$($resource.Name)' (HTTP $($probe.StatusCode)).")
      }
    }
  }

  if ($Claim -and $errors.Count -eq 0 -and -not $result.Rerun) {
    $body = @{ operation = 'Merge'; properties = @{ tags = @{ $script:MarkerTag = $RequestName } } }
    $patch = & $ArmRequest 'PATCH' "/subscriptions/$subscriptionId/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" $body
    if ($patch.StatusCode -ne 200) {
      $errors.Add("Could not tag subscription $subscriptionId with $($script:MarkerTag) (HTTP $($patch.StatusCode)).")
    }
    else { $result.Claimed = $true }
  }

  [pscustomobject]($result + @{ Errors = $errors.ToArray() })
}

Export-ModuleMember -Function Test-SubscriptionAdoption, Get-AdoptionPlannedResource
