# Architecture

## Request path

```mermaid
sequenceDiagram
    participant C as Team app
    participant G as APIM (AI gateway)
    participant D as Private DNS
    participant P as Private endpoint
    participant M as Azure OpenAI
    participant AI as App Insights

    C->>G: POST /openai/v1/chat/completions<br/>api-key: team key
    G->>G: Validate subscription key -> product (team)
    G->>G: azure-openai-token-limit<br/>(per subscription, tokens/min)
    alt team is out of tokens
        G-->>C: 429 + Retry-After
    else within budget
        G->>G: drop api-key header,<br/>get Entra ID token (managed identity)
        G->>D: resolve oai-xxx.openai.azure.com
        D-->>G: 10.20.0.x (private endpoint)
        G->>P: HTTPS over VNet integration + peering
        P->>M: request
        M-->>G: completion + usage
        G->>AI: Prompt/Completion/Total Tokens<br/>dimensions: Product ID, Subscription ID
        G-->>C: completion + x-ratelimit-remaining-tokens
    end
```

## Why each piece exists

**Hub VNet with a delegated gateway subnet.** APIM Standard v2 doesn't sit inside a VNet. It integrates outbound into a subnet delegated to `Microsoft.Web/serverFarms`. All of its calls to backends leave through that subnet, which is what lets it reach a private endpoint.

**AI spoke with the private endpoint.** Model and data services go in the spoke. The private endpoint subnet has `private_endpoint_network_policies = Enabled`, so the NSG actually applies to traffic going to the endpoint. The NSG allows 443 from the gateway subnet only, then denies everything else inbound. Adding a new consumer means adding an explicit rule.

**Private DNS zone linked to both VNets.** Without it, the gateway resolves the public IP of the OpenAI account and gets a 403, because public network access is disabled. The zone is linked to the hub because that's where the gateway's DNS queries come from.

**Azure OpenAI with keys disabled.** With `local_auth_enabled = false`, there's no key to leak. The only principal with data-plane access is the gateway's managed identity. Outbound network access from the account is restricted as well.

**Custom content filter.** The default filter blocks at Medium severity. This one blocks at Low for the four harm categories and turns on the jailbreak and indirect prompt attack shields. The model version is pinned (`NoAutoUpgrade`) so behaviour doesn't change under the teams.

**One APIM product per team.** Products are the natural unit for "a team": they hold the subscription keys, the token limit policy, and show up as a dimension in the token metrics. Rotating or revoking one team's access doesn't touch the others.

**Token metrics to Application Insights.** `azure-openai-emit-token-metric` writes prompt, completion and total tokens as custom metrics with the product and subscription as dimensions. The API diagnostic setting has `metrics: true`, which this policy needs. The workbook reads those metrics and joins them with team metadata from Terraform for a cost estimate per cost center.

**Throttling alert.** A scheduled query alert on App Insights `requests` fires when a team gets more than 20 429s in 15 minutes. That's usually a sign the team needs a higher limit or has a retry loop.

**Policy initiative.** Terraform makes the landing zone correct on day one. Policy keeps it correct when someone edits it in the portal on day thirty. The initiative denies:

| Rule | Effect |
|---|---|
| Cognitive Services account with public network access not `Disabled` | Deny |
| Cognitive Services account with local (key) auth enabled | Deny |
| Model deployment not in the approved list | Deny |
| Resources outside the approved region | Deny (built-in) |

**Budget.** It covers the whole resource group, so it includes APIM, Log Analytics and model usage. Alerts go to the same action group as the throttling alert.

## Identity and permissions

| Principal | Role | Scope | Why |
|---|---|---|---|
| APIM system identity | Cognitive Services OpenAI User | Azure OpenAI account | Call the model, nothing else |
| GitHub Actions (OIDC) | Contributor | Subscription | Create resources |
| GitHub Actions (OIDC) | Resource Policy Contributor | Subscription | Policy definitions and assignment |
| GitHub Actions (OIDC) | Role Based Access Control Administrator | Subscription | Assign the gateway's role |
| GitHub Actions (OIDC) | Storage Blob Data Contributor | State storage account | Terraform state over Entra ID |

The pipeline's permissions are broader than a production setup would allow. In a real platform, the RBAC role would carry a condition limiting which roles it can assign, and the policy work would live in a separate pipeline at management group level.
