# Who is using the model, how much, and is anyone getting throttled.

resource "azurerm_monitor_action_group" "platform" {
  name                = "ag-${local.name}"
  resource_group_name = azurerm_resource_group.ai.name
  short_name          = "ailz"
  tags                = var.tags

  dynamic "email_receiver" {
    for_each = toset(local.alert_emails)
    content {
      name                    = "email-${index(local.alert_emails, email_receiver.value)}"
      email_address           = email_receiver.value
      use_common_alert_schema = true
    }
  }
}

# Fires when any team is being throttled by its token budget a lot.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "throttling" {
  name                 = "alert-${local.name}-token-throttling"
  resource_group_name  = azurerm_resource_group.ai.name
  location             = azurerm_resource_group.ai.location
  scopes               = [azurerm_application_insights.gateway.id]
  description          = "A team hit its token-per-minute limit more than 20 times in 15 minutes."
  severity             = 2
  evaluation_frequency = "PT5M"
  window_duration      = "PT15M"
  tags                 = var.tags

  criteria {
    query                   = <<-KQL
      requests
      | where resultCode == "429"
      | extend team = tostring(customDimensions["Product Name"])
      | summarize throttled = count() by team
    KQL
    time_aggregation_method = "Total"
    metric_measure_column   = "throttled"
    operator                = "GreaterThan"
    threshold               = 20

    dimension {
      name     = "team"
      operator = "Include"
      values   = ["*"]
    }

    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  action {
    action_groups = [azurerm_monitor_action_group.platform.id]
  }
}

resource "random_uuid" "workbook" {}

locals {
  # KQL snippet that maps APIM product IDs to team metadata, used for chargeback.
  teams_kql = join(", ", [
    for k, t in var.teams : "'${k}', '${replace(t.display_name, "'", "")}', '${t.cost_center}', ${t.tokens_per_minute}"
  ])

  q_tokens_by_team = <<-KQL
    customMetrics
    | where name in ("Prompt Tokens", "Completion Tokens")
    | extend team = tostring(customDimensions["Product ID"])
    | summarize tokens = sum(valueSum) by team, name
    | evaluate pivot(name, sum(tokens))
    | project team, prompt_tokens = column_ifexists("Prompt Tokens", 0.0), completion_tokens = column_ifexists("Completion Tokens", 0.0)
    | extend total_tokens = prompt_tokens + completion_tokens
    | order by total_tokens desc
  KQL

  q_chargeback = <<-KQL
    let teams = datatable(team: string, display: string, cost_center: string, tpm: long) [${local.teams_kql}];
    customMetrics
    | where name in ("Prompt Tokens", "Completion Tokens")
    | extend team = tostring(customDimensions["Product ID"])
    | summarize prompt = sumif(valueSum, name == "Prompt Tokens"), completion = sumif(valueSum, name == "Completion Tokens") by team
    | join kind=rightouter teams on team
    | extend team = coalesce(team, team1), prompt = coalesce(prompt, 0.0), completion = coalesce(completion, 0.0)
    | extend est_cost = round(prompt / 1000.0 * ${var.price_per_1k_tokens.prompt} + completion / 1000.0 * ${var.price_per_1k_tokens.completion}, 4)
    | project Team = display, ["Cost center"] = cost_center, ["TPM limit"] = tpm, ["Prompt tokens"] = prompt, ["Completion tokens"] = completion, ["Est. cost"] = est_cost
    | order by ["Est. cost"] desc
  KQL

  q_tokens_over_time = <<-KQL
    customMetrics
    | where name == "Total Tokens"
    | extend team = tostring(customDimensions["Product ID"])
    | summarize tokens = sum(valueSum) by team, bin(timestamp, 5m)
    | render timechart
  KQL

  q_throttling = <<-KQL
    requests
    | extend team = tostring(customDimensions["Product Name"])
    | summarize calls = count(), throttled = countif(resultCode == "429"), errors = countif(toint(resultCode) >= 500), p95_ms = percentile(duration, 95) by team
    | extend throttled_pct = round(100.0 * throttled / calls, 1)
    | order by throttled desc
  KQL

  workbook_query = { for k, q in {
    tokens_by_team  = { title = "Tokens by team", query = local.q_tokens_by_team, viz = "barchart" }
    tokens_timeline = { title = "Tokens over time", query = local.q_tokens_over_time, viz = "timechart" }
    chargeback      = { title = "Chargeback (estimated)", query = local.q_chargeback, viz = "table" }
    throttling      = { title = "Throttling, errors and latency by team", query = local.q_throttling, viz = "table" }
    } : k => {
    type = 3
    name = k
    content = {
      version       = "KqlItem/1.0"
      title         = q.title
      query         = q.query
      size          = 0
      timeContext   = { durationMs = 86400000 }
      queryType     = 0
      resourceType  = "microsoft.insights/components"
      visualization = q.viz
    }
  } }
}

resource "azurerm_application_insights_workbook" "ai_usage" {
  name                = random_uuid.workbook.result
  resource_group_name = azurerm_resource_group.ai.name
  location            = azurerm_resource_group.ai.location
  display_name        = "AI Gateway - token usage and chargeback"
  source_id           = lower(azurerm_application_insights.gateway.id)
  category            = "workbook"
  tags                = var.tags

  data_json = jsonencode({
    version = "Notebook/1.0"
    items = concat(
      [{
        type = 1
        name = "header"
        content = {
          json = "## AI Gateway\nToken usage per team from the APIM `azure-openai-emit-token-metric` policy. Costs are estimates based on the per-1K token prices in Terraform."
        }
      }],
      [for k in ["tokens_by_team", "tokens_timeline", "chargeback", "throttling"] : local.workbook_query[k]]
    )
    isLocked = false
  })
}

# ---------------------------------------------------------------------------
# Budget for the whole landing zone
# ---------------------------------------------------------------------------
resource "azurerm_consumption_budget_resource_group" "ai" {
  name              = "budget-${local.name}"
  resource_group_id = azurerm_resource_group.ai.id
  amount            = var.monthly_budget
  time_grain        = "Monthly"

  time_period {
    start_date = formatdate("YYYY-MM-01'T'00:00:00Z", timestamp())
  }

  notification {
    enabled        = true
    threshold      = 50
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_groups = [azurerm_monitor_action_group.platform.id]
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Forecasted"
    contact_groups = [azurerm_monitor_action_group.platform.id]
  }

  lifecycle {
    ignore_changes = [time_period]
  }
}
