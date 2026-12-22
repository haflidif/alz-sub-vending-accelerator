#Requires -Version 7.2
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [ValidateSet('Terraform', 'Bicep')] [string] $Engine,
  [Parameter(Mandatory)] [string] $RequestPath,
  [Parameter(Mandatory)] [string] $ExecutionOutcome,
  [string] $Directory = $Engine.ToLowerInvariant(),
  [string] $ManagementGroupId,
  [string] $DeploymentName,
  [string] $StateKey,
  [ValidateRange(0, 1800)] [int] $RegistrationWaitSeconds = 600
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeploymentResult.psm1') -Force
$response = @{}
$events = @()
$operations = [System.Collections.Generic.List[object]]::new()
$registrations = @()
$evidenceErrors = [System.Collections.Generic.List[string]]::new()
$responseFile = Join-Path $Directory $(if ($Engine -eq 'Bicep') { 'deployment.json' } else { 'vending-outputs.json' })

try {
  if (Test-Path -LiteralPath $responseFile) {
    $response = Get-Content -LiteralPath $responseFile -Raw | ConvertFrom-Json -AsHashtable
    if ($response -isnot [System.Collections.IDictionary]) { throw 'Response is not an object.' }
  }
  else { $evidenceErrors.Add('MissingDeploymentResponse') }
  $eventsFile = Join-Path $Directory 'apply-events.jsonl'
  if ($Engine -eq 'Terraform' -and (Test-Path -LiteralPath $eventsFile)) {
    $events = @(Get-Content -LiteralPath $eventsFile | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
  }
}
catch {
  Write-Warning 'Invalid deployment evidence. Raw response text is not included in the receipt.'
  $response = @{}
  $evidenceErrors.Add('InvalidDeploymentEvidence')
}

# Walk failed nested deployments so a parent DeploymentFailed does not hide
# the failing resource. Persist only IDs, states, and error codes.
if ($Engine -eq 'Bicep' -and $DeploymentName -and $response.properties.provisioningState -ne 'Succeeded') {
  $queue = [System.Collections.Generic.Queue[string]]::new()
  $seen = [System.Collections.Generic.HashSet[string]]::new()
  $seenPages = [System.Collections.Generic.HashSet[string]]::new()
  $queue.Enqueue("/providers/Microsoft.Management/managementGroups/$ManagementGroupId/providers/Microsoft.Resources/deployments/$DeploymentName")
  while ($queue.Count -gt 0) {
    $deploymentId = $queue.Dequeue()
    if (-not $seen.Add($deploymentId)) { continue }
    $url = "https://management.azure.com${deploymentId}/operations?api-version=2022-09-01"
    do {
      if (-not $seenPages.Add($url)) {
        Write-Warning "Repeated deployment operations page for '$deploymentId'."
        $evidenceErrors.Add('InvalidDeploymentEvidence')
        break
      }
      $json = & az rest --method get --url $url --only-show-errors --output json 2>$null
      if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not read deployment operations for '$deploymentId'. Check the Azure deployment record before retrying."
        $evidenceErrors.Add('DiagnosticsUnavailable')
        break
      }
      try {
        $page = $json | ConvertFrom-Json -AsHashtable
        if ($page.value -isnot [array]) { throw 'Invalid operation list.' }
        foreach ($operation in $page.value) {
          $p = $operation.properties
          if ($p.statusMessage -is [string]) {
            try { $p.statusMessage = $p.statusMessage | ConvertFrom-Json -AsHashtable }
            catch { $p.statusMessage = @{ code = 'ChildOperationFailed' } }
          }
          $operations.Add($operation)
          $target = [string] $p.targetResource.id
          if ($p.provisioningState -eq 'Failed' -and $target -match '^/(subscriptions|providers/Microsoft.Management/managementGroups)/.+/providers/Microsoft.Resources/deployments/[^/]+$') {
            $queue.Enqueue($target)
          }
        }
        $url = $page.nextLink
        if ($url -and -not $url.StartsWith("https://management.azure.com${deploymentId}/operations?", [StringComparison]::OrdinalIgnoreCase)) {
          throw 'Unexpected operations continuation URL.'
        }
      }
      catch {
        Write-Warning "Invalid deployment operations for '$deploymentId'."
        $evidenceErrors.Add('InvalidDeploymentEvidence')
        break
      }
    } while ($url)
  }
}

$subscriptionId = if ($Engine -eq 'Bicep') { $response.properties.outputs.subscriptionId.value } else { $response.subscription_id.value }
$parsedId = [guid]::Empty
if ($ExecutionOutcome -eq 'success' -and [guid]::TryParse([string] $subscriptionId, [ref] $parsedId)) {
  try {
    if ($Engine -eq 'Terraform') {
      $stateJson = & terraform "-chdir=$Directory" show -json 2>$null
      if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect Terraform registration evidence.' }
      $state = $stateJson | ConvertFrom-Json -AsHashtable
      $targets = @(Get-TerraformRegistrationTarget $state.values.root_module)
      if ($targets.Count -eq 0) { throw 'Required Terraform registration evidence is missing.' }
    }
    else {
      $parameters = Get-Content -LiteralPath (Join-Path $Directory 'request.parameters.json') -Raw | ConvertFrom-Json -AsHashtable
      $providers = $parameters.parameters.resourceProviders.value
      if ($null -eq $providers) {
        $providers = Get-Content -LiteralPath (Join-Path $Directory 'default-resource-providers.json') -Raw | ConvertFrom-Json -AsHashtable
      }
      if ($providers -isnot [System.Collections.IDictionary]) { throw 'Invalid resource provider configuration.' }
      $targets = @(
        foreach ($provider in $providers.Keys) {
          @{ provider = $provider; feature = $null }
          foreach ($feature in $providers[$provider]) { @{ provider = $provider; feature = $feature } }
        }
      )
    }
    $deadline = [DateTime]::UtcNow.AddSeconds($RegistrationWaitSeconds)
    do {
      $registrations = @()
      if ($targets.Count -gt 0) {
        $providerJson = & az provider list --subscription $subscriptionId --only-show-errors --output json 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot verify resource provider registrations.' }
        $actualProviders = @($providerJson | ConvertFrom-Json -AsHashtable)
        $actualFeatures = @()
        if (@($targets | Where-Object { $_.feature }).Count -gt 0) {
          $featureJson = & az feature list --subscription $subscriptionId --only-show-errors --output json 2>$null
          if ($LASTEXITCODE -ne 0) { throw 'Cannot verify feature registrations.' }
          $actualFeatures = @($featureJson | ConvertFrom-Json -AsHashtable)
        }
        foreach ($target in $targets) {
          if ($target.feature) {
            $name = "$($target.provider)/$($target.feature)"
            $actual = @($actualFeatures | Where-Object { $_.name -eq $name })
            $state = if ($actual.Count -eq 1) { $actual[0].properties.state } else { 'Unknown' }
          }
          else {
            $name = $target.provider
            $actual = @($actualProviders | Where-Object { $_.namespace -eq $name })
            $state = if ($actual.Count -eq 1) { $actual[0].registrationState } else { 'Unknown' }
          }
          $registrations += @{ target = $name; state = $state }
        }
      }
      $pending = @($registrations | Where-Object { $_.state -ne 'Registered' })
      if ($pending.Count -eq 0 -or [DateTime]::UtcNow -ge $deadline) { break }
      Write-Host "$($pending.Count) registration(s) are not complete. Waiting up to $RegistrationWaitSeconds seconds before reporting a partial result."
      Start-Sleep -Seconds 20
    } while ($true)
  }
  catch {
    Write-Warning 'Could not verify required registrations. Check the subscription provider/feature registrations and deployment identity Reader permissions.'
    $evidenceErrors.Add('RegistrationVerificationUnavailable')
  }
}

$result = Get-VendingDeploymentResult -Engine $Engine -RequestPath $RequestPath `
  -ExecutionOutcome $ExecutionOutcome -Response $response -Events $events `
  -Operations $operations.ToArray() -EvidenceErrors $evidenceErrors.ToArray() -Registrations $registrations
if ($Engine -eq 'Bicep') { $result.managementGroupId = $ManagementGroupId }
$receipt = [ordered]@{
  schemaVersion = $result.schemaVersion
  recordedAt = [DateTime]::UtcNow.ToString('o')
  runId = $env:GITHUB_RUN_ID
  runAttempt = $env:GITHUB_RUN_ATTEMPT
  commit = $env:GITHUB_SHA
  deploymentName = $DeploymentName
  stateKey = $StateKey
  elapsedSeconds = $env:BICEP_DEPLOYMENT_ELAPSED_SECONDS
  registrations = $registrations
  result = $result
}
$receipt | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $Directory 'deployment-receipt.json')

function Format-SummaryValue([string] $Value) {
  [System.Net.WebUtility]::HtmlEncode($Value).Replace('|', '&#124;').Replace("`r", ' ').Replace("`n", ' ').Replace('`', '&#96;')
}
$summary = @(
  '## Subscription vending result', '',
  '| Field | Value |', '| --- | --- |',
  "| Engine | $Engine |",
  "| Status | $($result.status) |",
  "| Request | $(Format-SummaryValue $RequestPath) |",
  "| Lifecycle | $(Format-SummaryValue $result.lifecycle) |",
  "| Subscription ID | $($result.subscriptionId) |",
  "| Subscription resource ID | $($result.subscriptionResourceId) |",
  "| Management group | $(Format-SummaryValue $result.managementGroupId) |",
  "| Budget resource ID | $(Format-SummaryValue $result.budgetResourceId) |",
  "| Deployment | $(Format-SummaryValue $DeploymentName) |",
  "| State key | $(Format-SummaryValue $StateKey) |",
  "| Elapsed seconds | $env:BICEP_DEPLOYMENT_ELAPSED_SECONDS |",
  "| Retryable without configuration changes | $($result.retryable) |",
  '', 'A Ready result requires a successful engine run and complete required result evidence.'
)
if ($result.failures.Count -gt 0) {
  $summary += @('', '### Incomplete or failed operations', '', '| Kind | Target | Code |', '| --- | --- | --- |')
  foreach ($failure in $result.failures) {
    $summary += "| $(Format-SummaryValue $failure.kind) | $(Format-SummaryValue $failure.target) | $(Format-SummaryValue $failure.code) |"
  }
  $summary += @('', 'Inspect the receipt and Azure deployment or Terraform logs. Correct permissions, policy, or input errors first.',
    'For transient failures, wait for any in-flight Azure deployment to finish, then run Actions > Apply on main with mode=single and this same request path.',
    'Do not rename the request or delete its Terraform state. Production approval still applies.')
}
if ($env:GITHUB_STEP_SUMMARY) { $summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY }
$summary | Write-Output
if ($result.status -ne 'Ready') { throw "Subscription vending is $($result.status). See deployment-receipt.json and the job summary." }
