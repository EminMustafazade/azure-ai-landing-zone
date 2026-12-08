#!/usr/bin/env bash
# One-time setup so GitHub Actions can deploy the landing zone with OIDC (no secrets).
#
# Creates:
#   - a resource group + storage account for Terraform state (Entra ID auth only)
#   - an app registration with a federated credential for this repo's main branch
#   - role assignments the pipeline needs
#   - GitHub repo variables with the IDs the workflow reads
#
# Run from Azure Cloud Shell (bash) or anywhere with az + gh logged in:
#   PUBLISHER_EMAIL=you@example.com bash ./scripts/bootstrap.sh
set -euo pipefail

REPO="${REPO:-EminMustafazade/azure-ai-landing-zone}"
LOCATION="${LOCATION:-eastus2}"
STATE_RG="${STATE_RG:-rg-ailz-tfstate}"
STATE_CONTAINER="${STATE_CONTAINER:-tfstate}"
APP_NAME="${APP_NAME:-gh-azure-ai-landing-zone}"
PUBLISHER_EMAIL="${PUBLISHER_EMAIL:?Set PUBLISHER_EMAIL to the email that should own the APIM instance and get alerts}"
# Optional: copy Azure OpenAI settings from the PR reviewer project so PRs here get AI reviews too.
REVIEWER_RG="${REVIEWER_RG:-rg-ai-tf-reviewer}"

SUBSCRIPTION_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
echo "Subscription: $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"
echo "Repo:         $REPO"

echo "Registering resource providers (no-op if already registered)"
for ns in Microsoft.ApiManagement Microsoft.CognitiveServices Microsoft.Network Microsoft.Insights \
          Microsoft.OperationalInsights Microsoft.Consumption Microsoft.PolicyInsights Microsoft.Storage; do
  az provider register --namespace "$ns" -o none
done

echo "Terraform state storage"
az group create -n "$STATE_RG" -l "$LOCATION" --tags workload=ai-landing-zone purpose=tfstate -o none
STATE_SA=$(az storage account list -g "$STATE_RG" --query "[0].name" -o tsv)
if [ -z "$STATE_SA" ]; then
  STATE_SA="stailz$(openssl rand -hex 4)"
  az storage account create -n "$STATE_SA" -g "$STATE_RG" -l "$LOCATION" \
    --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false --allow-shared-key-access false -o none
fi
az storage container-rm create --storage-account "$STATE_SA" -n "$STATE_CONTAINER" -o none 2>/dev/null || true
STATE_SA_ID=$(az storage account show -n "$STATE_SA" -g "$STATE_RG" --query id -o tsv)
echo "  $STATE_SA/$STATE_CONTAINER"

echo "App registration + federated credential for GitHub Actions"
APP_ID=$(az ad app list --display-name "$APP_NAME" --query "[0].appId" -o tsv)
if [ -z "$APP_ID" ]; then
  APP_ID=$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)
fi
SP_ID=$(az ad sp list --filter "appId eq '$APP_ID'" --query "[0].id" -o tsv)
if [ -z "$SP_ID" ]; then
  SP_ID=$(az ad sp create --id "$APP_ID" --query id -o tsv)
fi
# GitHub can send either the classic subject (repo:owner/name:...) or the newer
# immutable one that includes the owner and repo IDs. Register both.
REPO_IDS=$(gh api "repos/$REPO" --jq '"\(.owner.id) \(.id)"')
OWNER_ID=${REPO_IDS% *}
REPO_ID=${REPO_IDS#* }
add_fic() {
  local name="$1" subject="$2"
  if ! az ad app federated-credential list --id "$APP_ID" --query "[].name" -o tsv | grep -qx "$name"; then
    az ad app federated-credential create --id "$APP_ID" --parameters "{
      \"name\": \"$name\",
      \"issuer\": \"https://token.actions.githubusercontent.com\",
      \"subject\": \"$subject\",
      \"audiences\": [\"api://AzureADTokenExchange\"]
    }" -o none
  fi
}
add_fic "github-main" "repo:$REPO:ref:refs/heads/main"
add_fic "github-main-ids" "repo:${REPO%%/*}@${OWNER_ID}/${REPO#*/}@${REPO_ID}:ref:refs/heads/main"
echo "  client id $APP_ID"

echo "Role assignments (waiting for the service principal to replicate)"
assign() {
  local role="$1" scope="$2"
  for i in 1 2 3 4 5 6; do
    if az role assignment create --assignee-object-id "$SP_ID" --assignee-principal-type ServicePrincipal \
         --role "$role" --scope "$scope" -o none 2>/dev/null; then
      echo "  $role"
      return 0
    fi
    sleep 10
  done
  echo "  could not assign $role (check it manually)" >&2
}
SUB_SCOPE="/subscriptions/$SUBSCRIPTION_ID"
assign "Contributor" "$SUB_SCOPE"
assign "Resource Policy Contributor" "$SUB_SCOPE"            # custom policy definitions + assignments
assign "Role Based Access Control Administrator" "$SUB_SCOPE" # gateway identity -> OpenAI role assignment
assign "Storage Blob Data Contributor" "$STATE_SA_ID"         # Terraform state with Entra ID auth

echo "GitHub repo variables"
gh variable set AZURE_CLIENT_ID       --repo "$REPO" --body "$APP_ID"
gh variable set AZURE_TENANT_ID       --repo "$REPO" --body "$TENANT_ID"
gh variable set AZURE_SUBSCRIPTION_ID --repo "$REPO" --body "$SUBSCRIPTION_ID"
gh variable set TFSTATE_RG            --repo "$REPO" --body "$STATE_RG"
gh variable set TFSTATE_SA            --repo "$REPO" --body "$STATE_SA"
gh variable set TFSTATE_CONTAINER     --repo "$REPO" --body "$STATE_CONTAINER"
gh variable set PUBLISHER_EMAIL       --repo "$REPO" --body "$PUBLISHER_EMAIL"

AOAI=$(az cognitiveservices account list -g "$REVIEWER_RG" --query "[0].name" -o tsv 2>/dev/null || true)
if [ -n "$AOAI" ]; then
  echo "Reusing Azure OpenAI '$AOAI' for AI reviews on pull requests"
  gh variable set AZURE_OPENAI_ENDPOINT --repo "$REPO" \
    --body "$(az cognitiveservices account show -n "$AOAI" -g "$REVIEWER_RG" --query properties.endpoint -o tsv)"
  gh variable set AZURE_OPENAI_DEPLOYMENT --repo "$REPO" --body "gpt-5-mini"
  gh secret set AZURE_OPENAI_API_KEY --repo "$REPO" \
    --body "$(az cognitiveservices account keys list -n "$AOAI" -g "$REVIEWER_RG" --query key1 -o tsv)"
fi

echo
echo "Done. In GitHub: Actions > Deploy > Run workflow > apply-test-destroy"
