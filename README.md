# Entra External ID: weekly inactive-account review with approver sign-in

> **Use this when:** a Power Pages portal (or any app) signs customers in with **Microsoft Entra External ID**, and accounts with no sign-in for N days must be **reviewed weekly** and **disabled by an approved admin**, with an audit trail, without runbooks, VMs, storage keys or new secrets.
> **Platforms:** Entra External ID, Microsoft Graph, Azure Logic Apps (Consumption), Azure Functions (Flex Consumption, Python) with Easy Auth, Azure Key Vault, Exchange Online (Mail.Send) · **Effort:** ~1 h incl. app registrations · **Risk:** Medium (disables accounts; every disable needs an approver)

## Repository contents
| Path | What it is |
|---|---|
| [`deploy.config`](deploy.config) | All names and settings. The only file you edit |
| [`deploy-all.sh`](deploy-all.sh) | Deploys everything in order (Cloud Shell, idempotent, safe to re-run) |
| [`grant-mail-send.sh`](grant-mail-send.sh) | Grants Graph `Mail.Send` to the Logic App identities |
| [`azuredeploy-review-function.json`](azuredeploy-review-function.json) | ARM: Function App, plan, 3 private containers in an existing storage account, Microsoft sign-in (Easy Auth), storage roles |
| [`azuredeploy-extid-logicapps.json`](azuredeploy-extid-logicapps.json) | ARM: report + bulk-disable Logic Apps for one External ID tenant, Key Vault access, lock-down (SAS off, Function-only policy) |
| [`function/`](function) | Function code: `/api/review` (review page), `/api/whoami` |
| [`docs/deployment.md`](docs/deployment.md) | Full deployment guide: prerequisites, app registrations, config format, grants, tests, changes, troubleshooting |
| [`docs/commands.md`](docs/commands.md) | Useful CLI/PowerShell commands (Mail.Send grant, checks) |

---

## 1. Overview & scope
~~~text
Weekly (per External ID tenant)
  Report Logic App ── Graph (signInActivity) ──► accounts with no sign-in ≥ N days ──► email with "Review / disable" link
Admin opens link ──► Function App (Easy Auth, app role ExtID.Approver required, MFA via CA)
  review page lists accounts ──► admin unticks exceptions ──► "Disable selected"
  Function (managed identity) ──► bulk-disable Logic App (only callable by the Function) ──► re-checks each account, disables,
                                   sends summary "Approved by: <admin>"
~~~
- One Function App serves **every External ID tenant** (e.g. `external`, `hipaa`); each tenant has its own pair of Logic Apps and its own Graph app secret in Key Vault.
- Accounts without an email identity (admins/members) are never listed; extra object IDs can be excluded per tenant.

## 2. Review / discovery
| Question | Why |
|---|---|
| How many External ID tenants, and their tenant IDs? | One `TENANTS` line each |
| Inactivity threshold (e.g. 180 days) and report recipients | `INACTIVE_DAYS`, `MAIL_TO` |
| Who may approve disables? | Group assigned to the `ExtID.Approver` app role |
| Existing Key Vault (network rules!) and storage account to reuse | Consumption Logic Apps are not a trusted service for the Key Vault firewall |
| Is Defender malware scanning on the storage account? | Must exclude `azure-webjobs-` and `app-package-` prefixes or the scanner deletes the Function's files |

## 3. Planning
| Decision | Choice |
|---|---|
| Approval | Signed-in admin with app role, MFA by Conditional Access; no "click a link to disable" |
| Disable path | Logic App with SAS disabled and an Entra authorization policy that accepts only the Function's identity |
| Secrets | Graph client secret per External ID tenant in the existing Key Vault; nothing else |
| Re-check | The disable Logic App re-reads each account before disabling (it may have signed in since the report) |

## 4. Deployment / configuration
Full detail in [docs/deployment.md](docs/deployment.md):
0. **Graph app in each External ID tenant**: `User.ReadWrite.All` + `AuditLog.Read.All` (application), admin consent, client secret → Key Vault.
1. **Sign-in app** (workforce tenant): single tenant, redirect `https://<FUNC_APP>.azurewebsites.net/.auth/login/aad/callback`, ID tokens, app role `ExtID.Approver`; enterprise app *Assignment required = Yes*, assign the admin group; include in the MFA CA policy.
2. Fill [`deploy.config`](deploy.config).
3. Cloud Shell: `bash deploy-all.sh deploy.config` (5–8 min).
4. `bash grant-mail-send.sh deploy.config` (Global / Privileged Role Administrator); add the Graph secrets to Key Vault.

## 5. Validation & testing
1. Run one report Logic App → email arrives with Review links.
2. Open a link in a private window → Microsoft sign-in → review page lists inactive accounts.
3. Disable one test account → page and summary email show *Approved by: you*; account disabled in External ID. Re-enable it.
4. Negative: unassigned user blocked at sign-in; `/api/review` without sign-in → 401; Logic App trigger without the Function token → 401; old SAS signature → 401.

Validated on a fresh deployment with new names in a test tenant: all steps succeeded, a second run changed nothing (idempotent), 25 test accounts listed, direct disable link blocked (403), Function identity limited to its 3 containers, Logic App identities limited to Key Vault Secrets User.

## 6. Rollback
Re-enable accounts (External ID → Users → Account enabled = Yes). Disable the report Logic Apps to stop the process; delete the resource group(s) to remove it.

## 7. Findings & exceptions
| # | Finding | Handling |
|---|---|---|
| F1 | Earlier version used email links that called a disable endpoint directly; anyone holding the email could reach it | v4: approver must sign in with an app role; disable Logic App only callable by the Function identity |
| F2 | Key Vault with selected networks → `Get_Secret` 403 "Client address is not authorized" | Add the Logic Apps' regional outbound IPs, or use a vault for these secrets with public access + RBAC; don't open the main vault |
| F3 | File-scanning Logic App on the same storage account deleted the Function package | Defender on-upload scan exclusions for `azure-webjobs-`, `app-package-` (script checks) |
| F4 | Read-only Graph permissions can't disable | `User.ReadWrite.All` (or `User.EnableDisableAccount.All`) application permission |

## 8. Lessons learned
1. Never make "disable" a GET link in an email. Put a signed-in, role-checked page in front of it.
2. Lock the action endpoint to **one caller identity** (Logic Apps authorization policy) and turn SAS off.
3. Re-check state at action time; reports go stale.
4. Make deployment idempotent so changes are "edit config, re-run".

## 9. Handover
`deploy.config`, app registrations (IDs, secret expiry dates), approver group, Key Vault secret names, schedule, test evidence.
