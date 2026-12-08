# External ID inactive-account review – deployment guide (v4)

Finds Entra External ID customer accounts with no sign-in for 180 days, emails a weekly report, and lets a **signed-in Contoso
admin with the ExtID.Approver role** disable selected accounts. Every name is yours to choose (`deploy.config`); the
existing Key Vault is reused.

## What gets deployed

| Deployed once | Deployed per External ID tenant |
| --- | --- |
| Review Function App (Flex Consumption, Python) + plan, 3 private containers in an existing storage account, Microsoft sign-in (Easy Auth), Storage Blob Data Owner on those 3 containers only | Report Logic App (weekly email) and bulk-disable Logic App (review page, re-check, disable, summary email); Key Vault read access for both; bulk-disable locked to the Function App (SAS off, Entra policy) |

Nothing else: no runbooks, no VMs, no storage keys, no new secrets.

## Files

| File | Purpose |
| --- | --- |
| `deploy.config` | All names and settings – edit this only |
| `deploy-all.sh` | Deploys everything in order (idempotent, safe to re-run) |
| `grant-mail-send.sh` | Grants Graph Mail.Send to the Logic App identities |
| `azuredeploy-review-function.json` | ARM template – Function App, plan, containers, sign-in, storage roles |
| `azuredeploy-extid-logicapps.json` | ARM template – the two Logic Apps of one tenant, Key Vault access, lock-down |
| `function/` | Function code (`/api/review`, `/api/whoami`) |

## Prerequisites (check before the deployment window)

| # | Item | Who |
| --- | --- | --- |
| 1 | Per External ID tenant: Graph app registration with **User.ReadWrite.All** and **AuditLog.Read.All** (application, admin consent) and a client secret | External ID admin |
| 2 | Existing Key Vault (RBAC or access policies) and the secret name to use per tenant | Azure owner |
| 3 | Existing **StorageV2** account in the Function App resource group. If Defender malware scanning is on: *Storage account → Microsoft Defender for Cloud → Settings → Filter on-upload scans → Exclude blobs with prefix* = `azure-webjobs-,app-package-` → Save. Without this, the File Scanning Logic App deletes the Function App's files (the script stops if they are missing). | Azure owner |
| 4 | Sending mailbox (shared mailbox is fine) | Exchange admin |
| 5 | Deployer: Owner (or Contributor + User Access Administrator) on both resource groups and on the Key Vault | Azure owner |
| 6 | Global Administrator or Privileged Role Administrator for Mail.Send consent | Entra admin |
| 7 | Entra ID P1 (group assignment, Conditional Access) | — |

**Key Vault network:** Consumption Logic Apps are not a "trusted Microsoft service" for the Key Vault firewall. If the vault allows only selected networks / private endpoints, `Get_Secret` fails with *403 – Client address is not authorized*. Add the Logic Apps' outbound IP addresses for the region (Logic App → Properties → Outbound IP addresses) to the vault firewall, or keep these secrets in a vault with public access. Do not open the main vault to all networks for this.

## Step 0 – Graph app registration in each External ID tenant (10 minutes per tenant)

1. entra.microsoft.com → switch to the **External ID tenant** → App registrations → New registration → name per your convention, single tenant → Register. Copy the **Application (client) ID** (→ `TENANTS` line).
2. API permissions → Microsoft Graph → **Application** → `User.ReadWrite.All`, `AuditLog.Read.All` → **Grant admin consent**.
3. Certificates & secrets → New client secret (24 months; set a reminder) → store the value in the Key Vault in step 4.

## Step 1 – Sign-in app registration (workforce tenant, 5 minutes)

Entra admin center → App registrations → New registration:

| Setting | Value |
| --- | --- |
| Name | your convention, e.g. `<org>-extid-review-signin` |
| Supported account types | Single tenant |
| Redirect URI | Web: `https://<FUNC_APP>.azurewebsites.net/.auth/login/aad/callback` (the script prints it) |
| Authentication → Settings | Tick **ID tokens**; no secret, no certificate |
| API permissions | Microsoft Graph `User.Read` (delegated) → Grant admin consent |
| App roles → Create | Display name `External ID Approver`, member types Users/Groups, value **`ExtID.Approver`**, enabled |

Enterprise applications → the same app:

1. Properties → **Assignment required? = Yes** → Save.
2. Users and groups → Add → the admin group → role **External ID Approver**.
3. Conditional Access: include the app in the MFA policy.

Copy the **Application (client) ID** into `SIGNIN_CLIENT_ID`.

## Step 2 – Fill in deploy.config

Every value has a comment. One `TENANTS` line per External ID tenant:

```
key|email subject prefix|External ID tenant ID|Graph app client ID|Key Vault secret name|report Logic App name|disable Logic App name|excluded object IDs
```

`key` is short lowercase (e.g. `external`, `hipaa`); it appears in the review link `?t=<key>`.
Exclude admin or service accounts in the External ID tenant that must never be listed (comma-separated object IDs).

## Step 3 – Deploy

Azure portal → Cloud Shell (Bash) → upload the folder (or the zip and `unzip`), then:

```bash
cd ExternalID-InactiveReview-v4.1
bash deploy-all.sh deploy.config
```

The script: checks the storage account, Key Vault and Defender exclusions → deploys the Function App → deploys both
Logic Apps per tenant (SAS disabled, Function-only policy, Key Vault access) → writes the Function App settings
(`LA_BULK_URL_<KEY>`) → publishes the code → prints the review links, identities and next steps. Duration about 5–8 minutes.

## Step 4 – One-time grants

1. Add the printed redirect URI to the sign-in app (if not done in step 1).
2. `bash grant-mail-send.sh deploy.config` (Global / Privileged Role Administrator).
   Without a shell: Graph Explorer (`https://developer.microsoft.com/graph/graph-explorer?tenant=<workforce tenant id>`), consent `AppRoleAssignment.ReadWrite.All` + `Application.Read.All`, then for each Logic App identity **POST** `https://graph.microsoft.com/v1.0/servicePrincipals/<principalId>/appRoleAssignments` with `{"principalId":"<principalId>","resourceId":"<Microsoft Graph service principal id>","appRoleId":"b633e1c5-b582-4048-a93e-9f11b44c7e96"}`. The principal IDs are printed by `deploy-all.sh`.
   Recommended: restrict Mail.Send to the sending mailbox (Exchange `New-ApplicationAccessPolicy` or RBAC for Applications).
3. Key Vault → Secrets → add each Graph client secret under the secret name from `deploy.config`.

## Step 5 – Test

1. Run the report Logic App of one tenant (portal → Run). The email arrives with **Review / disable** links.
2. Open a link in a private window → Microsoft sign-in → review page lists the inactive accounts.
3. Untick all but one test account → **Disable selected accounts** → the page shows *Approved by: you*.
4. Summary email starts with *Approved by: you*; External ID shows the account disabled. Re-enable it.
5. Negative checks: an unassigned user is blocked at sign-in; `https://<FUNC_APP>.azurewebsites.net/api/review` from a command line returns 401; the Logic App trigger URL without a Function token returns 401.

## Changing things later

| Change | How |
| --- | --- |
| Add / remove approvers | Enterprise app → Users and groups (or the group) |
| Threshold, recipients, exclusions, names | Edit `deploy.config`, re-run `deploy-all.sh` |
| Rotate a Graph secret | New value in Key Vault under the same name |
| Add a tenant | Add a `TENANTS` line, re-run, run `grant-mail-send.sh` |
| Re-enable an account | External ID → Users → user → Account enabled = Yes |

## Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| Review link returns 404 | Code missing: Defender exclusions not set (File Scanning deleted the package) → set exclusions, re-run the script |
| "Access denied" for an admin | `ExtID.Approver` not assigned, or signed in before assignment → sign out and in |
| AADSTS50011 at sign-in | Redirect URI missing on the sign-in app |
| AADSTS50105 at sign-in | User not assigned to the enterprise app (expected for non-approvers) |
| Review page 502 / Logic App run 401 | Check the bulk-disable Logic App → Authorization: `appid` must equal the Function identity's app ID (re-run the script) |
| No emails | Mail.Send not granted, or `MAIL_FROM` not a valid mailbox |
| Logic App fails at Get_Secret | Secret missing in Key Vault or wrong secret name |

## Validation (test tenant)

Fresh deployment with new names (`func-extid-review-v4`, `la-extid-v4-report-test`, `la-extid-v4-disable-test`), existing Key Vault and existing storage account: all four steps succeeded; a second run succeeded unchanged (idempotent). Checks: Microsoft sign-in → review page listed 25 test accounts; disable from the review page reached the Logic App; a directly opened disable link → 403 Blocked; Logic App called with no token / an admin token / an old SAS signature → 401 / 403 / 401; Function identity has Storage Blob Data Owner on its 3 containers only; both Logic App identities have Key Vault Secrets User.
