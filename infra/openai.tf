# Azure OpenAI, locked down:
# - no public network access (private endpoint only)
# - no API keys (local auth disabled, Entra ID only)
# - custom content filter instead of the default one
# - every request and audit event shipped to Log Analytics

resource "azurerm_cognitive_account" "openai" {
  #checkov:skip=CKV_AZURE_247:Outbound access is restricted with an empty allowlist, which is stricter than an allowlist. Checkov only passes a non-empty list.
  #checkov:skip=CKV2_AZURE_22:Microsoft-managed keys for the sandbox. Customer-managed keys need a Key Vault with purge protection; listed in the roadmap.
  name                          = "oai-${local.name}"
  location                      = azurerm_resource_group.ai.location
  resource_group_name           = azurerm_resource_group.ai.name
  kind                          = "OpenAI"
  sku_name                      = "S0"
  custom_subdomain_name         = "oai-${local.name}"
  public_network_access_enabled = false
  local_auth_enabled            = false
  # Data exfiltration guard: the service itself may not call out to arbitrary endpoints.
  outbound_network_access_restricted = true
  tags                               = var.tags

  identity {
    type = "SystemAssigned"
  }

  network_acls {
    default_action = "Deny"
  }
}

resource "azurerm_cognitive_account_rai_policy" "strict" {
  name                 = "strict-filter"
  cognitive_account_id = azurerm_cognitive_account.openai.id
  base_policy_name     = "Microsoft.DefaultV2"

  dynamic "content_filter" {
    for_each = flatten([
      for category in ["Hate", "Sexual", "Violence", "SelfHarm"] : [
        for source in ["Prompt", "Completion"] : { name = category, source = source }
      ]
    ])
    content {
      name               = content_filter.value.name
      source             = content_filter.value.source
      severity_threshold = "Low"
      filter_enabled     = true
      block_enabled      = true
    }
  }

  # Prompt shields
  content_filter {
    name               = "Jailbreak"
    source             = "Prompt"
    severity_threshold = "High"
    filter_enabled     = true
    block_enabled      = true
  }

  content_filter {
    name               = "Indirect Attack"
    source             = "Prompt"
    severity_threshold = "High"
    filter_enabled     = true
    block_enabled      = true
  }
}

resource "azurerm_cognitive_deployment" "model" {
  name                   = var.model.name
  cognitive_account_id   = azurerm_cognitive_account.openai.id
  rai_policy_name        = azurerm_cognitive_account_rai_policy.strict.name
  version_upgrade_option = "NoAutoUpgrade"

  model {
    format  = "OpenAI"
    name    = var.model.name
    version = var.model.version
  }

  sku {
    name     = var.model.sku
    capacity = var.model.capacity
  }
}

resource "azurerm_private_endpoint" "openai" {
  name                          = "pe-${local.name}-openai"
  location                      = azurerm_resource_group.ai.location
  resource_group_name           = azurerm_resource_group.ai.name
  subnet_id                     = azurerm_subnet.private_endpoints.id
  custom_network_interface_name = "nic-pe-${local.name}-openai"
  tags                          = var.tags

  private_service_connection {
    name                           = "openai"
    private_connection_resource_id = azurerm_cognitive_account.openai.id
    subresource_names              = ["account"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "openai"
    private_dns_zone_ids = [azurerm_private_dns_zone.openai.id]
  }

  # Azure can report the account as created while it is still provisioning ("Accepted"),
  # and a private endpoint attached at that moment fails with AccountProvisioningStateInvalid.
  # The model deployment only succeeds once the account is fully ready, so wait for it.
  depends_on = [azurerm_cognitive_deployment.model]
}

resource "azurerm_monitor_diagnostic_setting" "openai" {
  name                       = "to-law"
  target_resource_id         = azurerm_cognitive_account.openai.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id

  enabled_log {
    category_group = "allLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}

# Lets the deploying identity call the model, only so the smoke test can prove that even a
# fully authorized caller is blocked when it comes from outside the private network.
data "azurerm_client_config" "current" {}

resource "azurerm_role_assignment" "deployer_openai_user" {
  count = var.grant_deployer_data_access ? 1 : 0

  scope                = azurerm_cognitive_account.openai.id
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = data.azurerm_client_config.current.object_id
}
