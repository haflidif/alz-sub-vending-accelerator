#Requires -Version 7.2
$ErrorActionPreference = 'Stop'

function Get-AzureErrorCode {
  param([System.Collections.IDictionary] $ErrorObject)
  if (-not $ErrorObject) { return }
  if ($ErrorObject.code -is [string] -and $ErrorObject.code -match '^[A-Za-z][A-Za-z0-9_.-]{0,127}$') {
    $ErrorObject.code
  }
  foreach ($detail in $ErrorObject.details) {
    if ($detail -is [System.Collections.IDictionary]) { Get-AzureErrorCode $detail }
  }
  if ($ErrorObject.error -is [System.Collections.IDictionary]) { Get-AzureErrorCode $ErrorObject.error }
}

function Get-TerraformRegistrationTarget {
  param([System.Collections.IDictionary] $Module)
  foreach ($resource in $Module.resources) {
    if ($resource.type -ne 'azapi_resource_action') { continue }
    $value = $resource.values
    if ($value.action -match '^providers/([^/]+)/register$') {
      @{ provider = $Matches[1]; feature = $null }
    }
    elseif ($value.action -eq 'register' -and $value.resource_id -match '/providers/Microsoft.Features/providers/([^/]+)/features/([^/]+)$') {
      @{ provider = $Matches[1]; feature = $Matches[2] }
    }
  }
  foreach ($child in $Module.child_modules) { Get-TerraformRegistrationTarget $child }
}

function Get-VendingDeploymentResult {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)] [ValidateSet('Terraform', 'Bicep')] [string] $Engine,
    [Parameter(Mandatory)] [string] $RequestPath,
    [Parameter(Mandatory)] [ValidateSet('success', 'failure', 'cancelled', 'skipped')] [string] $ExecutionOutcome,
    [System.Collections.IDictionary] $Response = @{},
    [array] $Events = @(),
    [array] $Operations = @(),
    [string[]] $EvidenceErrors = @(),
    [array] $Registrations = @()
  )

  $failures = [System.Collections.Generic.List[object]]::new()
  $completed = 0
  $subscriptionId = $null
  $subscriptionResourceId = $null
  $provisioningState = $null
  foreach ($code in $EvidenceErrors) {
    $failures.Add(@{ kind = 'Evidence'; target = $Engine; code = $code })
  }
  foreach ($registration in $Registrations) {
    if ($registration.state -ne 'Registered') {
      $code = if ($registration.state -in @('Registering', 'Pending')) { 'RegistrationIncomplete' } else { 'RegistrationFailed' }
      $failures.Add(@{ kind = 'Registration'; target = $registration.target; code = $code })
    }
  }

  if ($Engine -eq 'Bicep') {
    $properties = $Response.properties
    if ($properties -isnot [System.Collections.IDictionary]) { $properties = @{} }
    $provisioningState = $properties.provisioningState
    $outputs = $properties.outputs
    if ($outputs -isnot [System.Collections.IDictionary]) { $outputs = @{} }
    $subscriptionId = $outputs.subscriptionId.value
    $subscriptionResourceId = $outputs.subscriptionResourceId.value
    foreach ($field in @('failedResourceProviders', 'failedResourceProviderFeatures')) {
      $entry = $outputs[$field]
      if ($entry -isnot [System.Collections.IDictionary] -or $entry.value -isnot [string]) {
        if ($provisioningState -eq 'Succeeded') {
          $failures.Add(@{ kind = 'Evidence'; target = $field; code = 'MissingRequiredOutput' })
        }
        continue
      }
      # The pinned AVM emits an empty string or "No failures" on success.
      $value = $entry.value.Trim()
      if ($value -eq '' -or $value -eq 'No failures') { continue }
      $targets = @($value.Split(',', [StringSplitOptions]::RemoveEmptyEntries))
      if ($targets.Count -eq 0) {
        $failures.Add(@{ kind = 'Evidence'; target = $field; code = 'InvalidRegistrationResult' })
      }
      foreach ($target in $targets) {
        $target = $target.Trim()
        if ($target -notmatch '^[A-Za-z0-9_.:/-]+$') {
          $failures.Add(@{ kind = 'Evidence'; target = $field; code = 'InvalidRegistrationResult' })
        }
        else {
          $failures.Add(@{ kind = $field; target = $target; code = 'RegistrationFailed' })
        }
      }
    }
    if ($provisioningState -ne 'Succeeded') {
      $code = if ($provisioningState -in @('Running', 'Accepted', 'Canceled', 'Cancelled')) { 'DeploymentNotComplete' } else { 'DeploymentFailed' }
      $failures.Add(@{ kind = 'Deployment'; target = 'Bicep'; code = $code })
    }
    foreach ($code in @(Get-AzureErrorCode $properties.error)) {
      $failures.Add(@{ kind = 'Deployment'; target = 'Bicep'; code = $code })
    }
    foreach ($operation in $Operations) {
      $p = $operation.properties
      if ($p.provisioningState -eq 'Succeeded') { $completed++; continue }
      if ($p.provisioningState -notin @('Failed', 'Canceled', 'Cancelled')) { continue }
      $target = [string] $p.targetResource.id
      if (-not $target) { $target = [string] $operation.operationId }
      $codes = @(Get-AzureErrorCode $p.statusMessage)
      if ($codes.Count -eq 0) { $codes = @('ChildOperationFailed') }
      foreach ($code in $codes) {
        $failures.Add(@{ kind = 'ChildOperation'; target = $target; code = $code })
      }
    }
  }
  else {
    $subscriptionId = $Response.subscription_id.value
    $subscriptionResourceId = $Response.subscription_resource_id.value
    foreach ($event in $Events) {
      if ($event.type -eq 'apply_complete') { $completed++ }
      if ($event.type -eq 'apply_errored' -or ($event.type -eq 'diagnostic' -and $event.diagnostic.severity -eq 'error')) {
        $target = [string] $event.hook.resource.addr
        if (-not $target) { $target = [string] $event.diagnostic.address }
        if (-not $target) { $target = 'Terraform' }
        # Do not persist diagnostic text: it can contain provider payloads or secrets.
        $failures.Add(@{ kind = 'ResourceOperation'; target = $target; code = 'TerraformOperationFailed' })
        foreach ($code in @('TooManyRequests', 'ServiceUnavailable', 'InternalServerError', 'GatewayTimeout',
          'AnotherOperationInProgress', 'AuthorizationFailed', 'InvalidTemplate', 'InvalidParameter', 'RequestDisallowedByPolicy')) {
          if ([string] $event.diagnostic.detail -match "\b$code\b") {
            $failures.Add(@{ kind = 'ResourceOperation'; target = $target; code = $code })
          }
        }
      }
    }
  }

  $parsedId = [guid]::Empty
  if ($subscriptionId -isnot [string] -or -not [guid]::TryParse($subscriptionId, [ref] $parsedId) -or
      $subscriptionResourceId -isnot [string] -or $subscriptionResourceId -ne "/subscriptions/$subscriptionId") {
    $subscriptionId = $null
    $subscriptionResourceId = $null
    $failures.Add(@{ kind = 'Evidence'; target = 'subscriptionId'; code = 'MissingSubscriptionIdentity' })
  }
  if ($ExecutionOutcome -ne 'success') {
    $failures.Add(@{ kind = 'Execution'; target = $Engine; code = "Execution_$ExecutionOutcome" })
  }

  $retryableCodes = @('RegistrationIncomplete', 'DeploymentNotComplete', 'TooManyRequests',
    'Throttled', 'RetryableError', 'ServiceUnavailable', 'InternalServerError',
    'GatewayTimeout', 'AnotherOperationInProgress')
  $terminalCodes = @('AuthorizationFailed', 'Forbidden', 'InvalidTemplate', 'InvalidParameter',
    'InvalidRequestContent', 'RequestDisallowedByPolicy', 'MissingRequiredOutput',
    'InvalidRegistrationResult', 'InvalidDeploymentEvidence', 'RegistrationFailed')
  $codes = @($failures | ForEach-Object { $_.code })
  $retryable = @($codes | Where-Object { $_ -in $retryableCodes }).Count -gt 0 -and
    @($codes | Where-Object { $_ -in $terminalCodes }).Count -eq 0 -and $EvidenceErrors.Count -eq 0
  $status = if ($failures.Count -eq 0) { 'Ready' }
    elseif ($subscriptionId -or $completed -gt 0) { 'Partial' }
    elseif ($retryable) { 'RetryableFailure' }
    else { 'TerminalFailure' }

  [pscustomobject]@{
    schemaVersion = '1.0'
    engine = $Engine
    request = $RequestPath
    status = $status
    retryable = $retryable
    executionOutcome = $ExecutionOutcome
    provisioningState = $provisioningState
    subscriptionId = $subscriptionId
    subscriptionResourceId = $subscriptionResourceId
    lifecycle = $(if ($Engine -eq 'Bicep') { $Response.properties.outputs.subscriptionLifecycle.value } else { $Response.subscription_lifecycle.value })
    managementGroupId = $(if ($Engine -eq 'Terraform') { $Response.management_group_id.value } else { $null })
    budgetResourceId = $(if ($Engine -eq 'Bicep') { $Response.properties.outputs.budgetResourceId.value } else { $null })
    failures = @($failures.ToArray())
  }
}

Export-ModuleMember -Function Get-VendingDeploymentResult, Get-TerraformRegistrationTarget
