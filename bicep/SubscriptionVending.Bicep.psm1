Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-MapKey {
  param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Map,

    [Parameter(Mandatory)]
    [string] $Key
  )

  return $Map.Contains($Key)
}

function Get-MapValue {
  param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Map,

    [Parameter(Mandatory)]
    [string] $Key,

    $Default = $null
  )

  if (Test-MapKey -Map $Map -Key $Key) {
    return $Map[$Key]
  }

  return $Default
}

function Assert-RequestValue {
  param(
    [Parameter(Mandatory)]
    [bool] $Condition,

    [Parameter(Mandatory)]
    [string] $Message
  )

  if (-not $Condition) {
    throw $Message
  }
}

function Assert-MapKeys {
  param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Map,

    [Parameter(Mandatory)]
    [string[]] $AllowedKeys,

    [Parameter(Mandatory)]
    [string] $Context
  )

  $unsupportedKeys = @($Map.Keys | Where-Object { $_ -notin $AllowedKeys })
  Assert-RequestValue ($unsupportedKeys.Count -eq 0) "$Context contains properties that the Bicep starter does not support: $($unsupportedKeys -join ', ')."
}

function Get-IpamAddressCount {
  param($PrefixLength, [string] $Context)

  Assert-RequestValue (($PrefixLength -is [int] -or $PrefixLength -is [long]) -and
    $PrefixLength -ge 2 -and $PrefixLength -le 29) "$Context.prefixLength must be an integer from 2 to 29."
  return 1 -shl (32 - $PrefixLength)
}

function ConvertTo-BicepNetworkSecurityGroup {
  param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $NetworkSecurityGroup,

    [Parameter(Mandatory)]
    [string] $SubnetName
  )

  Assert-MapKeys `
    -Map $NetworkSecurityGroup `
    -AllowedKeys @('name', 'location', 'tags', 'security_rules') `
    -Context "Subnet '$SubnetName' network_security_group"

  $result = [ordered]@{}
  foreach ($mapping in @(
    @{ Source = 'name'; Target = 'name' }
    @{ Source = 'location'; Target = 'location' }
    @{ Source = 'tags'; Target = 'tags' }
  )) {
    if (Test-MapKey -Map $NetworkSecurityGroup -Key $mapping.Source) {
      $result[$mapping.Target] = $NetworkSecurityGroup[$mapping.Source]
    }
  }

  if (Test-MapKey -Map $NetworkSecurityGroup -Key 'security_rules') {
    $securityRuleMap = $NetworkSecurityGroup['security_rules']
    Assert-RequestValue ($securityRuleMap -is [System.Collections.IDictionary]) "Subnet '$SubnetName' network_security_group.security_rules must be an object."
    $securityRules = @()
    $propertyMappings = [ordered]@{
      access = 'access'
      description = 'description'
      destination_address_prefix = 'destinationAddressPrefix'
      destination_address_prefixes = 'destinationAddressPrefixes'
      destination_application_security_group_resource_ids = 'destinationApplicationSecurityGroupResourceIds'
      destination_port_range = 'destinationPortRange'
      destination_port_ranges = 'destinationPortRanges'
      direction = 'direction'
      priority = 'priority'
      protocol = 'protocol'
      source_address_prefix = 'sourceAddressPrefix'
      source_address_prefixes = 'sourceAddressPrefixes'
      source_application_security_group_resource_ids = 'sourceApplicationSecurityGroupResourceIds'
      source_port_range = 'sourcePortRange'
      source_port_ranges = 'sourcePortRanges'
    }

    foreach ($ruleName in $securityRuleMap.Keys) {
      $rule = $securityRuleMap[$ruleName]
      Assert-RequestValue ($rule -is [System.Collections.IDictionary]) "Subnet '$SubnetName' security rule '$ruleName' must be an object."
      Assert-MapKeys -Map $rule -AllowedKeys @($propertyMappings.Keys) -Context "Subnet '$SubnetName' security rule '$ruleName'"
      foreach ($requiredKey in @('access', 'direction', 'priority', 'protocol')) {
        Assert-RequestValue (Test-MapKey -Map $rule -Key $requiredKey) "Subnet '$SubnetName' security rule '$ruleName' is missing required field: $requiredKey."
      }

      $properties = [ordered]@{}
      foreach ($sourceKey in $propertyMappings.Keys) {
        if (Test-MapKey -Map $rule -Key $sourceKey) {
          $properties[$propertyMappings[$sourceKey]] = $rule[$sourceKey]
        }
      }
      $securityRules += [ordered]@{
        name = [string]$ruleName
        properties = $properties
      }
    }
    $result['securityRules'] = $securityRules
  }

  return $result
}

function ConvertTo-BicepRoleAssignmentCondition {
  param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Condition,

    [Parameter(Mandatory)]
    [string] $AssignmentName
  )

  Assert-MapKeys `
    -Map $Condition `
    -AllowedKeys @('role_condition_type', 'condition_version', 'delegation_code') `
    -Context "Role assignment '$AssignmentName' role_assignment_condition"

  $result = [ordered]@{}
  if (Test-MapKey -Map $Condition -Key 'condition_version') {
    $conditionVersion = [string]$Condition['condition_version']
    Assert-RequestValue ($conditionVersion -eq '2.0') "Role assignment '$AssignmentName' condition_version must be '2.0'."
    $result['conditionVersion'] = $conditionVersion
  }
  if (Test-MapKey -Map $Condition -Key 'delegation_code') {
    $result['delegationCode'] = [string]$Condition['delegation_code']
  }
  if (Test-MapKey -Map $Condition -Key 'role_condition_type') {
    $conditionType = $Condition['role_condition_type']
    Assert-RequestValue ($conditionType -is [System.Collections.IDictionary]) "Role assignment '$AssignmentName' role_condition_type must be an object."
    $templateName = [string](Get-MapValue -Map $conditionType -Key 'template_name' -Default '')
    Assert-RequestValue ($templateName -in @('excludeRoles', 'constrainRoles', 'constrainRolesAndPrincipalTypes', 'constrainRolesAndPrincipals')) "Role assignment '$AssignmentName' has unsupported condition template '$templateName'."

    $templateMappings = @{
      excludeRoles = [ordered]@{ template_name = 'templateName'; excluded_roles = 'excludedRoles' }
      constrainRoles = [ordered]@{ template_name = 'templateName'; roles_to_assign = 'rolesToAssign' }
      constrainRolesAndPrincipalTypes = [ordered]@{ template_name = 'templateName'; roles_to_assign = 'rolesToAssign'; principal_types_to_assign = 'principleTypesToAssign' }
      constrainRolesAndPrincipals = [ordered]@{ template_name = 'templateName'; roles_to_assign = 'rolesToAssign'; principals_to_assign_to = 'principalsToAssignTo' }
    }
    $mapping = $templateMappings[$templateName]
    Assert-MapKeys -Map $conditionType -AllowedKeys @($mapping.Keys) -Context "Role assignment '$AssignmentName' role_condition_type"

    $normalizedType = [ordered]@{}
    foreach ($sourceKey in $mapping.Keys) {
      Assert-RequestValue (Test-MapKey -Map $conditionType -Key $sourceKey) "Role assignment '$AssignmentName' condition template '$templateName' is missing required field: $sourceKey."
      $normalizedType[$mapping[$sourceKey]] = $conditionType[$sourceKey]
    }
    $result['roleConditionType'] = $normalizedType
  }

  return $result
}

function ConvertTo-BicepSubscriptionParameters {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Request,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Platform,

    [Parameter(Mandatory)]
    [string] $RequestName
  )

  $archetypes = @{
    corp = @{
      HubPeeringDefault = $true
      HubPeeringAllowFalse = $false
      BudgetRequired = $false
      BudgetActualThresholds = @(80)
      BudgetForecastThresholds = @(100)
    }
    online = @{
      HubPeeringDefault = $false
      HubPeeringAllowFalse = $true
      BudgetRequired = $false
      BudgetActualThresholds = @(80)
      BudgetForecastThresholds = @(100)
    }
    sandbox = @{
      HubPeeringDefault = $false
      HubPeeringAllowFalse = $true
      BudgetRequired = $true
      BudgetActualThresholds = @(50, 90)
      BudgetForecastThresholds = @(100)
    }
  }

  $archetype = [string](Get-MapValue -Map $Request -Key 'archetype' -Default '')
  $location = [string](Get-MapValue -Map $Request -Key 'location' -Default '')
  $owner = [string](Get-MapValue -Map $Request -Key 'owner' -Default '')
  Assert-RequestValue ($archetype -ne '') "$RequestName is missing required field: archetype."
  Assert-RequestValue ($location -ne '') "$RequestName is missing required field: location."
  Assert-RequestValue ($owner -ne '') "$RequestName is missing required field: owner."
  Assert-RequestValue ($archetypes.ContainsKey($archetype)) "Unknown archetype '$archetype' in $RequestName."

  $billingScopes = Get-MapValue -Map $Platform -Key 'billingScopes'
  $managementGroupIds = Get-MapValue -Map $Platform -Key 'managementGroupIds'
  Assert-RequestValue ($billingScopes -is [System.Collections.IDictionary]) 'Platform configuration requires billingScopes.'
  Assert-RequestValue ($managementGroupIds -is [System.Collections.IDictionary]) 'Platform configuration requires managementGroupIds.'

  $billingScopeKey = [string](Get-MapValue -Map $Request -Key 'billingScopeKey' -Default 'default')
  Assert-RequestValue (Test-MapKey -Map $billingScopes -Key $billingScopeKey) "Unknown billingScopeKey '$billingScopeKey'."
  Assert-RequestValue (Test-MapKey -Map $managementGroupIds -Key $archetype) "No management group is configured for archetype '$archetype'."
  $managementGroupResourceId = [string]$managementGroupIds[$archetype]
  $managementGroupId = ($managementGroupResourceId -split '/')[-1]
  Assert-RequestValue ($managementGroupId -ne '') "The management group configured for archetype '$archetype' is invalid."

  $displayName = [string](Get-MapValue -Map $Request -Key 'displayName' -Default $RequestName)
  $aliasName = [string](Get-MapValue -Map $Request -Key 'aliasName' -Default $RequestName)
  $workload = [string](Get-MapValue -Map $Request -Key 'workload' -Default 'Production')
  Assert-RequestValue ($workload -in @('Production', 'DevTest')) "Invalid workload '$workload'."

  $technicalResponsible = [string](Get-MapValue -Map $Request -Key 'technicalResponsible' -Default $owner)
  $costCenter = [string](Get-MapValue -Map $Request -Key 'costCenter' -Default 'unassigned')
  $workloadName = [string](Get-MapValue -Map $Request -Key 'workloadName' -Default $aliasName)
  $costAllocationCode = [string](Get-MapValue -Map $Request -Key 'costAllocationCode' -Default '')
  $costAllocation = Get-MapValue -Map $Platform -Key 'costAllocation' -Default @{}
  $costAllocationKey = [string](Get-MapValue -Map $costAllocation -Key 'name' -Default 'projectcode')
  $costAllocationRequired = [bool](Get-MapValue -Map $costAllocation -Key 'required' -Default $false)
  $costAllocationPattern = Get-MapValue -Map $costAllocation -Key 'pattern'

  Assert-RequestValue (-not $costAllocationRequired -or $costAllocationCode -ne '') "costAllocationCode is required by platform policy."
  if ($costAllocationCode -ne '' -and $null -ne $costAllocationPattern -and [string]$costAllocationPattern -ne '') {
    Assert-RequestValue ($costAllocationCode -match [string]$costAllocationPattern) "costAllocationCode '$costAllocationCode' does not match the platform pattern."
  }

  $mandatoryTags = Get-MapValue -Map $Platform -Key 'mandatoryTags' -Default @{}
  $callerTags = Get-MapValue -Map $Request -Key 'tags' -Default @{}
  Assert-RequestValue ($mandatoryTags -is [System.Collections.IDictionary]) 'mandatoryTags must be an object.'
  Assert-RequestValue ($callerTags -is [System.Collections.IDictionary]) 'tags must be an object.'

  $identityTags = [ordered]@{
    businessowner = $owner
    technicalcontact = $technicalResponsible
    costcenter = $costCenter
    workloadname = $workloadName
    environment = $workload
  }
  if ($costAllocationCode -ne '') {
    $identityTags[$costAllocationKey] = $costAllocationCode
  }

  $reservedTagKeys = @($identityTags.Keys) + @($mandatoryTags.Keys) + @('archetype', $costAllocationKey)
  $collisions = @($callerTags.Keys | Where-Object { $_ -in $reservedTagKeys })
  Assert-RequestValue ($collisions.Count -eq 0) "Free-form tags contain reserved keys: $($collisions -join ', ')."

  $effectiveTags = [ordered]@{}
  foreach ($source in @($callerTags, $mandatoryTags, @{ archetype = $archetype }, $identityTags)) {
    foreach ($key in $source.Keys) {
      $effectiveTags[$key] = [string]$source[$key]
    }
  }

  $archetypeConfig = $archetypes[$archetype]
  $network = Get-MapValue -Map $Request -Key 'network' -Default @{}
  Assert-MapKeys -Map $network -AllowedKeys @('enabled', 'hubPeering', 'addressSpace', 'ipam', 'subnets') -Context 'network'
  $networkEnabled = [bool](Get-MapValue -Map $network -Key 'enabled' -Default $false)
  $useIpam = Test-MapKey -Map $network -Key 'ipam'
  Assert-RequestValue (-not $useIpam -or ($network['enabled'] -is [bool] -and $networkEnabled)) 'network.ipam requires network.enabled: true.'
  $hubPeeringRequested = [bool](Get-MapValue -Map $network -Key 'hubPeering' -Default $archetypeConfig.HubPeeringDefault)
  $hubPeeringEnabled = if ($archetypeConfig.HubPeeringAllowFalse) { $hubPeeringRequested } else { $true }
  $addressSpace = @()
  $subnets = @()
  if ($networkEnabled) {
    if ($useIpam) {
      Assert-RequestValue (-not $network.Contains('addressSpace')) 'Do not combine network.ipam with network.addressSpace.'
      $ipam = $network['ipam']
      Assert-RequestValue ($ipam -is [System.Collections.IDictionary]) 'network.ipam must be an object.'
      Assert-MapKeys -Map $ipam -AllowedKeys @('pool', 'prefixLength') -Context 'network.ipam'
      $poolKey = $ipam['pool']
      Assert-RequestValue ($poolKey -is [string] -and $poolKey -cmatch '^[A-Za-z0-9_-]+\z') 'network.ipam.pool must be an approved pool key, not a resource ID.'
      $pools = $Platform['ipamPools']
      Assert-RequestValue ($pools -is [System.Collections.IDictionary] -and $pools.Contains($poolKey)) "Unknown network.ipam.pool '$poolKey'. Configure ipamPools in platform.json."
      $poolId = $pools[$poolKey]
      $poolPattern = '^/subscriptions/[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/resourceGroups/[^/\s?#]+/providers/Microsoft\.Network/networkManagers/[^/\s?#]+/ipamPools/[^/\s?#]+\z'
      Assert-RequestValue ($poolId -is [string] -and $poolId -cmatch $poolPattern) "ipamPools.$poolKey must be a full AVNM IPAM pool resource ID."
      $addressSpace = @($poolId)
      $addressCount = Get-IpamAddressCount $ipam['prefixLength'] 'network.ipam'
      $remainingAddresses = $addressCount
    } else {
      $addressSpace = @(Get-MapValue -Map $network -Key 'addressSpace' -Default @())
      Assert-RequestValue ($addressSpace.Count -gt 0) 'network.addressSpace is required when networking is enabled.'
      foreach ($cidr in $addressSpace) {
        Assert-RequestValue ($cidr -is [string] -and $cidr -match '^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])\z') 'network.addressSpace must contain IPv4 CIDRs. Use network.ipam for pool allocation.'
      }
    }

    $subnetMap = Get-MapValue -Map $network -Key 'subnets' -Default @{}
    Assert-RequestValue ($subnetMap -is [System.Collections.IDictionary]) 'network.subnets must be an object.'
    $subnetMappings = [ordered]@{
      delegation = 'delegation'
      private_endpoint_network_policies = 'privateEndpointNetworkPolicies'
      service_endpoints = 'serviceEndpoints'
      default_outbound_access = 'defaultOutboundAccess'
    }
    $prefixKey = if ($useIpam) { 'prefixLength' } else { 'address_prefixes' }
    foreach ($subnetName in $subnetMap.Keys) {
      $subnet = $subnetMap[$subnetName]
      Assert-RequestValue ($subnet -is [System.Collections.IDictionary]) "Subnet '$subnetName' must be an object."
      Assert-MapKeys `
        -Map $subnet `
        -AllowedKeys (@($prefixKey, 'network_security_group') + @($subnetMappings.Keys)) `
        -Context "Subnet '$subnetName'"
      $normalizedSubnet = [ordered]@{ name = [string]$subnetName }
      if ($useIpam) {
        $subnetCount = Get-IpamAddressCount $subnet['prefixLength'] "network.subnets.$subnetName"
        $remainingAddresses -= $subnetCount
        Assert-RequestValue ($remainingAddresses -ge 0) "Subnet '$subnetName' exceeds the remaining VNet IPAM capacity."
        $normalizedSubnet['ipamPoolPrefixAllocations'] = @(
          @{ pool = @{ id = $poolId }; numberOfIpAddresses = [string]$subnetCount }
        )
      } else {
        $prefixes = @(Get-MapValue -Map $subnet -Key 'address_prefixes' -Default @())
        Assert-RequestValue ($prefixes.Count -eq 1) "Subnet '$subnetName' must declare exactly one address prefix for Bicep AVM 0.8.0."
        $normalizedSubnet['addressPrefix'] = [string]$prefixes[0]
      }
      foreach ($sourceKey in $subnetMappings.Keys) {
        if (Test-MapKey -Map $subnet -Key $sourceKey) {
          $normalizedSubnet[$subnetMappings[$sourceKey]] = $subnet[$sourceKey]
        }
      }
      if (Test-MapKey -Map $subnet -Key 'network_security_group') {
        $networkSecurityGroup = $subnet['network_security_group']
        Assert-RequestValue ($networkSecurityGroup -is [System.Collections.IDictionary]) "Subnet '$subnetName' network_security_group must be an object."
        $normalizedSubnet['networkSecurityGroup'] = ConvertTo-BicepNetworkSecurityGroup -NetworkSecurityGroup $networkSecurityGroup -SubnetName $subnetName
      }
      $subnets += $normalizedSubnet
    }
  }

  $hubNetworkResourceId = [string](Get-MapValue -Map $Platform -Key 'hubNetworkResourceId' -Default '')
  $hubNetworkUseRemoteGateways = [bool](Get-MapValue -Map $Platform -Key 'hubNetworkUseRemoteGateways' -Default $false)
  Assert-RequestValue (-not ($networkEnabled -and $hubPeeringEnabled) -or $hubNetworkResourceId -ne '') 'Hub peering is required but hubNetworkResourceId is not configured.'

  $budget = Get-MapValue -Map $Request -Key 'budget'
  Assert-RequestValue (-not $archetypeConfig.BudgetRequired -or $null -ne $budget) "Archetype '$archetype' requires a budget."
  $budgetEnabled = $null -ne $budget
  $budgetAmountValue = if ($budgetEnabled) { Get-MapValue -Map $budget -Key 'amount' } else { 100 }
  Assert-RequestValue ([decimal]$budgetAmountValue -eq [math]::Truncate([decimal]$budgetAmountValue)) 'The Bicep starter requires budget.amount to be a whole number.'
  $budgetAmount = [int]$budgetAmountValue
  $budgetContacts = if ($budgetEnabled) { @($owner) + @(Get-MapValue -Map $budget -Key 'contacts' -Default @()) } else { @() }

  $roleAssignments = @()
  $requestRoleAssignments = Get-MapValue -Map $Request -Key 'roleAssignments' -Default @{}
  Assert-RequestValue ($requestRoleAssignments -is [System.Collections.IDictionary]) 'roleAssignments must be an object.'
  foreach ($assignmentName in $requestRoleAssignments.Keys) {
    $assignment = $requestRoleAssignments[$assignmentName]
    Assert-RequestValue ($assignment -is [System.Collections.IDictionary]) "Role assignment '$assignmentName' must be an object."
    Assert-MapKeys `
      -Map $assignment `
      -AllowedKeys @('principal_id', 'role_definition_id_or_name', 'relative_scope', 'principal_type', 'description', 'role_assignment_condition') `
      -Context "Role assignment '$assignmentName'"
    $principalId = [string](Get-MapValue -Map $assignment -Key 'principal_id' -Default '')
    $definition = [string](Get-MapValue -Map $assignment -Key 'role_definition_id_or_name' -Default '')
    $relativeScope = [string](Get-MapValue -Map $assignment -Key 'relative_scope' -Default '')
    Assert-RequestValue ($principalId -ne '') "Role assignment '$assignmentName' is missing required field: principal_id."
    Assert-RequestValue ($definition -ne '') "Role assignment '$assignmentName' is missing required field: role_definition_id_or_name."
    Assert-RequestValue ($relativeScope -eq '' -or $relativeScope -match '^/resourceGroups/[^/]+$') "Role assignment '$assignmentName' relative_scope must be empty or '/resourceGroups/<name>'."

    $normalizedAssignment = [ordered]@{
      principalId = $principalId
      definition = $definition
      relativeScope = $relativeScope
    }
    if (Test-MapKey -Map $assignment -Key 'principal_type') {
      $principalType = [string]$assignment['principal_type']
      Assert-RequestValue ($principalType -in @('Group', 'ServicePrincipal', 'User')) "Role assignment '$assignmentName' has unsupported principal_type '$principalType'."
      $normalizedAssignment['principalType'] = $principalType
    }
    if (Test-MapKey -Map $assignment -Key 'description') {
      $normalizedAssignment['description'] = [string]$assignment['description']
    }
    if (Test-MapKey -Map $assignment -Key 'role_assignment_condition') {
      $condition = $assignment['role_assignment_condition']
      Assert-RequestValue ($condition -is [System.Collections.IDictionary]) "Role assignment '$assignmentName' role_assignment_condition must be an object."
      $normalizedAssignment['roleAssignmentCondition'] = ConvertTo-BicepRoleAssignmentCondition -Condition $condition -AssignmentName $assignmentName
    }
    $roleAssignments += $normalizedAssignment
  }

  $managedIdentity = Get-MapValue -Map $Request -Key 'managedIdentity'
  $managedIdentityResourceGroupName = ''
  $managedIdentities = @()
  if ($null -ne $managedIdentity) {
    $managedIdentityResourceGroupName = [string](Get-MapValue -Map $managedIdentity -Key 'resourceGroupName' -Default "rg-$aliasName-identity")
    $managedIdentityName = [string](Get-MapValue -Map $managedIdentity -Key 'name' -Default '')
    Assert-RequestValue ($managedIdentityName -ne '') 'managedIdentity.name is required.'
    $managedIdentities = @(
      [ordered]@{
        name = $managedIdentityName
        roleAssignments = @()
      }
    )
  }

  $parameters = [ordered]@{
    subscriptionAliasName = @{ value = $aliasName }
    subscriptionDisplayName = @{ value = $displayName }
    subscriptionBillingScope = @{ value = [string]$billingScopes[$billingScopeKey] }
    subscriptionWorkload = @{ value = $workload }
    subscriptionManagementGroupId = @{ value = $managementGroupId }
    subscriptionTags = @{ value = $effectiveTags }
    virtualNetworkEnabled = @{ value = $networkEnabled }
    virtualNetworkResourceGroupName = @{ value = if ($networkEnabled) { "rg-$aliasName-network" } else { '' } }
    virtualNetworkLocation = @{ value = $location }
    virtualNetworkName = @{ value = if ($networkEnabled) { "vnet-$aliasName" } else { '' } }
    virtualNetworkAddressSpace = @{ value = $addressSpace }
    virtualNetworkSubnets = @{ value = $subnets }
    virtualNetworkPeeringEnabled = @{ value = ($networkEnabled -and $hubPeeringEnabled) }
    hubNetworkResourceId = @{ value = if ($networkEnabled -and $hubPeeringEnabled) { $hubNetworkResourceId } else { '' } }
    virtualNetworkUseRemoteGateways = @{ value = ($networkEnabled -and $hubPeeringEnabled -and $hubNetworkUseRemoteGateways) }
    roleAssignments = @{ value = $roleAssignments }
    userAssignedIdentityResourceGroupName = @{ value = $managedIdentityResourceGroupName }
    userAssignedManagedIdentities = @{ value = $managedIdentities }
    budgetEnabled = @{ value = $budgetEnabled }
    budgetName = @{ value = if ($budgetEnabled) { "$aliasName-monthly" } else { '' } }
    budgetAmount = @{ value = $budgetAmount }
    budgetContactEmails = @{ value = @($budgetContacts) }
    budgetActualThresholds = @{ value = @($archetypeConfig.BudgetActualThresholds) }
    budgetForecastThresholds = @{ value = @($archetypeConfig.BudgetForecastThresholds) }
    enableTelemetry = @{ value = [bool](Get-MapValue -Map $Platform -Key 'enableTelemetry' -Default $true) }
  }
  if ($useIpam) {
    $parameters['virtualNetworkIpamPoolNumberOfIpAddresses'] = @{ value = [string]$addressCount }
  }
  if (Test-MapKey -Map $Platform -Key 'resourceProviders') {
    $resourceProviders = $Platform['resourceProviders']
    Assert-RequestValue ($resourceProviders -is [System.Collections.IDictionary]) 'resourceProviders must be an object.'
    $parameters['resourceProviders'] = @{ value = $resourceProviders }
  }

  return [ordered]@{
    '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters = $parameters
  }
}

function New-BicepSubscriptionParameters {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]
    [string] $RequestPath,

    [Parameter(Mandatory)]
    [string] $PlatformPath,

    [Parameter(Mandatory)]
    [string] $OutputPath
  )

  if (-not (Test-Path -LiteralPath $RequestPath -PathType Leaf)) {
    throw "Request file not found at '$RequestPath'."
  }
  if (-not (Test-Path -LiteralPath $PlatformPath -PathType Leaf)) {
    throw "Platform configuration not found at '$PlatformPath'."
  }
  if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
    throw "ConvertFrom-Yaml is required. Install powershell-yaml before compiling subscription requests."
  }

  $request = Get-Content -LiteralPath $RequestPath -Raw | ConvertFrom-Yaml -Ordered
  $platform = Get-Content -LiteralPath $PlatformPath -Raw | ConvertFrom-Json -AsHashtable -Depth 32
  $requestName = [System.IO.Path]::GetFileNameWithoutExtension($RequestPath)
  $payload = ConvertTo-BicepSubscriptionParameters -Request $request -Platform $platform -RequestName $requestName

  $directory = Split-Path -Parent $OutputPath
  if ($directory -and -not (Test-Path -LiteralPath $directory -PathType Container)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
  }

  $json = $payload | ConvertTo-Json -Depth 32
  [System.IO.File]::WriteAllText($OutputPath, $json, [System.Text.UTF8Encoding]::new($false))
  Get-Item -LiteralPath $OutputPath
}

Export-ModuleMember -Function @(
  'ConvertTo-BicepSubscriptionParameters'
  'New-BicepSubscriptionParameters'
)
