#Requires -Version 7.2
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $StorageAccount,
  [Parameter(Mandatory)] [string] $Container,
  [Parameter(Mandatory)] [string] $StateKey,
  [string] $TerraformDirectory = 'terraform'
)

$ErrorActionPreference = 'Stop'
$statePath = Join-Path $TerraformDirectory 'preview.tfstate'
if (Test-Path -LiteralPath $statePath) {
  throw "Preview state already exists at '$statePath'. Use a clean checkout."
}

$containerJson = & az storage container exists --auth-mode login --account-name $StorageAccount --name $Container --only-show-errors --output json
if ($LASTEXITCODE -ne 0 -or ($containerJson | ConvertFrom-Json -AsHashtable).exists -ne $true) {
  throw 'The Terraform state container is missing or inaccessible. Restore access before previewing; missing storage must not be treated as a new request.'
}

$existsJson = & az storage blob exists --auth-mode login --account-name $StorageAccount --container-name $Container --name $StateKey --only-show-errors --output json
if ($LASTEXITCODE -ne 0) {
  throw 'Cannot read Terraform preview state. Check the preview identity has Storage Blob Data Reader on the state container and network access to the account.'
}
$exists = $existsJson | ConvertFrom-Json -AsHashtable
if ($exists.exists -isnot [bool]) { throw 'Azure returned an invalid blob existence response.' }
if ($exists.exists) {
  & az storage blob download --auth-mode login --account-name $StorageAccount --container-name $Container --name $StateKey --file $statePath --only-show-errors --output none
  if ($LASTEXITCODE -ne 0) { throw 'Could not download the Terraform preview state snapshot. No preview was produced.' }
}

# A remote backend can create and lease a new state even during init.
# Override it only on the ephemeral PR runner, never in the source repository.
@'
terraform {
  backend "local" {
    path = "preview.tfstate"
  }
}
'@ | Set-Content -LiteralPath (Join-Path $TerraformDirectory 'preview_backend_override.tf')

Write-Host 'Preview uses the last saved state without live Azure refresh. Production generates a fresh plan after approval.'
