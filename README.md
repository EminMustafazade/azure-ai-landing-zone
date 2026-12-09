# Azure AI Landing Zone

Terraform for a small but complete Azure landing zone for generative AI workloads: a private Azure OpenAI deployment that teams can only reach through an AI gateway, with per-team token budgets, chargeback reporting and Azure Policy guardrails.

Most "let's try Azure OpenAI" setups end up as one public endpoint and a shared API key in five different apps. Nobody knows who used what, one runaway script can eat the whole quota, and the key never gets rotated. This repo shows what the platform side should look like before teams start building on it.

[![CI](https://github.com/EminMustafazade/azure-ai-landing-zone/actions/workflows/ci.yml/badge.svg)](https://github.com/EminMustafazade/azure-ai-landing-zone/actions/workflows/ci.yml)

## What you get

| Concern | How it's handled |
|---|---|
| **Network isolation** | Azure OpenAI has public network access disabled and is only reachable through a private endpoint in the AI spoke. An NSG on that subnet allows 443 from the gateway subnet and denies everything else. |
| **No shared keys** | API key auth is disabled on Azure OpenAI. The gateway calls the model with its managed identity (`Cognitive Services OpenAI User`). Teams only ever hold a gateway subscription key that can be revoked per team. |
| **Fair use** | Each team is an APIM product with its own `azure-openai-token-limit`. When a team runs out of tokens for the minute, the gateway returns 429 and the request never reaches the model. Other teams are unaffected. |
| **Chargeback** | `azure-openai-emit-token-metric` records prompt and completion tokens per team. An Azure Monitor workbook turns that into tokens per team, a usage timeline and an estimated cost per cost center. |
| **Content safety** | The deployment uses a custom content filter (blocking at Low severity for hate, sexual, violence and self-harm, plus jailbreak and indirect prompt attack shields) instead of the default one. |
| **Guardrails that outlive Terraform** | A custom Azure Policy initiative on the resource group denies public AI endpoints, key-based auth, unapproved models and other regions. This catches changes made in the portal too. |
| **Cost** | A resource group budget with alerts at 50% actual and 100% forecast, a capped Log Analytics daily quota, and a one-click apply, test and destroy pipeline. |
| **Resilience** | A circuit breaker on the APIM backend trips on repeated 429/5xx responses from the model so callers fail fast. |

## Architecture

```mermaid
flowchart LR
    subgraph Teams
        A[Support bot<br/>key A, 6000 TPM]
        B[Finance analytics<br/>key B, 1500 TPM]
    end

    subgraph RG[rg-ailz-xxxx]
        subgraph HUB[Hub VNet 10.10.0.0/22]
            GW[API Management Standard v2<br/>AI gateway<br/>token limits, token metrics,<br/>managed identity]
        end
        subgraph SPOKE[AI spoke VNet 10.20.0.0/22]
            PE[Private endpoint<br/>NSG: 443 from gateway only]
        end
        AOAI[Azure OpenAI<br/>gpt-5-mini<br/>public access off, keys off,<br/>strict content filter]
        DNS[(privatelink.openai.azure.com)]
        MON[App Insights + Log Analytics<br/>workbook, 429 alert]
        POL{{Azure Policy initiative<br/>+ budget}}
    end

    A -- api-key --> GW
    B -- api-key --> GW
    GW -- Entra ID token<br/>via VNet integration + peering --> PE --> AOAI
    GW -. resolves .-> DNS
    GW -- token metrics --> MON
    AOAI -- audit + request logs --> MON
    X[Anyone on the internet] -. 403 .-> AOAI
```

More detail, including the request path and why each piece is there, is in [docs/architecture.md](docs/architecture.md).

## Repository layout

```
infra/
  main.tf            resource group, Log Analytics, Application Insights
  network.tf         hub and spoke, peering, NSGs, private DNS
  openai.tf          Azure OpenAI account, content filter, deployment, private endpoint, diagnostics
  apim.tf            AI gateway: APIM v2 with VNet integration, API, backend, per-team products
  apim/              policy XML (API level and per-team template)
  policy.tf          custom policy definitions, initiative and assignment
  policies/          policy rules as JSON
  monitoring.tf      action group, throttling alert, chargeback workbook, budget
  tests/             terraform test files (plan-level, mocked providers)
scripts/
  bootstrap.sh       one-time OIDC + state storage setup
  smoke_test.py      live checks against a deployed environment
tests/               unit tests for the smoke test
.github/workflows/
  ci.yml             fmt, validate, terraform test, tflint, checkov, pytest, AI PR review
  deploy.yml         plan / apply / apply-test-destroy / destroy with OIDC
```

## Testing

**Without Azure (every PR).** `terraform test` runs plan-level tests against mocked `azurerm` and `azapi` providers. They assert the things that matter rather than the things that are easy to check:

- the model has public access and key auth disabled, and a private endpoint
- the deployment uses the strict content filter with the jailbreak shield, and its version is pinned
- the private endpoint subnet only allows 443 from the gateway and ends with deny-all
- the gateway authenticates with managed identity and emits token metrics
- every team gets its own product, subscription and token limit
- the policy initiative gets the allowed model list, and a budget exists
- bad inputs (prefix format, tiny token limits) are rejected

CI also runs `fmt`, `validate`, `tflint` and `checkov` (55 passed, 3 skipped with the reason written next to each skip). PRs get an AI review from [ai-terraform-pr-reviewer](https://github.com/EminMustafazade/ai-terraform-pr-reviewer).

**Against Azure (on demand).** After `apply`, `scripts/smoke_test.py` checks the deployed environment from the outside:

1. Calling Azure OpenAI directly returns 403, so the model is not on the internet.
2. Calling the gateway without a key returns 401.
3. Each team's key gets a 200 with token usage and a remaining-tokens header.
4. Hammering the smallest team's quota ends in a 429 with `Retry-After`.

The results land in the GitHub Actions job summary.

## Results from a live run

From a real `apply-test-destroy` run ([run 48233171239](https://github.com/EminMustafazade/azure-ai-landing-zone/actions/runs/48233171239): gpt-5-mini, East US 2, two teams). All five checks passed:

| Check | Result |
|---|---|
| Azure OpenAI called directly with a valid, authorized token | 403, "Public access is disabled" |
| Gateway without a key | 401 |
| `support-bot` key | 200, token usage and remaining budget in headers |
| `finance-analytics` key | 200 |
| `finance-analytics` at 1,500 TPM, repeated calls | 429 after 11 calls (about 2,310 tokens), `Retry-After: 7` |
| Apply | 52 resources in about 5 minutes |
| Destroy | 52 resources, nothing left behind |

Gotchas hit along the way:

- **An anonymous request can't prove network isolation.** Azure OpenAI answers 401 to a request with no credentials before it evaluates network rules, so "401 from the internet" says nothing about whether the endpoint is private. The smoke test now calls the model directly with a token for an identity that holds the OpenAI User role. The only acceptable answer is 403.
- **GitHub OIDC subjects can include owner and repo IDs** (`repo:owner@123/name@456:ref:...`). A federated credential that only matches `repo:owner/name:...` fails with AADSTS700213. `bootstrap.sh` registers both forms.
- **Azure flags rapid deploy/destroy cycles of Azure OpenAI deployments.** After several cycles in about an hour, creating the deployment failed with "Our system has detected this request as unusual activity for your account". Space test runs out.
- **"Created" does not mean "ready" for Azure OpenAI.** The account can still be provisioning when Terraform moves on, and a private endpoint attached then fails with `AccountProvisioningStateInvalid`. The private endpoint now waits for the model deployment, which only succeeds once the account is ready. A failed create like that never reaches Terraform state, so the destroy step also falls back to deleting the resource group.

## Deploying

1. **One-time setup.** From Azure Cloud Shell (bash):

   ```bash
   git clone https://github.com/EminMustafazade/azure-ai-landing-zone && cd azure-ai-landing-zone
   PUBLISHER_EMAIL=you@example.com bash ./scripts/bootstrap.sh
   ```

   This creates a state storage account (Entra ID auth only), an app registration with a federated credential for this repo's `main` branch, the role assignments the pipeline needs, and the GitHub variables the workflows read. No client secrets are created.

2. **Run it.** In GitHub, go to Actions, then Deploy, then Run workflow, and choose:
   - `plan` to see what would be created
   - `apply-test-destroy` to deploy, run the smoke test and tear everything down in one run (the cheapest way to try it)
   - `apply` to keep it running, then `destroy` later

Typical apply time is 15 to 25 minutes, most of it API Management.

## Cost

API Management Standard v2 is the main cost. It is billed per hour whether or not it gets traffic, roughly a dollar an hour per unit at list price. Azure OpenAI on Global Standard is pay per token. A full `apply-test-destroy` run usually costs a few dollars. Leaving it running for a month does not, which is why the budget alert exists.

## Design notes

- **Why APIM and not just private endpoints?** Private endpoints solve "who can reach it", not "who used how much" or "stop one team from starving the others". Token limits, token metrics and key-per-team need a gateway.
- **Why Standard v2?** It's the smallest APIM tier with outbound VNet integration, which is what lets the gateway reach a model with public access turned off. It also deploys in minutes instead of the 30 to 45 of the classic tiers.
- **Why azapi for the APIM service?** The v2 SKU and VNet integration properties map 1:1 to the ARM API, so there is no provider abstraction to work around. Everything inside the service uses `azurerm`.
- **Why the resource group scope for policy?** So you can deploy this into a subscription that already has other things in it without the deny rules affecting them. In a real platform the initiative would be assigned at a management group.
- **Why the v1 API path?** `/openai/v1/...` is the OpenAI-compatible surface, so clients can use the standard OpenAI SDK by pointing `base_url` at the gateway and passing their team key.

## Calling it

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://<gateway>.azure-api.net/openai/v1",
    api_key="unused",
    default_headers={"api-key": "<team subscription key>"},
)
resp = client.chat.completions.create(
    model="gpt-5-mini",
    messages=[{"role": "user", "content": "Hello"}],
)
```

## Roadmap

- Customer-managed keys for Azure OpenAI (Key Vault with purge protection)
- Second region behind an APIM backend pool for failover
- Semantic caching with Azure Managed Redis
- Azure Firewall in the hub for egress control
- Management group assignment of the policy initiative

## License

MIT
