# Guardrails as Azure Policy, so the rules hold even for changes made outside Terraform
# (portal clicks, other pipelines). Definitions live at subscription scope; the
# initiative is assigned only to this landing zone's resource group.

locals {
  ai_policies = {
    deny-public-network = {
      display_name = "AI services must not allow public network access"
      description  = "Azure OpenAI and other Cognitive Services accounts must disable public network access and be reached through private endpoints."
      file         = "deny-public-network.json"
      parameters = {
        effect = { type = "String", allowedValues = ["Audit", "Deny", "Disabled"], defaultValue = "Deny" }
      }
    }
    require-entra-auth = {
      display_name = "AI services must use Entra ID authentication only"
      description  = "Cognitive Services accounts must disable local (API key) authentication."
      file         = "require-entra-auth.json"
      parameters = {
        effect = { type = "String", allowedValues = ["Audit", "Deny", "Disabled"], defaultValue = "Deny" }
      }
    }
    allowed-models = {
      display_name = "Only approved AI models may be deployed"
      description  = "Restricts Azure OpenAI deployments to an approved list of model names."
      file         = "allowed-models.json"
      parameters = {
        effect        = { type = "String", allowedValues = ["Audit", "Deny", "Disabled"], defaultValue = "Deny" }
        allowedModels = { type = "Array", metadata = { displayName = "Allowed model names" } }
      }
    }
  }
}

resource "azurerm_policy_definition" "ai" {
  for_each = local.ai_policies

  name         = "${local.name}-${each.key}"
  policy_type  = "Custom"
  mode         = "All"
  display_name = "[AI LZ] ${each.value.display_name}"
  description  = each.value.description
  metadata     = jsonencode({ category = "AI Landing Zone", version = "1.0.0" })
  policy_rule  = file("${path.module}/policies/${each.value.file}")
  parameters   = jsonencode(each.value.parameters)
}

resource "azurerm_policy_set_definition" "ai_guardrails" {
  name         = "${local.name}-ai-guardrails"
  policy_type  = "Custom"
  display_name = "[AI LZ] AI guardrails"
  description  = "Network isolation, identity-only access, approved models and allowed regions for AI workloads."
  metadata     = jsonencode({ category = "AI Landing Zone", version = "1.0.0" })

  parameters = jsonencode({
    allowedModels    = { type = "Array" }
    allowedLocations = { type = "Array" }
  })

  policy_definition_reference {
    reference_id         = "denyPublicNetwork"
    policy_definition_id = azurerm_policy_definition.ai["deny-public-network"].id
    parameter_values     = jsonencode({ effect = { value = "Deny" } })
  }

  policy_definition_reference {
    reference_id         = "requireEntraAuth"
    policy_definition_id = azurerm_policy_definition.ai["require-entra-auth"].id
    parameter_values     = jsonencode({ effect = { value = "Deny" } })
  }

  policy_definition_reference {
    reference_id         = "allowedModels"
    policy_definition_id = azurerm_policy_definition.ai["allowed-models"].id
    parameter_values = jsonencode({
      effect        = { value = "Deny" }
      allowedModels = { value = "[parameters('allowedModels')]" }
    })
  }

  # Built-in: Allowed locations
  policy_definition_reference {
    reference_id         = "allowedLocations"
    policy_definition_id = "/providers/Microsoft.Authorization/policyDefinitions/e56962a6-4747-49cd-b67b-bf8b01975c4c"
    parameter_values = jsonencode({
      listOfAllowedLocations = { value = "[parameters('allowedLocations')]" }
    })
  }
}

resource "azurerm_resource_group_policy_assignment" "ai_guardrails" {
  name                 = "ai-guardrails"
  display_name         = "[AI LZ] AI guardrails"
  resource_group_id    = azurerm_resource_group.ai.id
  policy_definition_id = azurerm_policy_set_definition.ai_guardrails.id

  parameters = jsonencode({
    allowedModels    = { value = var.allowed_models }
    allowedLocations = { value = [var.location, "global"] }
  })

  non_compliance_message {
    content = "Blocked by the AI landing zone guardrails. AI services must be private, use Entra ID auth, use an approved model and stay in the approved region."
  }
}
