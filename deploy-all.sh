#!/bin/bash
# External ID inactive-account review - full deployment.
#   1. Review Function App (Flex Consumption + Microsoft sign-in), deployed once.
#   2. Two Logic Apps per External ID tenant (weekly report + review/disable), locked to the Function App.
#   3. Function App settings (one Logic App URL per tenant) and code.
# Run in Azure Cloud Shell (Bash), workforce tenant, as Owner (or Contributor + User Access Administrator)
# of the resource groups and the Key Vault.   Usage:  bash deploy-all.sh deploy.config
# Safe to re-run: every step is idempotent.
set -euo pipefail
CFG=${1:-deploy.config}; [ -f "$CFG" ] || { echo "Config $CFG not found"; exit 1; }
# shellcheck disable=SC1090
source "$CFG"
HERE=$(cd "$(dirname "$0")" && pwd)
for v in SUB LOC FUNC_RG FUNC_APP FUNC_PLAN FUNC_STORAGE SIGNIN_CLIENT_ID KV_NAME KV_RG LA_RG MAIL_FROM MAIL_TO; do
  [ -n "${!v:-}" ] || { echo "Missing $v in $CFG"; exit 1; }
done
[ "${#TENANTS[@]}" -gt 0 ] || { echo "TENANTS is empty in $CFG"; exit 1; }
INACTIVE_DAYS=${INACTIVE_DAYS:-180}; SEND_WHEN_EMPTY=${SEND_WHEN_EMPTY:-false}
ASSIGN_STORAGE_ROLES=${ASSIGN_STORAGE_ROLES:-true}; APPROVER_ROLE=${APPROVER_ROLE:-ExtID.Approver}; ADMIN_OBJECT_ID=${ADMIN_OBJECT_ID:-}

say() { printf '\n== %s\n' "$*"; }
az account set -s "$SUB"
TID=$(az account show --query tenantId -o tsv)

say "Checks"
for g in "$FUNC_RG" "$LA_RG"; do
  az group show -n "$g" -o none 2>/dev/null || { echo "Creating resource group $g ($LOC)"; az group create -n "$g" -l "$LOC" -o none; }
done
SAID=$(az storage account show -n "$FUNC_STORAGE" -g "$FUNC_RG" --query id -o tsv) || { echo "Storage account $FUNC_STORAGE not found in $FUNC_RG"; exit 1; }
KIND=$(az storage account show --ids "$SAID" --query kind -o tsv)
[ "$KIND" = "StorageV2" ] || { echo "Storage account $FUNC_STORAGE is $KIND; StorageV2 required"; exit 1; }
KV_RBAC=$(az keyvault show -n "$KV_NAME" -g "$KV_RG" --query properties.enableRbacAuthorization -o tsv) || { echo "Key Vault $KV_NAME not found in $KV_RG"; exit 1; }
[ "$KV_RBAC" = "true" ] || KV_RBAC=false
echo "Storage $FUNC_STORAGE ($KIND), Key Vault $KV_NAME (RBAC: $KV_RBAC), tenant $TID"
DEFURL="https://management.azure.com$SAID/providers/Microsoft.Security/defenderForStorageSettings/current"
DEF=$(az rest --url "$DEFURL?api-version=2025-06-01" --query "properties.malwareScanning.onUpload" -o json 2>/dev/null || echo '')
if [ -z "$DEF" ]; then
  DEF=$(az rest --url "$DEFURL?api-version=2022-12-01-preview" --query "properties.malwareScanning.onUpload" -o json 2>/dev/null || echo '{}')
  if [ "$(echo "$DEF" | jq -r '.isEnabled // false')" = "true" ]; then
    echo "WARNING: Defender malware scanning is ON for $FUNC_STORAGE and its filters could not be read."
    echo "         Confirm prefixes azure-webjobs- and app-package- are excluded before continuing."
    read -r -p "Continue? (yes/no) " A; [ "$A" = "yes" ] || exit 1
  fi
  DEF='{}'
fi
if [ "$(echo "$DEF" | jq -r '.isEnabled // false')" = "true" ]; then
  EXC=$(echo "$DEF" | jq -r '(.filters.excludeBlobsWithPrefix // []) | join(" ")')
  case " $EXC " in *" azure-webjobs-"*) ;; *) MISSING=1;; esac
  case " $EXC " in *" app-package-"*) ;; *) MISSING=1;; esac
  if [ -n "${MISSING:-}" ]; then
    echo "STOP: Defender on-upload malware scanning is ON for $FUNC_STORAGE without the exclusions."
    echo "      Add prefixes  azure-webjobs-  and  app-package-  (Storage account > Microsoft Defender for Cloud >"
    echo "      Settings > Filter on-upload scans > Exclude blobs with prefix), save, then re-run."
    exit 1
  fi
  echo "Defender malware scanning ON, Function prefixes excluded: OK"
else
  echo "Defender malware scanning off on $FUNC_STORAGE (nothing to exclude)"
fi

say "1/4 Review Function App $FUNC_APP"
OUT=$(az deployment group create -g "$FUNC_RG" -n "extid-review-function" \
  --template-file "$HERE/azuredeploy-review-function.json" \
  --parameters functionAppName="$FUNC_APP" hostingPlanName="$FUNC_PLAN" storageAccountName="$FUNC_STORAGE" \
               signInClientId="$SIGNIN_CLIENT_ID" signInTenantId="$TID" approverRole="$APPROVER_ROLE" \
               assignStorageRoles="$ASSIGN_STORAGE_ROLES" location="$LOC" \
  --query properties.outputs -o json)
PRINC=$(echo "$OUT" | jq -r .functionPrincipalId.value)
HOST=$(echo "$OUT" | jq -r .functionHostName.value)
REDIRECT=$(echo "$OUT" | jq -r .signInRedirectUri.value)
MIAPP=""
for i in $(seq 1 12); do MIAPP=$(az ad sp show --id "$PRINC" --query appId -o tsv 2>/dev/null || true); [ -n "$MIAPP" ] && break; sleep 10; done
[ -n "$MIAPP" ] || { echo "Could not read the Function identity's app ID"; exit 1; }
echo "Function $HOST  identity principal $PRINC  app ID $MIAPP"

say "2/4 Logic Apps per External ID tenant"
SETTINGS=(); SUMMARY=()
for line in "${TENANTS[@]}"; do
  IFS='|' read -r KEY TITLE EXT_TID GRAPH_ID SECRET LAR LAB EXCL <<< "$line"
  case "$KEY" in ''|*[!a-z0-9]*) echo "Tenant key '$KEY': lowercase letters/digits only"; exit 1;; esac
  for v in TITLE EXT_TID GRAPH_ID SECRET LAR LAB; do [ -n "${!v}" ] || { echo "Tenant '$KEY': $v is empty"; exit 1; }; done
  EXCL_JSON=$(jq -cn --arg e "${EXCL:-}" '$e|split(",")|map(gsub("^\\s+|\\s+$";"")|ascii_downcase)|map(select(length>0))')
  jq -n --arg t "$EXT_TID" --arg c "$GRAPH_ID" --arg tp "$TITLE" --arg mf "$MAIL_FROM" --arg mt "$MAIL_TO" \
        --argjson d "$INACTIVE_DAYS" --argjson x "$EXCL_JSON" --argjson se "$SEND_WHEN_EMPTY" \
        --arg kv "$KV_NAME" --arg kvrg "$KV_RG" --argjson rbac "$KV_RBAC" --arg sn "$SECRET" --arg adm "$ADMIN_OBJECT_ID" \
        --arg lar "$LAR" --arg lab "$LAB" --arg url "https://$HOST/api/review?t=$KEY" --arg app "$MIAPP" --arg tid "$TID" --arg loc "$LOC" \
    '{externalTenantId:{value:$t},clientId:{value:$c},tenantLabel:{value:""},titlePrefix:{value:$tp},mailFrom:{value:$mf},mailTo:{value:$mt},
      inactiveDays:{value:$d},excludeIds:{value:$x},sendWhenEmpty:{value:$se},useExistingKeyVault:{value:true},keyVaultName:{value:$kv},
      keyVaultResourceGroup:{value:$kvrg},keyVaultUsesRbac:{value:$rbac},secretName:{value:$sn},adminObjectId:{value:$adm},
      reportLogicAppName:{value:$lar},bulkLogicAppName:{value:$lab},reviewUrl:{value:$url},reviewFunctionAppId:{value:$app},
      reviewIssuerTenantId:{value:$tid},location:{value:$loc}}' > "/tmp/la-$KEY.parameters.json"
  LOUT=$(az deployment group create -g "$LA_RG" -n "extid-logicapps-$KEY" \
    --template-file "$HERE/azuredeploy-extid-logicapps.json" --parameters "@/tmp/la-$KEY.parameters.json" \
    --query properties.outputs -o json)
  BURL=$(echo "$LOUT" | jq -r .bulkTriggerUrl.value)
  case "$BURL" in *sig=*) echo "ERROR: $LAB still has a SAS URL"; exit 1;; esac
  KEYU=$(echo "$KEY" | tr a-z A-Z)
  SETTINGS+=("LA_BULK_URL_$KEYU=$BURL")
  SUMMARY+=("$KEY: $LAR (report) + $LAB (disable); review link https://$HOST/api/review?t=$KEY; identities $(echo "$LOUT" | jq -r .reportPrincipalId.value) / $(echo "$LOUT" | jq -r .bulkPrincipalId.value)")
  echo "$KEY: $LAR + $LAB deployed (SAS disabled, Function-only policy)"
done

say "3/4 Function App settings"
az functionapp config appsettings set -g "$FUNC_RG" -n "$FUNC_APP" --settings "${SETTINGS[@]}" -o none
echo "Set: $(printf '%s ' "${SETTINGS[@]%%=*}")"

say "4/4 Function code"
ZIP=/tmp/extid-review-function.zip; rm -f "$ZIP"
(cd "$HERE/function" && zip -q "$ZIP" function_app.py host.json requirements.txt)
TK=$(az account get-access-token --query accessToken -o tsv)
DEP=""
for i in 1 2 3; do
  DEP=$(curl -s -X POST "https://$FUNC_APP.scm.azurewebsites.net/api/publish?RemoteBuild=true&Deployer=deploy-all" \
        -H "Authorization: Bearer $TK" -H "Content-Type: application/zip" --data-binary @"$ZIP" | tr -d '"' || true)
  [ -n "$DEP" ] && break; sleep 20
done
[ -n "$DEP" ] || { echo "Code publish failed"; exit 1; }
ST=""
for i in $(seq 1 30); do
  ST=$(curl -s -H "Authorization: Bearer $TK" "https://$FUNC_APP.scm.azurewebsites.net/api/deployments/$DEP" | jq -r '.status // empty' 2>/dev/null || true)
  [ "$ST" = "4" ] && break; [ "$ST" = "3" ] && { echo "Code deployment failed (status 3)"; exit 1; }
  [ -z "$ST" ] && [ "$i" -gt 3 ] && break   # Flex removes finished records quickly
  sleep 10
done
CODE=$(curl -s -o /dev/null -w '%{http_code}' "https://$HOST/api/review")
echo "Code deployment $DEP (status ${ST:-done}); unauthenticated call returns $CODE (expected 401)"

say "Done"
printf '%s\n' "${SUMMARY[@]}"
cat <<EOF

Next (admins, once):
 a) Sign-in app registration > Authentication > Web redirect URI:  $REDIRECT
 b) Graph Mail.Send for the Logic App identities:   bash grant-mail-send.sh $CFG
 c) Store each Graph client secret in Key Vault $KV_NAME under the secret names above.
 d) Test: README section "Test".
EOF
