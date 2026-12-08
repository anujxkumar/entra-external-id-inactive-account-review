#!/bin/bash
# Grants Microsoft Graph Mail.Send (application) to every Logic App identity listed in deploy.config.
# Needs Global Administrator or Privileged Role Administrator in the workforce tenant.
# Key Vault access is granted by the ARM template; this script only adds Mail.Send.
# Usage: bash grant-mail-send.sh deploy.config
set -euo pipefail
CFG=${1:-deploy.config}; source "$CFG"
az account set -s "$SUB"
G=$(az ad sp show --id 00000003-0000-0000-c000-000000000000 --query id -o tsv)
R=$(az ad sp show --id 00000003-0000-0000-c000-000000000000 --query "appRoles[?value=='Mail.Send'].id" -o tsv)
ARM="https://management.azure.com/subscriptions/$SUB/resourceGroups/$LA_RG/providers/Microsoft.Logic/workflows"
for line in "${TENANTS[@]}"; do
  IFS='|' read -r KEY TITLE EXT_TID GRAPH_ID SECRET LAR LAB EXCL <<< "$line"
  for LA in "$LAR" "$LAB"; do
    P=$(az rest --method get --url "$ARM/$LA?api-version=2019-05-01" --query identity.principalId -o tsv)
    if [ "$(az rest --method get --url "https://graph.microsoft.com/v1.0/servicePrincipals/$P/appRoleAssignments" --query "length(value[?appRoleId=='$R'])" -o tsv)" != "0" ]; then
      echo "$LA: Mail.Send already granted"
    else
      az rest --method post --url "https://graph.microsoft.com/v1.0/servicePrincipals/$P/appRoleAssignments" \
        --body "{\"principalId\":\"$P\",\"resourceId\":\"$G\",\"appRoleId\":\"$R\"}" -o none && echo "$LA: Mail.Send granted"
    fi
  done
done
echo "Optional: limit the sending mailbox with an Exchange application access policy / RBAC for Applications."
