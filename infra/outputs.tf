output "resource_group" {
  value = azurerm_resource_group.ai.name
}

output "gateway_url" {
  description = "Base URL clients call. Append /openai/v1/chat/completions."
  value       = local.gateway_url
}

output "openai_endpoint" {
  description = "Direct Azure OpenAI endpoint. Public access is disabled, so this is only reachable through the private endpoint."
  value       = azurerm_cognitive_account.openai.endpoint
}

output "model_deployment" {
  value = azurerm_cognitive_deployment.model.name
}

output "teams" {
  description = "Per-team token limits, for the smoke test and docs."
  value       = { for k, t in var.teams : k => { tokens_per_minute = t.tokens_per_minute, cost_center = t.cost_center } }
}

output "team_keys" {
  description = "APIM subscription key per team."
  value       = { for k, s in azurerm_api_management_subscription.team : k => s.primary_key }
  sensitive   = true
}

output "workbook_id" {
  value = azurerm_application_insights_workbook.ai_usage.id
}
