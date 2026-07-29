output "resource_group_name" {
  description = "Resource group holding the lab."
  value       = azurerm_resource_group.vdi.name
}

output "application_security_group_id" {
  description = "ASG that new NICs should eventually be associated with (association done by the downstream Runbook)."
  value       = azurerm_application_security_group.vdi.id
}

output "event_grid_system_topic_id" {
  description = "Subscription-scoped Event Grid system topic id."
  value       = azurerm_eventgrid_system_topic.subscription.id
}

output "event_grid_event_subscription_id" {
  description = "Event Grid event subscription id (NIC-created)."
  value       = azurerm_eventgrid_system_topic_event_subscription.nic_created.id
}

output "events_storage_account_name" {
  description = "Storage account that receives the Event Grid events."
  value       = azurerm_storage_account.events.name
}

output "events_queue_name" {
  description = "Storage queue that receives NIC-created events."
  value       = azurerm_storage_queue.nic_events.name
}

output "peek_events_command" {
  description = "Run this to inspect captured NIC-created events (base64-encoded event JSON in each message)."
  value       = "az storage message peek --account-name ${azurerm_storage_account.events.name} --queue-name ${azurerm_storage_queue.nic_events.name} --num-messages 32 --auth-mode login --output json"
}
