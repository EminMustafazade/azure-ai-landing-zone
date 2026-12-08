# Plan-only tests with mocked providers. They run in CI without any Azure
# credentials and check that the security and cost guardrails are wired up.
#
#   terraform init -backend=false && terraform test

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      subscription_id = "00000000-0000-0000-0000-000000000000"
      object_id       = "22222222-2222-2222-2222-222222222222"
    }
  }

  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test" }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/virtualNetworks/vnet-test" }
  }
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/virtualNetworks/vnet-test/subnets/snet-test" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/networkSecurityGroups/nsg-test" }
  }
  mock_resource "azurerm_private_dns_zone" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/privateDnsZones/privatelink.openai.azure.com" }
  }
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-test" }
  }
  mock_resource "azurerm_application_insights" {
    defaults = {
      id                = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Insights/components/appi-test"
      connection_string = "InstrumentationKey=00000000-0000-0000-0000-000000000000"
    }
  }
  mock_resource "azurerm_cognitive_account" {
    defaults = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.CognitiveServices/accounts/oai-test"
      endpoint = "https://oai-test.openai.azure.com/"
    }
  }
  mock_resource "azurerm_cognitive_account_rai_policy" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.CognitiveServices/accounts/oai-test/raiPolicies/strict-filter" }
  }
  mock_resource "azurerm_monitor_action_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Insights/actionGroups/ag-test" }
  }
  mock_resource "azurerm_policy_definition" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyDefinitions/test" }
  }
  mock_resource "azurerm_policy_set_definition" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policySetDefinitions/test" }
  }
  mock_resource "azurerm_api_management_product" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.ApiManagement/service/apim-test/products/test" }
  }
  mock_resource "azurerm_api_management_logger" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.ApiManagement/service/apim-test/loggers/appi" }
  }
}

mock_provider "azapi" {
  mock_resource "azapi_resource" {
    defaults = {
      id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.ApiManagement/service/apim-test"
      output = { properties = { gatewayUrl = "https://apim-test.azure-api.net" } }
      identity = [{
        type         = "SystemAssigned"
        principal_id = "11111111-1111-1111-1111-111111111111"
        tenant_id    = "00000000-0000-0000-0000-000000000000"
        identity_ids = []
      }]
    }
  }
}

variables {
  publisher_email = "platform@example.com"
}

run "model_is_private_and_keyless" {
  command = plan

  assert {
    condition     = azurerm_cognitive_account.openai.public_network_access_enabled == false
    error_message = "Azure OpenAI must not allow public network access."
  }
  assert {
    condition     = azurerm_cognitive_account.openai.local_auth_enabled == false
    error_message = "Azure OpenAI must have API key auth disabled."
  }
  assert {
    condition     = azurerm_cognitive_account.openai.outbound_network_access_restricted == true
    error_message = "Outbound network access from the AI service must be restricted."
  }
  assert {
    condition     = azurerm_cognitive_account.openai.network_acls[0].default_action == "Deny"
    error_message = "Network ACL default action must be Deny."
  }
  assert {
    condition     = azurerm_private_endpoint.openai.private_service_connection[0].subresource_names[0] == "account"
    error_message = "Azure OpenAI must have a private endpoint."
  }
}

run "deployment_uses_strict_content_filter" {
  command = plan

  assert {
    condition     = azurerm_cognitive_deployment.model.rai_policy_name == "strict-filter"
    error_message = "The model deployment must use the custom content filter, not the default."
  }
  assert {
    condition     = length([for f in azurerm_cognitive_account_rai_policy.strict.content_filter : f if f.name == "Jailbreak" && f.block_enabled]) == 1
    error_message = "Jailbreak prompt shield must be enabled and blocking."
  }
  assert {
    condition     = azurerm_cognitive_deployment.model.version_upgrade_option == "NoAutoUpgrade"
    error_message = "Model version must be pinned."
  }
}

run "only_the_gateway_can_reach_the_model" {
  command = plan

  assert {
    condition = alltrue([
      for r in azurerm_network_security_group.private_endpoints.security_rule :
      r.access == "Deny" || (r.destination_port_range == "443" && r.source_address_prefix == null)
    ])
    error_message = "The private endpoint subnet may only allow 443 from the gateway subnet."
  }
  assert {
    condition     = length([for r in azurerm_network_security_group.private_endpoints.security_rule : r if r.access == "Deny" && r.direction == "Inbound" && r.source_address_prefix == "*"]) == 1
    error_message = "The private endpoint subnet must end with a deny-all inbound rule."
  }
  assert {
    condition     = azurerm_subnet.private_endpoints.private_endpoint_network_policies == "Enabled"
    error_message = "Private endpoint network policies must be enabled so the NSG applies."
  }
}

run "gateway_uses_managed_identity_not_keys" {
  command = plan

  assert {
    condition     = strcontains(azurerm_api_management_api_policy.openai.xml_content, "authentication-managed-identity")
    error_message = "The gateway must call the model with its managed identity."
  }
  assert {
    condition     = strcontains(azurerm_api_management_api_policy.openai.xml_content, "azure-openai-emit-token-metric")
    error_message = "Token usage must be emitted for chargeback."
  }
  assert {
    condition     = azurerm_role_assignment.apim_openai_user.role_definition_name == "Cognitive Services OpenAI User"
    error_message = "The gateway identity should get the least-privileged OpenAI data-plane role."
  }
}

run "every_team_gets_its_own_token_budget" {
  command = plan

  variables {
    teams = {
      alpha = { display_name = "Alpha", tokens_per_minute = 1234, cost_center = "CC-1" }
      beta  = { display_name = "Beta", tokens_per_minute = 5678, cost_center = "CC-2" }
    }
  }

  assert {
    condition     = length(azurerm_api_management_subscription.team) == 2 && length(azurerm_api_management_product.team) == 2
    error_message = "Each team must get one product and one subscription."
  }
  assert {
    condition     = strcontains(azurerm_api_management_product_policy.team["alpha"].xml_content, "tokens-per-minute=\"1234\"")
    error_message = "Team alpha's token limit must be in its product policy."
  }
  assert {
    condition     = strcontains(azurerm_api_management_product_policy.team["beta"].xml_content, "tokens-per-minute=\"5678\"")
    error_message = "Team beta's token limit must be in its product policy."
  }
}

run "policy_guardrails_are_assigned" {
  command = plan

  assert {
    condition     = length(azurerm_policy_definition.ai) == 3
    error_message = "Expected three custom AI policy definitions."
  }
  assert {
    condition     = tolist(jsondecode(azurerm_resource_group_policy_assignment.ai_guardrails.parameters).allowedModels.value) == tolist(var.allowed_models)
    error_message = "The allowed models list must be passed to the policy assignment."
  }
  assert {
    condition     = jsondecode(azurerm_policy_definition.ai["deny-public-network"].policy_rule).if.allOf[1].notEquals == "Disabled"
    error_message = "Public network policy must target anything other than Disabled."
  }
}

run "budget_is_set" {
  command = plan

  assert {
    condition     = azurerm_consumption_budget_resource_group.ai.amount == var.monthly_budget
    error_message = "A monthly budget must exist for the landing zone."
  }
}

run "rejects_bad_prefix" {
  command = plan

  variables {
    prefix = "This-Is-Bad"
  }

  expect_failures = [var.prefix]
}

run "rejects_tiny_token_limit" {
  command = plan

  variables {
    teams = {
      tiny = { display_name = "Tiny", tokens_per_minute = 10, cost_center = "CC-0" }
    }
  }

  expect_failures = [var.teams]
}
