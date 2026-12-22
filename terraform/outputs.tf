output "subscription_id" {
  description = "ID of the vended or adopted subscription."
  value       = module.subscription.subscription_id
}

output "subscription_resource_id" {
  description = "Resource ID of the subscription (/subscriptions/<id>)."
  value       = try(module.subscription.subscription_resource_id, null)
}

output "archetype" {
  description = "Archetype that vended this subscription."
  value       = local.archetype
}

output "alias_name" {
  description = "Subscription alias name, or the request name used for resource naming when adopting."
  value       = local.alias_name
}

output "management_group_id" {
  description = "MG the subscription was associated with."
  value       = local.management_group_id
}

output "effective_tags" {
  description = "Final tag set applied to the subscription."
  value       = local.effective_tags
}

output "subscription_lifecycle" {
  description = "created when this request created the subscription, adopted when it adopted an existing one."
  value       = local.adopting ? "adopted" : "created"
}