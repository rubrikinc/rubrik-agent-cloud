# Rubrik Agent Cloud: Copilot Studio onboarding

`Initialize-RubrikAgentCloud.ps1` prepares your Microsoft tenant for the Rubrik Agent Cloud Copilot Studio
connection. In every Power Platform environment you select, it installs the **Rubrik Agent Cloud Reader (Managed)**
security role, adds an app as an application user with that role, and checks the app can read what Rubrik Agent
Cloud needs. It replaces doing those steps by hand in each environment.

If you set up environments by hand before, they have a role named **Rubrik Agent Cloud Reader** (without
"(Managed)"). The script leaves it alone and reports it as `duplicate_role_name`; you can delete it afterwards.

## Get the bundle

Download `RubrikAgentCloud-CopilotStudio-<version>.zip` from this repository's
[Releases page](https://github.com/rubrikinc/rubrik-agent-cloud/releases) and unzip it. Check the download against
the SHA-256 in the release notes:

```powershell
Get-FileHash ./RubrikAgentCloud-CopilotStudio-<version>.zip -Algorithm SHA256
```

Don't run the script from a clone of this repository: that copy is the source and doesn't verify the role package.
To build the bundle yourself, run `bash build_bundle.sh` and use the output in `dist/`.

## What you need

- **PowerShell 7.2 or later** on Windows, macOS or Linux. Windows PowerShell 5.1, the version built into Windows,
  won't run the script. Install PowerShell 7:
  <https://learn.microsoft.com/powershell/scripting/install/installing-powershell>
- The Az.Accounts module:

  ```powershell
  Install-Module Az.Accounts -Scope CurrentUser
  ```

- A user who is both **Global Administrator** and **Power Platform Administrator**, and who has the
  **System Administrator** security role in every environment you set up. Tenant admin roles don't give you that
  role inside an environment; environments where you don't have it are reported as `admin_role_missing`.
- The three files from the bundle (`RubrikAgentCloud-CopilotStudio-<version>.zip`) in one folder:
  `Initialize-RubrikAgentCloud.ps1`, `RubrikAgentCloudReader_managed.zip` and this README.

On Windows, unblock the script once after copying it from email, a share or a download:

```powershell
Unblock-File ./Initialize-RubrikAgentCloud.ps1
```

## Step 1: Setup (before creating the connection)

Rubrik Agent Cloud can only see the environments this script sets up. If you create the connection in **All** mode,
every environment set up with this app is monitored, so choose the environments deliberately (see `-Environments` and
`-ExcludeEnvironments` in Options).

Preview what would change. Nothing is written:

```powershell
./Initialize-RubrikAgentCloud.ps1 -Phase Setup -WhatIf
```

Run it:

```powershell
./Initialize-RubrikAgentCloud.ps1 -Phase Setup
```

You sign in once and confirm once. The script then:

1. Lists every environment in the tenant and selects those with a Dataverse database. It stops before changing
   anything if more than 500 are selected, the most one connection holds; narrow the selection (see Options) and
   run once per connection.
2. Creates a new app registration named **Rubrik Agent Cloud** with a client secret (12 months by default). If an
   app with that name exists it stops; to use an existing app, pass `-AppId` (see below).
3. In each environment, 50 at a time: installs or upgrades the Rubrik Agent Cloud Reader managed solution, adds the
   app as an application user, assigns the role, and reads each table as the app to confirm access.
4. Writes `rac-onboarding-<time>.csv` and a summary to the current folder.
5. Shows the tenant ID / directory ID, client ID / application ID and client secret to enter in Rubrik Agent Cloud. **The secret is shown once and
   not saved anywhere.** Copy it straight into the connection wizard.

About 300 environments take roughly 10 minutes.

Then create the Copilot Studio connection in Rubrik Agent Cloud with those three values.

### Statuses in the report

Statuses starting `admin_` are about your signed-in account, `app_` about the app, and `environment_` about the
environment itself. For every environment that needs action, the report's Detail column says what went wrong and
ends with **To fix:** and the steps. Every rerun uses `-AppId` with the app's client ID (see below), so it
changes only what is missing. A `-WhatIf` run creates no app, so its fixes say to run Setup without `-WhatIf`
instead.

| Status | Meaning | What to do |
|---|---|---|
| `ok` | The app can read everything Rubrik Agent Cloud needs | Nothing |
| `duplicate_role_name` | Ready, but a hand-made **Rubrik Agent Cloud Reader** role from a manual setup also exists | Optional: delete the hand-made role, but only once no other application user holds it (for example an app from an earlier connection) |
| `no_dataverse` | The environment has no Dataverse database | Nothing; Rubrik Agent Cloud can't connect to it |
| `not_ready` | The environment is still being provisioned | Wait until it finishes provisioning, then rerun |
| `dry_run` | `-WhatIf`: Detail says what a real run would change | Run without `-WhatIf` |
| `import_failed` | The role solution didn't install, or an unmanaged solution with the same name exists | If an unmanaged solution named RubrikAgentCloudReader exists, delete it. If the import was still running, wait a few minutes. Otherwise fix what Detail describes. Then rerun |
| `role_not_installed` | The role solution is installed, but the **Rubrik Agent Cloud Reader (Managed)** role isn't in the environment. A rerun alone won't fix it | In Power Apps (make.powerapps.com), open the environment's **Solutions** and compare the **Version** of Rubrik Agent Cloud Reader with the Solution version in the run's summary. If they differ, uninstall it and rerun. If they match, contact Rubrik Support |
| `environment_admin_mode` | The environment is in administration mode, which blocks the app | Check with the environment's owner that it's safe, turn **Administration mode** off in the Power Platform admin center (Environments > the environment > Edit), then rerun |
| `admin_role_missing` | Your signed-in account has no System Administrator role in the environment, so the script can't set it up | Give your account the System Administrator role in that environment in the Power Platform admin center, then rerun |
| `admin_user_disabled` | Your signed-in account is disabled in the environment, often because it isn't in the environment's security group | Add your account to the security group, or enable it in the Power Platform admin center, then rerun |
| `app_role_missing` | The app's application user doesn't have the role, or the role lacks a privilege | Rerun and enter the client secret; a new role can take a few minutes to apply. If it still fails, check the app's application user has the **Rubrik Agent Cloud Reader (Managed)** role |
| `app_user_disabled` | The app's application user exists but is disabled | In the Power Platform admin center, open **Environments** > the environment > **Settings** > **Users + permissions** > **Application users**, select the app and choose **Activate**, then rerun |
| `token_expired` | Your sign-in expired during a long run | Rerun; environments already set up are not changed again |
| `error` | Anything else | Fix what Detail describes, then rerun. If you can't, contact Rubrik Support with the report |

### Using an existing app, or retrying failed environments

Pass the app's client ID / application ID to use it instead of creating a new one. This works for an app this
script created (to retry failed environments) and for an app you already use for a Rubrik Agent Cloud connection,
for example from a manual setup. The script doesn't change the app, creates its service principal if this tenant
has none, and in each environment changes only what is missing:

```powershell
./Initialize-RubrikAgentCloud.ps1 -Phase Setup -AppId <client ID / application ID>
```

It asks for the client secret so it can check access; press Enter to skip the check.

## Step 2: Tool blocking (optional, after creating the connection)

If you turned on tool blocking in the connection, Rubrik Agent Cloud shows an App ID and a webhook URL. Tool
blocking uses this Rubrik-provided app, not the app Setup created; your app is used only to read Copilot Studio
activity. Run:

```powershell
./Initialize-RubrikAgentCloud.ps1 -Phase ToolBlocking -TenantId <tenant ID> -ConnectionAppId <App ID> `
    -WebhookUrl <webhook URL> -ReportPath ./rac-onboarding-<time>.csv
```

By itself this changes nothing; it prints the steps and a checklist of the environments that finished Setup. There
are two parts:

**A. Once per tenant: create the service principal of the Rubrik app.** Run the printed
`az ad sp create --id <App ID>` as an Application Administrator or Cloud Application Administrator. The app requests
no permissions or roles; the service principal only lets Copilot Studio get a token for Rubrik Agent Cloud's webhook.

**B. In every environment: turn on threat detection.** Either let the script do it (below), or in the Power Platform
admin center, for **each** environment:

1. **Security** > **Threat detection** > **Additional threat detection**.
2. Select the environment, then **Set up**.
3. Select **Allow Copilot Studio to share data with a threat detection provider**.
4. **Azure Entra App ID**: the App ID Rubrik Agent Cloud shows.
5. **Endpoint link**: the webhook URL.
6. **Set error behavior**: **Allow the agent to respond**. If Rubrik Agent Cloud doesn't answer within one second,
   the tool call goes ahead, so an outage on the Rubrik side doesn't stop your agents.
7. **Save**.

### Let the script turn on threat detection (optional)

Do part A first, then add `-ConfigureThreatDetection`:

```powershell
./Initialize-RubrikAgentCloud.ps1 -Phase ToolBlocking -TenantId <tenant ID> -ConnectionAppId <App ID> `
    -WebhookUrl <webhook URL> -ReportPath ./rac-onboarding-<time>.csv -ConfigureThreatDetection
```

You sign in and confirm once. The script first checks that the Rubrik app's service principal exists (part A) and
that the webhook URL answers; if not, it stops without changing anything. Then, for every environment in the report
that finished Setup, 10 at a time, it saves the setting the way the admin center does when you select **Save**, with
**Allow the agent to respond**, and reads it back. It writes
`rac-toolblocking-<time>.csv` and lists any environment it couldn't confirm, with the manual steps above.

| Status | Meaning |
|---|---|
| `configured` | Turned on and confirmed |
| `already` | Already set this way; nothing changed |
| `would_configure` | `-WhatIf`: would be turned on; nothing changed |
| `saved` | Saved; Microsoft doesn't return the setting, so the script can't read it back. Check one environment in the admin center, or trigger a tool call |
| `timed_out` | The save was still running after 3 minutes; check the environment in the admin center |
| `token_expired` | Your sign-in expired during a long run; rerun ToolBlocking |
| `failed` | Anything else; see Detail |

**This uses calls Microsoft doesn't document or support for this purpose.** They are the calls the admin center makes,
and Microsoft can change them without notice. Unlike the admin center, the script can't have Copilot Studio test the
App ID and webhook URL together before saving, so after the run, trigger a tool call in one environment to confirm
tool blocking works. If the run reports failures you can't explain, use the manual steps.

Tool blocking only applies to agents that use generative orchestration.

## Options

| Option | Use |
|---|---|
| `-Environments a,b` | Set up only these environments (ID or display name) |
| `-EnvironmentsCsv envs.csv` | Set up the environments in a CSV with an `EnvironmentId` column |
| `-ExcludeEnvironments a,b` | Leave these out (ID or display name) |
| `-AppId <client ID>` | Setup: use an existing app instead of creating one |
| `-AppName <name>` | Name of the app to create (default `Rubrik Agent Cloud`) |
| `-SecretLifetimeMonths <n>` | Secret lifetime, 1 to 24 (default 12) |
| `-ThrottleLimit <n>` | Environments set up at the same time (default 50; at most 10 for `-ConfigureThreatDetection`) |
| `-ConfigureThreatDetection` | ToolBlocking: turn on threat detection in each environment that finished Setup |
| `-UseDeviceCode` | Sign in with a device code instead of a browser |
| `-Force` | Don't ask for confirmation |
| `-WhatIf` | Show what would change without changing anything |

Display names don't have to be unique. If a name you pass matches more than one environment, the script stops
before changing anything and lists them with their IDs; pass the ID instead.

Full help: `Get-Help ./Initialize-RubrikAgentCloud.ps1 -Full`

## New environments

Rubrik Agent Cloud finds new environments on its own once they are set up for the connection's app. Run Setup again
for them with the app's client ID:

```powershell
./Initialize-RubrikAgentCloud.ps1 -Phase Setup -AppId <client ID> -Environments <new environments>
```

Within an hour, a connection in **All** mode connects them, and a connection in **Specific** mode shows them as new so
you can select them. To add them right away, open the connection in Rubrik Agent Cloud and choose **Edit**; it lists
environments live. If tool blocking is on, run ToolBlocking again with the new Setup report (with
`-ConfigureThreatDetection`, or repeat the manual steps for each new environment).

## Removing Rubrik Agent Cloud

There is no removal script. To undo the setup:

1. In each environment's threat detection settings, clear **Allow Copilot Studio to share data**.
2. Delete the connection in Rubrik Agent Cloud.
3. In each environment, uninstall the **Rubrik Agent Cloud Reader** solution. This removes the
   **Rubrik Agent Cloud Reader (Managed)** role and its assignments.
4. In each environment, delete the app's application user.
5. In Entra ID, delete the **Rubrik Agent Cloud** app registration. This removes its secret.
6. If you set up tool blocking, delete the service principal of the Rubrik connection app:
   `az ad sp delete --id <App ID>`.

## Support

Contact Rubrik Support with the report CSV and summary. They contain no secrets.
