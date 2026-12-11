# Entra External ID: weekly inactive-account review with approver sign-in

> **Use this when:** a Power Pages portal (or any app) signs customers in with **Microsoft Entra External ID**, and accounts with no sign-in for N days must be **reviewed weekly** and **disabled by an approved admin**, with an audit trail, without runbooks, VMs, storage keys or new secrets.
> **Platforms:** Entra External ID, Microsoft Graph, Azure Logic Apps (Consumption), Azure Functions (Flex Consumption, Python) with Easy Auth, Azure Key Vault, Exchange Online (Mail.Send) · **Effort:** ~1 h incl. app registrations · **Risk:** Medium (disables accounts; every disable needs an approver)

> [!NOTE]
> **In plain words:** Customer accounts on a website pile up, and accounts nobody uses are a security risk. This guide builds a weekly review: it lists accounts that haven't signed in for a set number of days, emails an admin, and disables them only when that admin approves, keeping a record of every decision.
>
> **Who it helps:** Anyone running a customer portal that uses Microsoft Entra External ID for sign-in.  
> **What you end up with:** A hands-off weekly clean-up with approvals and an audit trail, and no new servers or passwords to look after.  
> **Real-world size:** About an hour to set up.

**At a glance**

```mermaid
flowchart LR
  A["Entra External ID<br/>customer accounts"] --> B["Graph: last<br/>sign-in activity"]
  B --> C{"Inactive past<br/>threshold?"}
  C -- no --> D["Keep"]
  C -- yes --> E["Notify user"]
  E --> F["Disable"]
  F --> G["Delete after<br/>grace period"]
```

## Contents
- [Repository files](#repository-files)
- [1. How it works](#1-how-it-works)
- [2. Review / discovery](#2-review--discovery)
- [3. Planning](#3-planning)
- [4. Deployment, step by step](#4-deployment-step-by-step)
- [5. Validation & testing](#5-validation--testing)
- [6. Changing things later](#6-changing-things-later)
- [7. Troubleshooting](#7-troubleshooting)
- [8. Rollback](#8-rollback)
- [9. Findings & exceptions](#9-findings--exceptions)
- [10. Lessons learned](#10-lessons-learned)
- [References](#references)

## Repository files
| Path | What it is | Used in |
|---|---|---|
| [`deploy.config`](deploy.config) | All names and settings. The only file you edit | [Step 3](#step-3--fill-in-deployconfig) |
| [`deploy-all.sh`](deploy-all.sh) | Deploys everything in order (Cloud Shell, idempotent, safe to re-run) | [Step 4](#step-4--deploy-58-min) |
| [`grant-mail-send.sh`](grant-mail-send.sh) | Grants Graph `Mail.Send` to the Logic App identities | [Step 5](#step-5--one-time-grants) |
| [`azuredeploy-review-function.json`](azuredeploy-review-function.json) | ARM: Function App, Flex Consumption plan, 3 private containers in an existing storage account, Microsoft sign-in (Easy Auth), storage roles | [Step 4](#step-4--deploy-58-min) |
| [`azuredeploy-extid-logicapps.json`](azuredeploy-extid-logicapps.json) | ARM: report + bulk-disable Logic Apps for one External ID tenant, Key Vault access, lock-down (SAS off, Function-only policy) | [Step 4](#step-4--deploy-58-min) |
| [`function/function_app.py`](function/function_app.py) | Function code: `/api/review` (review page), `/api/whoami` | [How it works](#1-how-it-works) |
| [`function/host.json`](function/host.json), [`function/requirements.txt`](function/requirements.txt) | Function host settings and Python packages | [Step 4](#step-4--deploy-58-min) |
| [`docs/deployment.md`](docs/deployment.md) | The original deployment guide this README is based on | — |
| [`docs/commands.md`](docs/commands.md) | Useful CLI/PowerShell commands (Mail.Send grant, checks) | [Step 5](#step-5--one-time-grants) |

---

## 1. How it works
~~~text
Weekly (per External ID tenant)
  Report Logic App ── Graph (signInActivity) ──► accounts with no sign-in ≥ N days ──► email with "Review / disable" link
Admin opens link ──► Function App (Easy Auth, app role ExtID.Approver required, MFA via CA)
  review page lists accounts ──► admin unticks exceptions ──► "Disable selected"
  Function (managed identity) ──► bulk-disable Logic App (only callable by the Function) ──► re-checks each account,
                                   disables, sends summary "Approved by: <admin>"
~~~
- One Function App serves **every External ID tenant** (for example `external`, `hipaa`); each tenant has its own pair of Logic Apps and its own Graph app secret in Key Vault.
- Accounts without an email identity (admins, members) are never listed; extra object IDs can be excluded per tenant.

## 2. Review / discovery
| Question | Why |
|---|---|
| How many External ID tenants, and their tenant IDs? | One `TENANTS` line each |
| Inactivity threshold (for example 180 days) and report recipients | `INACTIVE_DAYS`, `MAIL_TO` |
| Who may approve disables? | A group assigned to the `ExtID.Approver` app role |
| Existing Key Vault (check its network rules) and storage account to reuse | Consumption Logic Apps aren't a trusted service for the Key Vault firewall |
| Is Defender malware scanning on the storage account? | Exclude the `azure-webjobs-` and `app-package-` prefixes, or the scanner deletes the Function's files |
| Sending mailbox | A shared mailbox is fine |

### Prerequisites
| # | Item | Who |
|---|---|---|
| 1 | Per External ID tenant: Graph app with **User.ReadWrite.All** and **AuditLog.Read.All** (application, admin consent) and a client secret | External ID admin |
| 2 | Existing Key Vault and the secret name per tenant | Azure owner |
| 3 | Existing **StorageV2** account in the Function App resource group (with Defender exclusions if scanning is on) | Azure owner |
| 4 | Deployer: Owner (or Contributor + User Access Administrator) on both resource groups and the Key Vault | Azure owner |
| 5 | Global Administrator or Privileged Role Administrator for the Mail.Send consent | Entra admin |
| 6 | Entra ID P1 (group assignment, Conditional Access) | — |

## 3. Planning
| Decision | Choice |
|---|---|
| Approval | Signed-in admin with an app role, MFA by Conditional Access; never "click a link to disable" |
| Disable path | Logic App with SAS disabled and an Entra authorization policy that accepts only the Function's identity |
| Secrets | One Graph client secret per External ID tenant in the existing Key Vault; nothing else |
| Re-check | The disable Logic App re-reads each account before disabling (it may have signed in since the report) |

---

## 4. Deployment, step by step

### Step 1 – Graph app in each External ID tenant (~10 min per tenant)
1. [entra.microsoft.com](https://entra.microsoft.com) → switch to the **External ID tenant** → **App registrations → New registration** → single tenant → Register. Copy the **Application (client) ID** (goes into the `TENANTS` line).
2. **API permissions → Microsoft Graph → Application** → `User.ReadWrite.All`, `AuditLog.Read.All` → **Grant admin consent**.
3. **Certificates & secrets → New client secret** (24 months; set a reminder). Keep the value for [Step 5](#step-5--one-time-grants).

### Step 2 – Sign-in app (workforce tenant, ~5 min)
Entra admin center → **App registrations → New registration**:

| Setting | Value |
|---|---|
| Name | your convention, for example `contoso-extid-review-signin` |
| Supported account types | Single tenant |
| Redirect URI | Web: `https://<FUNC_APP>.azurewebsites.net/.auth/login/aad/callback` (the script also prints it) |
| Authentication → Settings | Tick **ID tokens**; no secret, no certificate |
| API permissions | Microsoft Graph `User.Read` (delegated) → Grant admin consent |
| App roles → Create | Display name `External ID Approver`, member types Users/Groups, value **`ExtID.Approver`**, enabled |

Then in **Enterprise applications →** the same app:
1. **Properties → Assignment required? = Yes** → Save.
2. **Users and groups → Add** → the admin group → role **External ID Approver**.
3. **Conditional Access:** include the app in your MFA policy.

Copy the **Application (client) ID** into `SIGNIN_CLIENT_ID`.

### Step 3 – Fill in deploy.config
Edit [`deploy.config`](deploy.config); every value has a comment. Never put secrets in it.
```bash
SUB="<subscription ID>"
LOC="eastus"
FUNC_RG="rg-identity-automation"      # created if missing
FUNC_APP="func-extid-review"          # -> <name>.azurewebsites.net
FUNC_PLAN="asp-extid-review"          # Flex Consumption plan
FUNC_STORAGE="stshared01"             # EXISTING StorageV2 in FUNC_RG
SIGNIN_CLIENT_ID="<from Step 2>"
APPROVER_ROLE="ExtID.Approver"
KV_NAME="kv-shared";  KV_RG="rg-security"
LA_RG="rg-identity-automation"
MAIL_FROM="noreply-identity@contoso.com"
MAIL_TO="admin1@contoso.com,admin2@contoso.com"
INACTIVE_DAYS="180"
SEND_WHEN_EMPTY="false"
# key | subject prefix | External ID tenant ID | Graph app ID | KV secret name | report LA | disable LA | excluded object IDs
TENANTS=(
  "external|Power Pages (External)|<tenant-id>|<graph-app-id>|secret-extid-external-graph|la-extid-report-external|la-extid-disable-external|"
)
```
`key` is short lowercase; it appears in the review link as `?t=<key>`.

### Step 4 – Deploy (5–8 min)
1. If Defender malware scanning is on for `FUNC_STORAGE`: storage account → **Microsoft Defender for Cloud → Settings → Filter on-upload scans → Exclude blobs with prefix** = `azure-webjobs-,app-package-` → Save.
2. Azure portal → **Cloud Shell (Bash)** → upload the repo folder (or the zip and `unzip` it), then run [`deploy-all.sh`](deploy-all.sh):
   ```bash
   cd entra-external-id-inactive-account-review
   bash deploy-all.sh deploy.config
   ```
The script:
1. Checks the storage account, Key Vault and Defender exclusions.
2. Deploys the Function App from [`azuredeploy-review-function.json`](azuredeploy-review-function.json).
3. Deploys both Logic Apps per tenant from [`azuredeploy-extid-logicapps.json`](azuredeploy-extid-logicapps.json) (SAS disabled, Function-only authorization policy, Key Vault access).
4. Writes the Function App settings (`LA_BULK_URL_<KEY>`) and publishes the code from [`function/`](function).
5. Prints the review links, the redirect URI, the managed identity principal IDs and the next steps.

### Step 5 – One-time grants
1. Add the printed redirect URI to the sign-in app if you didn't in Step 2.
2. Grant `Mail.Send` to the Logic App identities (Global or Privileged Role Administrator) with [`grant-mail-send.sh`](grant-mail-send.sh):
   ```bash
   bash grant-mail-send.sh deploy.config
   ```
   Without a shell, use Graph Explorer: for each Logic App identity **POST** `https://graph.microsoft.com/v1.0/servicePrincipals/<principalId>/appRoleAssignments` with
   `{"principalId":"<principalId>","resourceId":"<Microsoft Graph service principal id>","appRoleId":"b633e1c5-b582-4048-a93e-9f11b44c7e96"}`. More commands in [`docs/commands.md`](docs/commands.md).
3. Recommended: restrict Mail.Send to the sending mailbox (Exchange `New-ApplicationAccessPolicy` or RBAC for Applications).
4. **Key Vault → Secrets →** add each Graph client secret from Step 1 under the name in `deploy.config`.

---

## 5. Validation & testing
| # | Test | Expected |
|---|---|---|
| 1 | Run one tenant's report Logic App (portal → Run) | Email arrives with **Review / disable** links |
| 2 | Open a link in a private window | Microsoft sign-in → review page lists the inactive accounts |
| 3 | Untick all but one test account → **Disable selected accounts** | Page shows *Approved by: you*; summary email starts the same way; account disabled in External ID. Re-enable it |
| 4 | Sign in as a user not assigned to the app | Blocked at sign-in (AADSTS50105) |
| 5 | `curl https://<FUNC_APP>.azurewebsites.net/api/review` | 401 |
| 6 | Call the disable Logic App trigger URL without a Function token, or with an old SAS signature | 401 |

Validated on a fresh deployment with new names in a test tenant: all steps succeeded, a second run changed nothing (idempotent), 25 test accounts listed, the direct disable link was blocked (403), the Function identity was limited to its 3 containers, and the Logic App identities were limited to *Key Vault Secrets User*.

## 6. Changing things later
| Change | How |
|---|---|
| Add / remove approvers | Enterprise app → Users and groups (or the group) |
| Threshold, recipients, exclusions, names | Edit `deploy.config`, re-run `deploy-all.sh` |
| Rotate a Graph secret | New value in Key Vault under the same name |
| Add a tenant | Add a `TENANTS` line, re-run `deploy-all.sh`, run `grant-mail-send.sh` |
| Re-enable an account | External ID → Users → user → Account enabled = Yes |

## 7. Troubleshooting
| Symptom | Cause / fix |
|---|---|
| Review link returns 404 | Function code missing: Defender exclusions not set (the scanner deleted the package) → set exclusions, re-run the script |
| "Access denied" for an admin | `ExtID.Approver` not assigned, or signed in before the assignment → sign out and in |
| AADSTS50011 at sign-in | Redirect URI missing on the sign-in app |
| AADSTS50105 at sign-in | User not assigned to the enterprise app (expected for non-approvers) |
| Review page 502 / Logic App run 401 | Bulk-disable Logic App → Authorization: `appid` must equal the Function identity's app ID (re-run the script) |
| No emails | Mail.Send not granted, or `MAIL_FROM` isn't a valid mailbox |
| Logic App fails at `Get_Secret` with 403 *Client address is not authorized* | Key Vault firewall: add the Logic Apps' regional outbound IPs (Logic App → Properties), or keep these secrets in a separate vault |
| Logic App fails at `Get_Secret` (other) | Secret missing in Key Vault, or wrong secret name |

## 8. Rollback
1. Re-enable any accounts disabled by mistake (External ID → Users → Account enabled = Yes).
2. Disable the report Logic Apps to stop the weekly process.
3. Delete the resource group(s) and the two app registrations to remove everything.

## 9. Findings & exceptions
| # | Finding | Handling |
|---|---|---|
| F1 | An earlier version used email links that called a disable endpoint directly; anyone holding the email could reach it | v4: approver must sign in with an app role; the disable Logic App is only callable by the Function identity |
| F2 | Key Vault with selected networks → `Get_Secret` 403 | Add the Logic Apps' regional outbound IPs, or use a separate vault with public access + RBAC; don't open the main vault |
| F3 | A file-scanning Logic App on the same storage account deleted the Function package | Defender on-upload scan exclusions for `azure-webjobs-`, `app-package-` (the script checks) |
| F4 | Read-only Graph permissions can't disable accounts | `User.ReadWrite.All` (or `User.EnableDisableAccount.All`) application permission |

## 10. Lessons learned
1. Never make "disable" a GET link in an email. Put a signed-in, role-checked page in front of it.
2. Lock the action endpoint to **one caller identity** (Logic Apps authorization policy) and turn SAS off.
3. Re-check state at action time; reports go stale.
4. Make deployment idempotent so changes are "edit config, re-run".

---

## Symptoms and error messages this guide helps with

If you searched for one of these, you're in the right place:

- **Find inactive users in Microsoft Entra External ID**: Using `signInActivity` with Microsoft Graph.
- **`lastSignInDateTime` is empty or null for some users**: Users who never signed in, or missing AuditLog.Read.All permission.
- **Graph `Authorization_RequestDenied` reading sign-in activity**: App permissions and admin consent.
- **Automate approval before disabling customer accounts**: Logic Apps and Azure Function design.

## References
**Entra External ID and Graph**
- [Microsoft Entra External ID overview](https://learn.microsoft.com/entra/external-id/external-identities-overview)
- [signInActivity resource type (Microsoft Graph)](https://learn.microsoft.com/graph/api/resources/signinactivity)
- [How to manage inactive user accounts](https://learn.microsoft.com/entra/identity/monitoring-health/howto-manage-inactive-user-accounts)
- [Add app roles and receive them in the token](https://learn.microsoft.com/entra/identity-platform/howto-add-app-roles-in-apps)
- [Require user assignment for an application](https://learn.microsoft.com/entra/identity/enterprise-apps/assign-user-or-group-access-portal)
- [Grant an app role to a managed identity / service principal](https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignments)

**Azure Functions and Logic Apps**
- [App Service / Functions authentication with Microsoft Entra (Easy Auth)](https://learn.microsoft.com/azure/app-service/configure-authentication-provider-aad)
- [Azure Functions Flex Consumption plan](https://learn.microsoft.com/azure/azure-functions/flex-consumption-plan)
- [Secure access to Logic Apps (OAuth authorization policies, disable SAS)](https://learn.microsoft.com/azure/logic-apps/set-up-security-permissions)
- [Authenticate with managed identities in Logic Apps](https://learn.microsoft.com/azure/logic-apps/authenticate-with-managed-identity)
- [Logic Apps outbound IP addresses](https://learn.microsoft.com/azure/logic-apps/logic-apps-limits-and-config#firewall-configuration-ip-addresses-and-service-tags)

**Key Vault, storage and mail**
- [Azure Key Vault network security](https://learn.microsoft.com/azure/key-vault/general/network-security)
- [Defender for Storage: filter on-upload scans](https://learn.microsoft.com/azure/defender-for-cloud/advanced-configurations-for-malware-scanning)
- [Role Based Access Control for Applications in Exchange Online](https://learn.microsoft.com/exchange/permissions-exo/application-rbac)
