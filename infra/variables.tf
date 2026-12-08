variable "prefix" {
  description = "Short lowercase prefix used in every resource name."
  type        = string
  default     = "ailz"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,7}$", var.prefix))
    error_message = "prefix must be 2-8 lowercase letters or digits and start with a letter."
  }
}

variable "location" {
  description = "Azure region for everything in the landing zone."
  type        = string
  default     = "eastus2"
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    workload    = "ai-landing-zone"
    environment = "sandbox"
    managed_by  = "terraform"
  }
}

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------
variable "hub_address_space" {
  description = "Hub VNet: shared services and the AI gateway's outbound integration subnet."
  type        = string
  default     = "10.10.0.0/22"
}

variable "spoke_address_space" {
  description = "AI spoke VNet: private endpoints for model and data services."
  type        = string
  default     = "10.20.0.0/22"
}

# ---------------------------------------------------------------------------
# Model
# ---------------------------------------------------------------------------
variable "model" {
  description = "Azure OpenAI model deployed behind the gateway. The deployment name matches the model name."
  type = object({
    name     = string
    version  = string
    sku      = string
    capacity = number
  })
  default = {
    name     = "gpt-5-mini"
    version  = "2025-08-07"
    sku      = "GlobalStandard"
    capacity = 20
  }
}

variable "allowed_models" {
  description = "Models that Azure Policy allows to be deployed in the AI resource group."
  type        = list(string)
  default     = ["gpt-5-mini", "text-embedding-3-small"]
}

# ---------------------------------------------------------------------------
# AI gateway (API Management)
# ---------------------------------------------------------------------------
variable "publisher_email" {
  description = "Email shown as the API Management publisher. Required by Azure."
  type        = string
}

variable "publisher_name" {
  description = "Publisher name shown in API Management."
  type        = string
  default     = "AI Platform Team"
}

variable "teams" {
  description = <<-EOT
    Teams that consume the model through the gateway. Each team gets its own APIM product,
    subscription key and token-per-minute limit, and its usage is reported separately.
  EOT
  type = map(object({
    display_name      = string
    tokens_per_minute = number
    cost_center       = string
  }))
  default = {
    support-bot = {
      display_name      = "Customer Support Bot"
      tokens_per_minute = 6000
      cost_center       = "CC-1001"
    }
    finance-analytics = {
      display_name      = "Finance Analytics"
      tokens_per_minute = 1500
      cost_center       = "CC-2002"
    }
  }

  validation {
    condition     = alltrue([for k, t in var.teams : can(regex("^[a-z0-9-]{3,40}$", k)) && t.tokens_per_minute >= 100])
    error_message = "Team keys must be 3-40 chars of a-z, 0-9 or '-', and tokens_per_minute must be at least 100."
  }
}

# ---------------------------------------------------------------------------
# Cost guardrails
# ---------------------------------------------------------------------------
variable "monthly_budget" {
  description = "Monthly budget for the landing zone resource group, in the billing currency."
  type        = number
  default     = 25
}

variable "alert_emails" {
  description = "Who gets budget and throttling alerts. Defaults to the publisher email when empty."
  type        = list(string)
  default     = []
}

variable "price_per_1k_tokens" {
  description = "Used only for the chargeback estimate in the workbook. Check current Azure OpenAI pricing for your model and region."
  type = object({
    prompt     = number
    completion = number
  })
  default = {
    prompt     = 0.00025
    completion = 0.002
  }
}

variable "grant_deployer_data_access" {
  description = "Give the deploying identity the OpenAI User role so the smoke test can call the model directly with a valid token (and prove the network still blocks it)."
  type        = bool
  default     = true
}
