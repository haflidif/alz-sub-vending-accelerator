#Requires -Version 7.2
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scripts = Join-Path $root '.github/scripts'
Import-Module (Join-Path $scripts 'DeploymentResult.psm1') -Force

function Assert-Equal($Expected, $Actual, [string] $Message) {
  if ($Expected -ne $Actual) { throw "$Message Expected '$Expected', got '$Actual'." }
}

$id = '11111111-1111-1111-1111-111111111111'
$request = 'landingzones/corp/test.yaml'
function New-BicepResponse {
  @{
    properties = @{
      provisioningState = 'Succeeded'
      outputs = @{
        subscriptionId = @{ value = $id }
        subscriptionResourceId = @{ value = "/subscriptions/$id" }
        failedResourceProviders = @{ value = 'No failures' }
        failedResourceProviderFeatures = @{ value = '' }
        budgetResourceId = @{ value = '' }
      }
    }
  }
}
function Get-Result([string] $Engine, [hashtable] $Response, [string] $Outcome = 'success', [array] $Events = @(), [array] $Operations = @()) {
  Get-VendingDeploymentResult -Engine $Engine -RequestPath $request -ExecutionOutcome $Outcome `
    -Response $Response -Events $Events -Operations $Operations
}

$bicep = New-BicepResponse
Assert-Equal 'Ready' (Get-Result Bicep $bicep).status 'Successful Bicep fixture must be Ready.'
foreach ($field in @('failedResourceProviders', 'failedResourceProviderFeatures')) {
  $partial = New-BicepResponse
  $partial.properties.outputs[$field].value = 'Microsoft.Compute,Microsoft.Network'
  $result = Get-Result Bicep $partial
  Assert-Equal 'Partial' $result.status 'Registration failures must fail an otherwise successful deployment.'
  Assert-Equal 2 $result.failures.Count 'Every registration failure must be listed.'
  Assert-Equal $false $result.retryable 'Unexplained registration errors require inspection before retry.'
}
$missing = New-BicepResponse
$missing.properties.outputs.Remove('failedResourceProviders')
Assert-Equal 'Partial' (Get-Result Bicep $missing).status 'Missing registration outputs must not mean success.'
$invalid = New-BicepResponse
$invalid.properties.outputs.failedResourceProviders.value = @()
Assert-Equal 'Partial' (Get-Result Bicep $invalid).status 'Wrong registration output type must not mean success.'
$malformed = New-BicepResponse
$malformed.properties.outputs.failedResourceProviderFeatures.value = 'unknown result <secret-canary>'
Assert-Equal 'Partial' (Get-Result Bicep $malformed).status 'Unexpected registration output text must fail closed.'
$noIdentity = New-BicepResponse
$noIdentity.properties.outputs.subscriptionId.value = 'not-a-subscription'
Assert-Equal 'TerminalFailure' (Get-Result Bicep $noIdentity).status 'Successful deployment without valid identity is not Ready.'
$transient = @{ properties = @{ provisioningState = 'Failed'; error = @{ code = 'ServiceUnavailable' } } }
Assert-Equal 'RetryableFailure' (Get-Result Bicep $transient failure).status 'Transient failures without a subscription must be retryable.'
$terminal = @{ properties = @{ provisioningState = 'Failed'; error = @{ code = 'AuthorizationFailed'; message = 'secret-canary' } } }
$result = Get-Result Bicep $terminal failure
Assert-Equal 'TerminalFailure' $result.status 'Authorization failures require correction.'
Assert-Equal $false (($result | ConvertTo-Json -Depth 20) -match 'secret-canary') 'Raw Azure error messages must not leak.'
$operation = @{
  operationId = 'failed-child'
  properties = @{
    provisioningState = 'Failed'
    targetResource = @{ id = "/subscriptions/$id/resourceGroups/test/providers/Microsoft.Network/virtualNetworks/test" }
    statusMessage = @{ error = @{ code = 'DeploymentFailed'; details = @(@{ code = 'RequestDisallowedByPolicy'; message = 'secret-canary' }) } }
  }
}
$result = Get-Result Bicep (New-BicepResponse) success @() @($operation)
Assert-Equal 'Partial' $result.status 'Failed child operations must block success.'
Assert-Equal 2 $result.failures.Count 'Nested Azure error codes must be retained.'
Assert-Equal $false $result.retryable 'Policy denial is not a transient retry.'
Assert-Equal $false (($result | ConvertTo-Json -Depth 20) -match 'secret-canary') 'Child error payloads must not leak.'

$terraform = @{
  subscription_id = @{ value = $id }
  subscription_resource_id = @{ value = "/subscriptions/$id" }
  management_group_id = @{ value = 'corp' }
}
Assert-Equal 'Ready' (Get-Result Terraform $terraform).status 'Successful Terraform fixture must be Ready.'
$terraform.subscription_lifecycle = @{ value = 'adopted' }
Assert-Equal 'adopted' (Get-Result Terraform $terraform).lifecycle 'Terraform receipts must record adoption.'
$adoptedBicep = New-BicepResponse
$adoptedBicep.properties.outputs.subscriptionLifecycle = @{ value = 'adopted' }
Assert-Equal 'adopted' (Get-Result Bicep $adoptedBicep).lifecycle 'Bicep receipts must record adoption.'
Assert-Equal 'Partial' (Get-Result Terraform $terraform failure).status 'Existing outputs must never hide an apply failure.'
$events = @(
  @{ type = 'apply_complete'; hook = @{ resource = @{ addr = 'module.subscription.azapi_resource.subscription' } } },
  @{ type = 'apply_errored'; hook = @{ resource = @{ addr = 'module.subscription.azapi_resource_action.registration' } } },
  @{ type = 'diagnostic'; diagnostic = @{ severity = 'error'; address = 'module.subscription.azapi_resource_action.registration'; detail = 'ServiceUnavailable secret-canary' } }
)
$result = Get-Result Terraform @{} failure $events
Assert-Equal 'Partial' $result.status 'Successful resources before an apply failure must be represented as partial.'
Assert-Equal $true $result.retryable 'Recognized transient Terraform errors support retry.'
Assert-Equal $false (($result | ConvertTo-Json -Depth 20) -match 'secret-canary') 'Terraform diagnostic payloads must not leak.'
Assert-Equal 'TerminalFailure' (Get-Result Terraform @{} skipped).status 'A skipped apply must not be Ready.'
$stateFixture = @{
  resources = @()
  child_modules = @(@{
    resources = @(
      @{ type = 'azapi_resource_action'; values = @{ action = 'providers/Microsoft.Compute/register'; resource_id = "/subscriptions/$id" } },
      @{ type = 'azapi_resource_action'; values = @{ action = 'register'; resource_id = "/subscriptions/$id/providers/Microsoft.Features/providers/Microsoft.Compute/features/TestFeature" } },
      @{ type = 'azapi_resource_action'; values = @{ action = 'providers/Microsoft.Subscription/rename'; resource_id = "/subscriptions/$id" } }
    )
  })
}
$targets = @(Get-TerraformRegistrationTarget $stateFixture)
Assert-Equal 2 $targets.Count 'Registration targets must be derived recursively without including unrelated actions.'
$result = Get-VendingDeploymentResult -Engine Terraform -RequestPath $request -ExecutionOutcome success -Response $terraform `
  -Registrations @(@{ target = 'Microsoft.Compute'; state = 'Registering' })
Assert-Equal 'Partial' $result.status 'Accepted asynchronous registration is not complete registration.'

$temp = Join-Path ([IO.Path]::GetTempPath()) "vending-result-tests-$([guid]::NewGuid())"
$originalSummary = $env:GITHUB_STEP_SUMMARY
try {
  New-Item -ItemType Directory -Path $temp | Out-Null
  $env:GITHUB_STEP_SUMMARY = Join-Path $temp 'summary.md'
  $responsePath = Join-Path $temp 'deployment.json'
  $receiptPath = Join-Path $temp 'deployment-receipt.json'
  '{"parameters":{"resourceProviders":{"value":{}}}}' | Set-Content -LiteralPath (Join-Path $temp 'request.parameters.json')
  (New-BicepResponse) | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $responsePath
  & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Bicep -Directory $temp -RequestPath $request -ExecutionOutcome success | Out-Null
  $receipt = Get-Content $receiptPath -Raw | ConvertFrom-Json
  Assert-Equal 'Ready' $receipt.result.status 'Writer must persist a successful receipt.'

  $partial = New-BicepResponse
  $partial.properties.outputs.failedResourceProviders.value = 'Microsoft.Network'
  $partial | ConvertTo-Json -Depth 20 | Set-Content $responsePath
  $threw = $false
  try {
    & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Bicep -Directory $temp -RequestPath $request -ExecutionOutcome success | Out-Null
  }
  catch { $threw = $true }
  Assert-Equal $true $threw 'The workflow gate must fail on incomplete configuration.'
  Assert-Equal 'Partial' (Get-Content $receiptPath -Raw | ConvertFrom-Json).result.status 'Partial receipt must be written before failure.'
  Assert-Equal $true ((Get-Content $env:GITHUB_STEP_SUMMARY -Raw) -match 'Microsoft.Network') 'Failed registration must be visible in the summary.'

  '{invalid-json-secret-canary' | Set-Content $responsePath
  $threw = $false
  try {
    & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Bicep -Directory $temp -RequestPath $request -ExecutionOutcome success | Out-Null
  }
  catch { $threw = $true }
  Assert-Equal $true $threw 'Malformed response must fail the gate.'
  Assert-Equal $false ((Get-Content $receiptPath -Raw) -match 'secret-canary') 'Malformed raw responses must not be persisted.'

  # Mock Azure only in this test process. No live Azure resources are queried.
  $global:VendingPreviewTest = @{ blobExists = $false; blobDenied = $false; azCalls = @(); providerState = 'Registered'; featureState = 'Registered'; pages = @{} }
  function global:az {
    $global:VendingPreviewTest.azCalls += ,@($args)
    $global:LASTEXITCODE = if ($global:VendingPreviewTest.blobDenied) { 1 } else { 0 }
    if ($global:VendingPreviewTest.blobDenied) { return }
    if ($args -contains 'rest') {
      $url = $args[[array]::IndexOf($args, '--url') + 1]
      if (-not $global:VendingPreviewTest.pages.ContainsKey($url)) { $global:LASTEXITCODE = 1; return }
      return $global:VendingPreviewTest.pages[$url] | ConvertTo-Json -Depth 20
    }
    if ($args -contains 'provider') {
      return ConvertTo-Json -InputObject @(@{ namespace = 'Microsoft.Compute'; registrationState = $global:VendingPreviewTest.providerState })
    }
    if ($args -contains 'feature') {
      return ConvertTo-Json -InputObject @(@{ name = 'Microsoft.Compute/TestFeature'; properties = @{ state = $global:VendingPreviewTest.featureState } })
    }
    if ($args -contains 'exists') {
      $exists = if ($args -contains 'container') { $true } else { $global:VendingPreviewTest.blobExists }
      return @{ exists = $exists } | ConvertTo-Json
    }
    if ($args -contains 'download') {
      $fileIndex = [array]::IndexOf($args, '--file')
      '{"version":4,"serial":1,"lineage":"test","outputs":{},"resources":[]}' | Set-Content -LiteralPath $args[$fileIndex + 1]
    }
  }
  $preview = Join-Path $temp 'preview'
  New-Item -ItemType Directory -Path $preview | Out-Null
  Copy-Item -LiteralPath (Join-Path $root 'terraform/backend.tf') -Destination (Join-Path $preview 'backend.tf')
  & (Join-Path $scripts 'Initialize-TerraformPreview.ps1') -StorageAccount test -Container test -StateKey test.tfstate -TerraformDirectory $preview
  Assert-Equal $false (Test-Path (Join-Path $preview 'preview.tfstate')) 'New request must not create remote or synthetic snapshot state.'
  & terraform "-chdir=$preview" init -input=false -no-color | Out-Null
  Assert-Equal 0 $LASTEXITCODE 'Local override must initialize without remote backend access.'
  $backend = Get-Content (Join-Path $preview '.terraform/terraform.tfstate') -Raw | ConvertFrom-Json
  Assert-Equal 'local' $backend.backend.type 'Preview must replace, not merge with, the Azure backend.'
  $global:VendingPreviewTest.blobExists = $true
  & (Join-Path $scripts 'Initialize-TerraformPreview.ps1') -StorageAccount test -Container test -StateKey test.tfstate -TerraformDirectory $preview
  Assert-Equal $true (Test-Path (Join-Path $preview 'preview.tfstate')) 'Existing state must be downloaded as a local snapshot.'
  & terraform "-chdir=$preview" plan -input=false -refresh=false -lock=false -no-color | Out-Null
  Assert-Equal 0 $LASTEXITCODE 'Preview must plan from the downloaded snapshot without Azure backend access.'
  Assert-Equal 0 @($global:VendingPreviewTest.azCalls | Where-Object { $_ -contains 'upload' -or $_ -contains 'lease' -or $_ -contains 'create' }).Count 'Preview must never write or lease a remote blob.'
  Remove-Item -LiteralPath (Join-Path $preview 'preview.tfstate')
  $global:VendingPreviewTest.blobDenied = $true
  $threw = $false
  try {
    & (Join-Path $scripts 'Initialize-TerraformPreview.ps1') -StorageAccount test -Container test -StateKey test.tfstate -TerraformDirectory $preview
  }
  catch { $threw = $true }
  Assert-Equal $true $threw 'Denied state access must never become a new-request preview.'
  $global:VendingPreviewTest.blobDenied = $false

  '{"parameters":{"resourceProviders":{"value":{"Microsoft.Compute":["TestFeature"]}}}}' | Set-Content (Join-Path $temp 'request.parameters.json')
  (New-BicepResponse) | ConvertTo-Json -Depth 20 | Set-Content $responsePath
  & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Bicep -Directory $temp -RequestPath $request -ExecutionOutcome success -RegistrationWaitSeconds 0 | Out-Null
  Assert-Equal 'Ready' (Get-Content $receiptPath -Raw | ConvertFrom-Json).result.status 'Confirmed provider and feature registrations must pass.'
  $global:VendingPreviewTest.featureState = 'Registering'
  $threw = $false
  try {
    & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Bicep -Directory $temp -RequestPath $request -ExecutionOutcome success -RegistrationWaitSeconds 0 | Out-Null
  }
  catch { $threw = $true }
  Assert-Equal $true $threw 'Pending features must fail even when AVM reports no failures.'
  $receipt = Get-Content $receiptPath -Raw | ConvertFrom-Json
  Assert-Equal 'Partial' $receipt.result.status 'Registration timeout must produce a partial receipt.'
  Assert-Equal 'Microsoft.Compute/TestFeature' $receipt.result.failures[0].target 'Receipt must name the pending feature.'

  $rootDeployment = '/providers/Microsoft.Management/managementGroups/test/providers/Microsoft.Resources/deployments/root'
  $childDeployment = "/subscriptions/$id/providers/Microsoft.Resources/deployments/child"
  $global:VendingPreviewTest.pages["https://management.azure.com${rootDeployment}/operations?api-version=2022-09-01"] = @{
    value = @(@{ operationId = 'parent'; properties = @{ provisioningState = 'Failed'; targetResource = @{ id = $childDeployment }; statusMessage = '{"error":{"code":"DeploymentFailed","message":"secret-canary"}}' } })
    nextLink = "https://management.azure.com${rootDeployment}/operations?next=2"
  }
  $global:VendingPreviewTest.pages["https://management.azure.com${rootDeployment}/operations?next=2"] = @{ value = @() }
  $global:VendingPreviewTest.pages["https://management.azure.com${childDeployment}/operations?api-version=2022-09-01"] = @{
    value = @($operation)
  }
  $terminal | ConvertTo-Json -Depth 20 | Set-Content $responsePath
  $threw = $false
  try {
    & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Bicep -Directory $temp -RequestPath $request -ExecutionOutcome failure -ManagementGroupId test -DeploymentName root | Out-Null
  }
  catch { $threw = $true }
  Assert-Equal $true $threw 'Failed nested deployments must fail the gate.'
  $receiptText = Get-Content $receiptPath -Raw
  Assert-Equal $true ($receiptText -match 'RequestDisallowedByPolicy') 'Nested child failure codes must survive pagination and recursion.'
  Assert-Equal $false ($receiptText -match 'secret-canary') 'Raw child payloads must not survive sanitization.'
  Assert-Equal 3 @($global:VendingPreviewTest.azCalls | Where-Object { $_ -contains 'rest' }).Count 'Collector must read all pages and failed nested deployments.'

  $global:VendingPreviewTest.featureState = 'Registered'
  $global:VendingPreviewTest.terraformState = @{ values = @{ root_module = $stateFixture } }
  function global:terraform {
    $global:LASTEXITCODE = 0
    return $global:VendingPreviewTest.terraformState | ConvertTo-Json -Depth 30
  }
  $terraform | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $temp 'vending-outputs.json')
  & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Terraform -Directory $temp -RequestPath $request -ExecutionOutcome success -RegistrationWaitSeconds 0 | Out-Null
  Assert-Equal 'Ready' (Get-Content $receiptPath -Raw | ConvertFrom-Json).result.status 'Terraform writer must verify applied registration targets.'
  $events | ForEach-Object { $_ | ConvertTo-Json -Depth 10 -Compress } | Set-Content (Join-Path $temp 'apply-events.jsonl')
  $threw = $false
  try {
    & (Join-Path $scripts 'Write-DeploymentResult.ps1') -Engine Terraform -Directory $temp -RequestPath $request -ExecutionOutcome failure | Out-Null
  }
  catch { $threw = $true }
  Assert-Equal $true $threw 'Terraform failure must fail the writer even with existing outputs.'
  $receiptText = Get-Content $receiptPath -Raw
  Assert-Equal 'Partial' ($receiptText | ConvertFrom-Json).result.status 'Failed Terraform run must retain a partial receipt.'
  Assert-Equal $false ($receiptText -match 'secret-canary') 'Terraform writer must never persist raw diagnostics.'
}
finally {
  $env:GITHUB_STEP_SUMMARY = $originalSummary
  Remove-Item Function:\az -ErrorAction SilentlyContinue
  Remove-Item Function:\terraform -ErrorAction SilentlyContinue
  Remove-Variable VendingPreviewTest -Scope Global -ErrorAction SilentlyContinue
  Remove-Module DeploymentResult -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $temp -Recurse -Force
}
Write-Host 'Deployment result and read-only preview tests passed.'
