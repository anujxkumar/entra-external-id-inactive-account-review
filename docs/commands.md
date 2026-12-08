# External ID inactive account review: commands

Production names: Function App `fa-ext-id-review` (rg-functionapps), Logic Apps `la-extid-inactive-user-report` and
`la-extid-inactive-user-disable`, Key Vault `kv-identity-01`, Function storage `stidentityreports01`.
Replace the `<...>` values. Cloud Shell commands work in Bash and PowerShell unless marked.

## Files here
| File | Use |
|---|---|
| ExternalID-InactiveReview-v4.1/ | Full package: README-Deployment.md, deploy.config, deploy-all.sh, grant-mail-send.sh, both ARM templates, function code |
| ExternalID-InactiveReview-v4.1/azuredeploy-review-function.json | Function App template; storage account may be in another subscription / resource group |
| azuredeploy-extid-logicapps-multitenant.json | Logic App template where ONE pair of Logic Apps serves several External ID tenants (Tenants parameter) - test before production use |
| extid-review-function-code.zip | Function code ready to publish (function_app.py, host.json, requirements.txt) |

## 1. Scripted deployment (Cloud Shell, Bash)
```bash
# upload the folder ExternalID-InactiveReview-v4.1 (or a zip of it) to Cloud Shell
cd ExternalID-InactiveReview-v4.1
code deploy.config                      # fill every value; keep one TENANTS line per External ID tenant
bash deploy-all.sh deploy.config        # 5-8 minutes; prints redirect URI, review link, Logic App principal IDs
bash grant-mail-send.sh deploy.config   # Global / Privileged Role Administrator
```

## 2. Get the Function App identity's Application ID (for the Logic App template)
```bash
az ad sp show --id <function principal (object) ID> --query appId -o tsv
```

## 3. Publish the Function code (Flex Consumption)
```powershell
az account set -s "<subscription>"
az functionapp deployment source config-zip -g rg-functionapps -n fa-ext-id-review --src extid-review-function-code.zip --build-remote true
```
Functions `review` and `whoami` must appear under Function App > Overview > Functions.
`BlobUploadFailedException ... 403` = the storage account's network access blocks the Function App.

## 4. Function App setting that points to the disable Logic App
```powershell
az functionapp config appsettings set -g rg-functionapps -n fa-ext-id-review --settings "LA_BULK_URL_EXTERNAL=<bulkTriggerUrl>"
az functionapp config appsettings list -g rg-functionapps -n fa-ext-id-review --query "[?name=='LA_BULK_URL_EXTERNAL'].value" -o tsv
```
The suffix after `LA_BULK_URL_` must equal the `t=` value of the review link in capitals. The URL must not contain `sig=`.
Multi-tenant template: one setting per tenant, the same URL with `&tenant=<key>` at the end.

## 5. Microsoft Graph Mail.Send for both Logic App identities (PowerShell in Cloud Shell)
```powershell
$graph = az ad sp show --id 00000003-0000-0000-c000-000000000000 --query id -o tsv
foreach ($p in @("<reportPrincipalId>","<bulkPrincipalId>")) {
  @{principalId=$p; resourceId=$graph; appRoleId="b633e1c5-b582-4048-a93e-9f11b44c7e96"} | ConvertTo-Json -Compress | Out-File body.json -Encoding ascii
  az rest --method POST --url "https://graph.microsoft.com/v1.0/servicePrincipals/$p/appRoleAssignments" --body "@body.json"
}
# check: both list b633e1c5-b582-4048-a93e-9f11b44c7e96
foreach ($p in @("<reportPrincipalId>","<bulkPrincipalId>")) {
  az rest --method GET --url "https://graph.microsoft.com/v1.0/servicePrincipals/$p/appRoleAssignments" --query "value[].appRoleId" -o tsv
}
```
Bash equivalent:
```bash
GRAPH_SP=$(az ad sp show --id 00000003-0000-0000-c000-000000000000 --query id -o tsv)
for P in <reportPrincipalId> <bulkPrincipalId>; do
  az rest --method POST --url "https://graph.microsoft.com/v1.0/servicePrincipals/$P/appRoleAssignments" \
    --body "{\"principalId\":\"$P\",\"resourceId\":\"$GRAPH_SP\",\"appRoleId\":\"b633e1c5-b582-4048-a93e-9f11b44c7e96\"}"
done
```
Optional, Exchange Online PowerShell: limit Mail.Send to the sending mailbox.
```powershell
New-DistributionGroup -Name "ExtID-Automation-Senders" -Type Security -Members <sending mailbox>
New-ApplicationAccessPolicy -AppId <report LA appId>,<bulk LA appId> -PolicyScopeGroupId ExtID-Automation-Senders -AccessRight RestrictAccess -Description "ExtID Logic Apps send only as the sending mailbox"
```

## 6. Key Vault access for the Logic Apps
Vault with **access policies** (kv-identity-01):
```powershell
az keyvault set-policy -n kv-identity-01 --object-id <reportPrincipalId> --secret-permissions get
az keyvault set-policy -n kv-identity-01 --object-id <bulkPrincipalId> --secret-permissions get
```
Vault with **Azure RBAC**: role *Key Vault Secrets User* for both Logic App identities (vault or secret scope).
"does not have secrets get permission" = access policy model; "not authorized to perform action" = RBAC model.

## 7. Defender exclusions on the Function storage account (if malware scanning is on)
Portal: Storage account > Microsoft Defender for Cloud > Settings > Filter on-upload scans >
Exclude blobs with prefix = `azure-webjobs-,app-package-`.

## 8. Storage roles for the Function identity (container scope)
| Container | Role |
|---|---|
| azure-webjobs-hosts, azure-webjobs-secrets | Storage Blob Data Owner (Microsoft's minimum for AzureWebJobsStorage) |
| app-package-fa-ext-id-review | Storage Blob Data Contributor |

## 9. Checks
- `https://fa-ext-id-review.azurewebsites.net/api/whoami` - signed-in approver and roles
- `https://fa-ext-id-review.azurewebsites.net/api/review?t=external` - review page
- Report Logic App > Run > the email arrives
