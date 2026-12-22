output "starter_name" {
  value       = var.starter_name
  description = "Starter package selected for the generated vending repository."
}

output "uami_client_id" {
  value       = azurerm_user_assigned_identity.pipeline.client_id
  description = "Deployment UAMI client ID, written only to the production environment as AZURE_DEPLOYMENT_CLIENT_ID."
}

output "preview_client_id" {
  value       = azurerm_user_assigned_identity.preview.client_id
  description = "Read-only preview identity, written to AZURE_PREVIEW_CLIENT_ID."
}

output "preview_principal_id" {
  value       = azurerm_user_assigned_identity.preview.principal_id
  description = "Preview principal. Never grant SubscriptionCreator or deployment permissions to it."
}

output "uami_principal_id" {
  value       = azurerm_user_assigned_identity.pipeline.principal_id
  description = "Object ID of the UAMI. Use this with scripts/Grant-SubscriptionCreatorRole.ps1."
}

output "uami_resource_id" {
  value       = azurerm_user_assigned_identity.pipeline.id
  description = "Full Azure resource ID of the UAMI."
}

output "state_container_name" {
  value       = try(azurerm_storage_container.tfstate[0].name, null)
  description = "Created Terraform runtime state container, or null for the Bicep starter."
}

output "github_repository_full_name" {
  value       = "${var.github_owner}/${local.github_repo_name}"
  description = "Configured GitHub repository."
}

output "next_step_billing_role" {
  value = join("\n", concat(
    [
      "Manual follow-up - grant SubscriptionCreator on EACH billing scope:",
      "",
    ],
    flatten([
      for k, v in var.billing_scopes : (
        v.agreement_type == "EA" ? [
          "  # billing_scopes[\"${k}\"] (EA)",
          "  pwsh ./scripts/Grant-SubscriptionCreatorRole.ps1 `",
          "    -servicePrincipalObjectId '${azurerm_user_assigned_identity.pipeline.principal_id}' `",
          "    -billingAccountID '${v.ea.billing_account_name}' `",
          "    -enrollmentAccountID '${v.ea.enrollment_account_id}'",
          "",
          ] : v.agreement_type == "MCA" ? [
          "  # billing_scopes[\"${k}\"] (MCA)",
          "  pwsh ./scripts/Grant-SubscriptionCreatorRole.ps1 `",
          "    -servicePrincipalObjectId '${azurerm_user_assigned_identity.pipeline.principal_id}' `",
          "    -billingAccountID '${v.mca.billing_account_name}' `",
          "    -billingProfileID '${v.mca.billing_profile_name}' `",
          "    -invoiceSectionID '${v.mca.invoice_section_name}'",
          "",
          ] : [
          "  # billing_scopes[\"${k}\"] (MPA - verify Partner Center permissions first)",
          "  pwsh ./scripts/Grant-SubscriptionCreatorRole.ps1 `",
          "    -servicePrincipalObjectId '${azurerm_user_assigned_identity.pipeline.principal_id}' `",
          "    -billingResourceID '/providers/Microsoft.Billing/billingAccounts/${v.mpa.billing_account_name}/customers/${v.mpa.customer_id}'",
          "",
        ]
      )
    ]),
    [
      "Resolved billing scope path strings (for reference):",
    ],
    [
      for k, v in local.resolved_billing_scopes : "  ${k} = ${v}"
    ],
  ))
  description = "Commands for the approval-gated billing role assignment that runs once per billing scope."
}
