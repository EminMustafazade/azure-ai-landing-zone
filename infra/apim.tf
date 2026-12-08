# AI gateway: API Management Standard v2 with outbound VNet integration.
#
# azapi is used for the service itself so the v2 SKU and VNet integration
# properties map 1:1 to the ARM API. Everything inside the service (API,
# backend, products, subscriptions, policies) uses azurerm.

resource "azapi_resource" "apim" {
  type      = "Microsoft.ApiManagement/service@2024-05-01"
  name      = "apim-${local.name}"
  parent_id = azurerm_resource_group.ai.id
  location  = azurerm_resource_group.ai.location
  tags      = var.tags

  identity {
    type = "SystemAssigned"
  }

  body = {
    sku = {
      name     = "StandardV2"
      capacity = 1
    }
    properties = {
      publisherEmail     = var.publisher_email
      publisherName      = var.publisher_name
      virtualNetworkType = "External"
      virtualNetworkConfiguration = {
        subnetResourceId = azurerm_subnet.gateway.id
      }
    }
  }

  response_export_values = ["properties.gatewayUrl"]

  timeouts {
    create = "90m"
    delete = "60m"
  }

  depends_on = [azurerm_subnet_network_security_group_association.gateway]
}

locals {
  apim_name   = azapi_resource.apim.name
  gateway_url = try(azapi_resource.apim.output.properties.gatewayUrl, "https://${azapi_resource.apim.name}.azure-api.net")
}

# The gateway calls the model with its own identity. Clients never see a model key.
resource "azurerm_role_assignment" "apim_openai_user" {
  scope                = azurerm_cognitive_account.openai.id
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = azapi_resource.apim.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_api_management_logger" "appi" {
  name                = "appi"
  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
  resource_id         = azurerm_application_insights.gateway.id

  application_insights {
    connection_string = azurerm_application_insights.gateway.connection_string
  }
}

resource "azurerm_api_management_backend" "aoai" {
  #checkov:skip=CKV_AZURE_215:protocol "http" here means HTTP (as opposed to SOAP). The backend URL is https.
  name                = "aoai"
  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
  protocol            = "http"
  url                 = "${trimsuffix(azurerm_cognitive_account.openai.endpoint, "/")}/openai"
  title               = "Azure OpenAI (private endpoint)"

  # Trip the breaker on repeated throttling so callers fail fast instead of piling up.
  circuit_breaker_rule {
    name                       = "aoai-throttling"
    trip_duration              = "PT1M"
    accept_retry_after_enabled = true

    failure_condition {
      count             = 5
      interval_duration = "PT1M"

      status_code_range {
        min = 429
        max = 429
      }
      status_code_range {
        min = 500
        max = 503
      }
    }
  }
}

resource "azurerm_api_management_api" "openai" {
  name                  = "azure-openai"
  api_management_name   = local.apim_name
  resource_group_name   = azurerm_resource_group.ai.name
  revision              = "1"
  display_name          = "Azure OpenAI"
  description           = "OpenAI v1 API behind the AI gateway. Authenticate with your team's subscription key in the api-key header."
  path                  = "openai"
  protocols             = ["https"]
  subscription_required = true

  subscription_key_parameter_names {
    header = "api-key"
    query  = "api-key"
  }
}

resource "azurerm_api_management_api_operation" "this" {
  for_each = {
    chat-completions = { method = "POST", url = "/v1/chat/completions", display = "Chat completions" }
    responses        = { method = "POST", url = "/v1/responses", display = "Responses" }
    models           = { method = "GET", url = "/v1/models", display = "List models" }
  }

  operation_id        = each.key
  api_name            = azurerm_api_management_api.openai.name
  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
  display_name        = each.value.display
  method              = each.value.method
  url_template        = each.value.url
}

resource "azurerm_api_management_api_policy" "openai" {
  api_name            = azurerm_api_management_api.openai.name
  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
  xml_content         = file("${path.module}/apim/api-policy.xml")

  depends_on = [azurerm_api_management_backend.aoai]
}

# Request logging plus custom metrics (needed by azure-openai-emit-token-metric).
resource "azapi_resource" "api_diagnostic" {
  type      = "Microsoft.ApiManagement/service/apis/diagnostics@2024-05-01"
  name      = "applicationinsights"
  parent_id = "${azapi_resource.apim.id}/apis/${azurerm_api_management_api.openai.name}"

  body = {
    properties = {
      loggerId                = azurerm_api_management_logger.appi.id
      alwaysLog               = "allErrors"
      verbosity               = "information"
      logClientIp             = true
      httpCorrelationProtocol = "W3C"
      metrics                 = true
      sampling = {
        samplingType = "fixed"
        percentage   = 100
      }
    }
  }
}

# ---------------------------------------------------------------------------
# One product + subscription per team, each with its own token budget
# ---------------------------------------------------------------------------
resource "azurerm_api_management_product" "team" {
  for_each = var.teams

  product_id            = each.key
  api_management_name   = local.apim_name
  resource_group_name   = azurerm_resource_group.ai.name
  display_name          = each.value.display_name
  description           = "Cost center ${each.value.cost_center}. Limit ${each.value.tokens_per_minute} tokens per minute."
  subscription_required = true
  approval_required     = false
  subscriptions_limit   = 1
  published             = true
}

resource "azurerm_api_management_product_api" "team" {
  for_each = var.teams

  product_id          = azurerm_api_management_product.team[each.key].product_id
  api_name            = azurerm_api_management_api.openai.name
  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
}

resource "azurerm_api_management_product_policy" "team" {
  for_each = var.teams

  product_id          = azurerm_api_management_product.team[each.key].product_id
  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
  xml_content = templatefile("${path.module}/apim/team-policy.xml.tftpl", {
    team              = each.key
    tokens_per_minute = each.value.tokens_per_minute
  })
}

resource "azurerm_api_management_subscription" "team" {
  for_each = var.teams

  api_management_name = local.apim_name
  resource_group_name = azurerm_resource_group.ai.name
  product_id          = azurerm_api_management_product.team[each.key].id
  display_name        = "${each.value.display_name} (${each.value.cost_center})"
  state               = "active"
  allow_tracing       = false
}

resource "azurerm_monitor_diagnostic_setting" "apim" {
  name                           = "to-law"
  target_resource_id             = azapi_resource.apim.id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.this.id
  log_analytics_destination_type = "Dedicated"

  enabled_log {
    category_group = "allLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}
