<#
.SYNOPSIS
    Prepares a Microsoft tenant for the Rubrik Agent Cloud Copilot Studio connection.

.DESCRIPTION
    Phase Setup (run before creating the connection in Rubrik Agent Cloud):
      1. Lists the tenant's Power Platform environments and selects those with a Dataverse database.
         Stops before changing anything if more than 500 are selected (the most one connection holds).
      2. Creates a new Entra app registration, its service principal and a client secret.
      3. In every selected environment, in parallel: imports or upgrades the managed solution that carries the
         "Rubrik Agent Cloud Reader" security role, adds the app as an application user, assigns the role, and
         checks the app can read the tables Rubrik Agent Cloud reads.
      4. Writes a CSV report and prints the tenant ID / directory ID, client ID / application ID and client secret to enter in Rubrik Agent Cloud.

    Phase ToolBlocking (run after creating the connection with tool blocking enabled):
      Prints the tool blocking steps and, with -ReportPath, a checklist of the environments that finished Setup.
      Tool blocking uses the Rubrik connection app, not the app Setup created: an admin creates its service
      principal once with the Azure CLI command printed here. Without -ConfigureThreatDetection it changes nothing
      and needs no sign-in, and the per-environment threat detection setting is left to the admin center.
      With -ConfigureThreatDetection it signs in and turns threat detection on in every environment in the
      -ReportPath report that finished Setup, the way the admin center's Save does, then writes a report. Those
      calls are not a documented or supported Microsoft API; they can change without notice.

    Setup with -AppId uses an existing app instead of creating one: an app this script created earlier, to retry
    environments that failed, or an app that already backs a Rubrik Agent Cloud connection. Every step checks
    before it writes, so a rerun changes only what is missing. The app itself is never changed; Setup only creates
    its service principal when this tenant has none.

.PARAMETER Phase
    Setup or ToolBlocking.

.PARAMETER TenantId
    Entra tenant ID. Defaults to the tenant of the signed-in account.

.PARAMETER AppName
    Display name of the app registration to create. Setup stops if an app with this name already exists.

.PARAMETER AppId
    Setup: application (client) ID of an existing app to use instead of creating one, such as an app this script
    created earlier or one that already backs a Rubrik Agent Cloud connection. Setup creates the app's service
    principal when this tenant has none.

.PARAMETER ConnectionAppId
    ToolBlocking: the App ID Rubrik Agent Cloud shows for the connection (connection > Enable tool blocking).

.PARAMETER Environments
    Environment IDs or display names to set up, or All (default).

.PARAMETER EnvironmentsCsv
    CSV file with an EnvironmentId column listing the environments to set up. Overrides -Environments.

.PARAMETER ExcludeEnvironments
    Environment IDs or display names to leave out.

.PARAMETER ThrottleLimit
    Number of environments set up at the same time. Default 50.

.PARAMETER SecretLifetimeMonths
    Lifetime of the client secret, 1 to 24 months. Default 12.

.PARAMETER SolutionPath
    Path to RubrikAgentCloudReader_managed.zip. Defaults to the file next to this script.

.PARAMETER ReportDirectory
    Directory for the CSV report. Defaults to the current directory.

.PARAMETER WebhookUrl
    ToolBlocking: the webhook URL Rubrik Agent Cloud shows for the connection.

.PARAMETER ReportPath
    ToolBlocking: a Setup report; environments that finished Setup are listed in the checklist, or configured with
    -ConfigureThreatDetection.

.PARAMETER ConfigureThreatDetection
    ToolBlocking: turn on threat detection (Allow the agent to respond) in each environment that finished Setup instead of
    listing them for the admin center. Needs -ReportPath. Uses undocumented Microsoft calls; see the description.

.PARAMETER UseDeviceCode
    Sign in with a device code instead of a browser window.

.PARAMETER Force
    Do not ask for confirmation before making changes.

.EXAMPLE
    ./Initialize-RubrikAgentCloud.ps1 -Phase Setup -WhatIf

.EXAMPLE
    ./Initialize-RubrikAgentCloud.ps1 -Phase Setup -ExcludeEnvironments 'Default-contoso'

.EXAMPLE
    ./Initialize-RubrikAgentCloud.ps1 -Phase Setup -AppId 00000000-0000-0000-0000-000000000000

.EXAMPLE
    ./Initialize-RubrikAgentCloud.ps1 -Phase ToolBlocking -TenantId <tenant ID> -ConnectionAppId <App ID> -WebhookUrl <URL> -ReportPath ./rac-onboarding-20261111-120000.csv

.EXAMPLE
    ./Initialize-RubrikAgentCloud.ps1 -Phase ToolBlocking -TenantId <tenant ID> -ConnectionAppId <App ID> -WebhookUrl <URL> -ReportPath ./rac-onboarding-20261111-120000.csv -ConfigureThreatDetection
#>
#Requires -Version 7.2
#Requires -Modules Az.Accounts
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('Setup', 'ToolBlocking')]
    [string] $Phase,

    [string] $TenantId,

    [ValidateLength(1, 120)]
    [string] $AppName = 'Rubrik Agent Cloud',

    [string] $AppId,

    [string] $ConnectionAppId,

    [string[]] $Environments = @('All'),

    [string] $EnvironmentsCsv,

    [string[]] $ExcludeEnvironments = @(),

    [ValidateRange(1, 100)]
    [int] $ThrottleLimit = 50,

    [ValidateRange(1, 24)]
    [int] $SecretLifetimeMonths = 12,

    [string] $SolutionPath,

    [string] $ReportDirectory,

    [string] $WebhookUrl,

    [string] $ReportPath,

    [switch] $ConfigureThreatDetection,

    [switch] $UseDeviceCode,

    [switch] $Force
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------------------------------
# Constants. The build replaces the two placeholders with the bundled solution's version and SHA-256.
# ---------------------------------------------------------------------------------------------------------------

# The script's own version. It names the bundle zip and the release tag (copilot-studio-onboarding/v<version>) and
# changes independently of the solution's version: bump it for any script or README change, and the solution's
# version only when the role changes. build_bundle.sh reads it from this line.
$script:ScriptVersion = '1.1.0'
$script:SolutionUniqueName = 'RubrikAgentCloudReader'
$script:SolutionFileName = 'RubrikAgentCloudReader_managed.zip'
$script:SolutionVersion = '__SOLUTION_VERSION__'
$script:SolutionSha256 = '__SOLUTION_SHA256__'

# The role's ID is fixed in the solution, so every environment's root business unit role has this ID and an
# upgrade changes the privileges of the same role record.
$script:RoleId = 'd33916b0-e1ba-455c-a7ca-0d7c5f7d98f7'
# Dataverse refuses to import a role whose name is taken by a role with another ID, so the managed role has its own
# name. ManualRoleName is the role the manual setup guide has customers create by hand; the script reports it.
$script:RoleName = 'Rubrik Agent Cloud Reader (Managed)'
$script:ManualRoleName = 'Rubrik Agent Cloud Reader'

$script:MaxEnvironmentsPerConnection = 500

# Tables Rubrik Agent Cloud reads, as Dataverse Web API entity sets with their primary key column.
$script:VerifyTables = [ordered]@{
    bots                    = 'botid'
    botcomponents           = 'botcomponentid'
    botcomponentcollections = 'botcomponentcollectionid'
    conversationtranscripts = 'conversationtranscriptid'
    systemusers             = 'systemuserid'
}

# Statuses that mean the environment is ready for the connection.
$script:ReadyStatuses = @('ok', 'duplicate_role_name')

# What the admin does for each status that needs action. Add-RacFixToDetail appends it to the report's Detail, after
# the cause; {0} is the app's client ID. Keep in step with the status table in README.md.
$script:StatusFixes = [ordered]@{
    not_ready              = 'Wait until the environment finishes provisioning, then rerun Setup with -AppId {0}.'
    import_failed          = ('If an unmanaged solution named RubrikAgentCloudReader exists, delete it. If the import was ' +
        'still running, wait a few minutes. Otherwise fix what the message describes. Then rerun Setup with -AppId {0}.')
    role_not_installed     = ('In Power Apps (make.powerapps.com), open this environment''s Solutions and compare the ' +
        'Version of Rubrik Agent Cloud Reader with the Solution version in the run''s summary. If they differ, ' +
        'uninstall it and rerun Setup with -AppId {0}. If they match, contact Rubrik Support with this report.')
    environment_admin_mode = ('Check with the environment''s owner that it is safe, turn Administration mode off in the ' +
        'Power Platform admin center (Environments > this environment > Edit), then rerun Setup with -AppId {0}.')
    admin_role_missing     = ('Give your account the System Administrator role in this environment in the Power ' +
        'Platform admin center, then rerun Setup with -AppId {0}.')
    admin_user_disabled    = ('Add your account to the environment''s security group, or enable it in the Power ' +
        'Platform admin center, then rerun Setup with -AppId {0}.')
    app_role_missing       = ('Rerun Setup with -AppId {0} and enter the client secret; a new role can take a few ' +
        'minutes to apply. If it still fails, check that the app''s application user in this environment has the ' +
        'Rubrik Agent Cloud Reader (Managed) role.')
    app_user_disabled      = ('In the Power Platform admin center, open Environments > this environment > Settings > ' +
        'Users + permissions > Application users, select the app and choose Activate, then rerun Setup with -AppId {0}.')
    token_expired          = 'Rerun Setup with -AppId {0}; environments already set up are not changed again.'
    error                  = 'Fix what the message describes, then rerun Setup with -AppId {0}. If you can''t, contact Rubrik Support with this report.'
}

# -ConfigureThreatDetection replays what the Power Platform admin center does on Save in Security > Threat detection >
# Additional threat detection: it validates the app and endpoint through Copilot Studio, then sets
# copilotSecurityWebhookSettings on the environment. Microsoft doesn't document or support these calls for external
# use, which is why the switch is opt-in. At most this many environments run at once; the admin API is shared.
$script:ThreatDetectionTestApiVersion = '2022-03-01-preview'
$script:MaxThreatDetectionParallel = 10

# Microsoft endpoints per cloud. Only the commercial cloud is supported.
$script:Clouds = @{
    Commercial = @{
        Authority      = 'https://login.microsoftonline.com'
        Graph          = 'https://graph.microsoft.com'
        BapResource    = 'https://service.powerapps.com/'
        BapEnvironments = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments?api-version=2023-06-01'
        PowerPlatform  = 'https://api.powerplatform.com'
        # One environment in the admin API, and the suffix of the environment-scoped Power Platform API host.
        BapEnvironment = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/{0}?api-version=2020-06-01'
        EnvironmentApiSuffix = 'environment.api.powerplatform.com'
    }
}
$script:Cloud = $script:Clouds.Commercial

# ---------------------------------------------------------------------------------------------------------------
# Pure helpers (unit tested in tests/Initialize-RubrikAgentCloud.Tests.ps1)
# ---------------------------------------------------------------------------------------------------------------

function Get-RacSolutionAction {
    <# What to do with the role solution given what the environment has: import, upgrade, present or conflict. #>
    param(
        [AllowNull()] $Installed,
        [Parameter(Mandatory)] [string] $BundledVersion
    )
    if ($null -eq $Installed) { return 'import' }
    if (-not $Installed.ismanaged) { return 'conflict' }
    if ([version] $Installed.version -lt [version] $BundledVersion) { return 'upgrade' }
    'present'
}

function Get-RacFailureStatus {
    <#
    Maps a failed Dataverse read to a report status. Dataverse returns a distinct code per cause:
    0x80040225 user disabled, 0x80042f09 user has no roles, 0x80040220 role lacks the privilege.
    Caller says whose call failed, and the status prefix says whose account to fix: App (app_*) for the access
    check made as the app, Admin (admin_*) for the signed-in admin's own calls (solution import, app user, role
    assignment). A role code on an Admin call means the admin has no System Administrator role in the
    environment, which a rerun alone won't fix.
    An environment in administration mode blocks the app user; the admin API reports that state. HTTP 401 on the
    admin's own calls means the sign-in token expired during a long run; a rerun gets a new one.
    #>
    param(
        [AllowEmptyString()] [string] $DataverseCode,
        [AllowEmptyString()] [string] $RuntimeState,
        [int] $HttpStatus = 0,
        [ValidateSet('App', 'Admin')] [string] $Caller = 'App'
    )
    if ($HttpStatus -eq 401) { return 'token_expired' }
    $prefix = if ($Caller -eq 'Admin') { 'admin' } else { 'app' }
    switch ($DataverseCode) {
        '0x80040225' { return "${prefix}_user_disabled" }
        '0x80042f09' { return "${prefix}_role_missing" }
        '0x80040220' { return "${prefix}_role_missing" }
    }
    if ($RuntimeState -match 'admin') { return 'environment_admin_mode' }
    'error'
}

function Add-RacFixToDetail {
    <#
    Appends 'To fix: ...' for the row's status to its Detail, after the cause. Rows that need no action are unchanged.
    Without an app ID (a -WhatIf run that created no app) there is no client ID to rerun with, so the fix says to run
    Setup without -WhatIf instead. Every fix therefore says 'Setup with -AppId {0}'.
    #>
    param(
        [Parameter(Mandatory)] $Row,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Fixes,
        [AllowEmptyString()] [string] $AppId
    )
    $fix = $Fixes[[string] $Row.Status]
    if (-not $fix) { return $Row }
    $fixText = if ($AppId) { $fix -f $AppId } else { $fix.Replace('Setup with -AppId {0}', 'Setup without -WhatIf') }
    $cause = ([string] $Row.Detail).Trim()
    if ($cause -and $cause -notmatch '[.!?]$') { $cause += '.' }
    $Row.Detail = (@($cause, "To fix: $fixText") | Where-Object { $_ }) -join ' '
    $Row
}

function Add-RacFixToRows {
    <# Add-RacFixToDetail for every report row; Setup calls this once, just before writing the CSV. #>
    param(
        [AllowEmptyCollection()] [object[]] $Rows = @(),
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Fixes,
        [AllowEmptyString()] [string] $AppId
    )
    @($Rows | Where-Object { $null -ne $_ } | ForEach-Object { Add-RacFixToDetail -Row $_ -Fixes $Fixes -AppId $AppId })
}

function Get-RacExistingAppHandoff {
    <#
    Lines Setup prints at the end of a run with -AppId. The script can't tell whether a Rubrik Agent Cloud connection
    already uses the app, so the text covers both cases. Counts the environments where this run added the app user
    (AppUser 'created') and that are ready; returns nothing when there are none. Rows that aren't ready already show
    their status in the summary.
    #>
    param(
        [AllowEmptyCollection()] [object[]] $Rows = @(),
        [Parameter(Mandatory)] [string] $AppId,
        [AllowEmptyString()] [string] $AppName,
        [Parameter(Mandatory)] [string] $TenantId,
        [Parameter(Mandatory)] [string] $ReportPath,
        [Parameter(Mandatory)] [string[]] $ReadyStatuses
    )
    $newlySetUp = @($Rows | Where-Object { $null -ne $_ -and $_.AppUser -eq 'created' -and $_.Status -in $ReadyStatuses }).Count
    if ($newlySetUp -eq 0) { return }
    $name = if ($AppName) { $AppName } else { $AppId }
    $counted = if ($newlySetUp -eq 1) { '1 environment was' } else { "$newlySetUp environments were" }
    "$counted newly set up for app '$name' ($AppId)."
    ("- No Copilot Studio connection for this app yet? Create it in Rubrik Agent Cloud with tenant ID $TenantId, " +
        "client ID $AppId and the app's client secret.")
    ('- Already have one? Rubrik Agent Cloud picks these environments up within an hour. To add them now, open the ' +
        'connection and choose Edit.')
    "- If tool blocking is on, run the ToolBlocking phase for them with -ReportPath $ReportPath."
}

function ConvertTo-RacGuid {
    <#
    Returns the value as a canonical GUID, or throws naming the parameter. The value is left out of the error: a
    mistyped field can hold a pasted client secret.
    #>
    param(
        [Parameter(Mandatory)] [string] $Name,
        [AllowEmptyString()] [string] $Value
    )
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($Value, [ref] $parsed)) {
        throw "-$Name must be a GUID, such as 00000000-0000-0000-0000-000000000000."
    }
    $parsed.ToString()
}

function Select-RacEnvironment {
    <#
    Applies the -Environments / -EnvironmentsCsv / -ExcludeEnvironments selection to the tenant's environments.
    Returns the selected environments with a Dataverse database (Selected), those without one (NoDataverse) and
    any requested names that matched nothing (Unknown). Throws when a requested display name matches more than one
    environment, listing them so the admin can pass the ID, and when more environments are selected than one
    connection can hold.
    #>
    param(
        [Parameter(Mandatory)] [object[]] $All,
        [string[]] $Include = @('All'),
        [string[]] $Exclude = @(),
        [int] $Max = 500
    )
    # From bash or zsh, `pwsh script.ps1 -Environments a,b` arrives as the single string "a,b", so split here.
    $splitList = { param([string[]] $items) @($items | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    # @() because PowerShell returns an empty array from a scriptblock as $null.
    $Include = @(& $splitList $Include)
    $Exclude = @(& $splitList $Exclude)
    if ($Include.Count -eq 0) { $Include = @('All') }

    # Display names aren't unique. A name shared by several environments is refused rather than taken as all of
    # them: an include would set up environments the admin didn't mean, an exclude would silently skip ones they did.
    $ambiguous = foreach ($k in @(@($Include | Where-Object { $_ -ine 'All' }) + $Exclude)) {
        if ($All | Where-Object { $_.EnvironmentId -ieq $k }) { continue }
        $byName = @($All | Where-Object { $_.DisplayName -ieq $k })
        if ($byName.Count -gt 1) {
            "'$k' matches $($byName.Count) environments; use the ID instead:"
            foreach ($e in $byName) {
                $type = if ($e.PSObject.Properties['Sku']) { $e.Sku } else { '' }
                '  {0,-30} {1}  {2}' -f $e.DisplayName, $e.EnvironmentId, $type
            }
        }
    }
    if ($ambiguous) { throw (@($ambiguous) -join [Environment]::NewLine) }
    $isMatch = {
        param($envItem, [string[]] $keys)
        foreach ($k in $keys) {
            if ($envItem.EnvironmentId -ieq $k -or $envItem.DisplayName -ieq $k) { return $true }
        }
        $false
    }

    $unknown = @()
    $includeAll = ($Include.Count -eq 1 -and $Include[0] -ieq 'All')
    if ($includeAll) {
        $picked = @($All)
    } else {
        $picked = @($All | Where-Object { & $isMatch $_ $Include })
        foreach ($k in $Include) {
            if (-not ($All | Where-Object { $_.EnvironmentId -ieq $k -or $_.DisplayName -ieq $k })) { $unknown += $k }
        }
    }
    foreach ($k in $Exclude) {
        if (-not ($All | Where-Object { $_.EnvironmentId -ieq $k -or $_.DisplayName -ieq $k })) { $unknown += $k }
    }
    if ($Exclude.Count -gt 0) {
        $picked = @($picked | Where-Object { -not (& $isMatch $_ $Exclude) })
    }

    $selected = @($picked | Where-Object { $_.InstanceUrl })
    $noDataverse = @($picked | Where-Object { -not $_.InstanceUrl })
    if ($selected.Count -gt $Max) {
        throw ("{0} environments with Dataverse are selected; one Rubrik Agent Cloud connection holds at most {1}. " +
            "Narrow the selection with -EnvironmentsCsv or -ExcludeEnvironments and run once per connection.") -f
            $selected.Count, $Max
    }
    [pscustomobject]@{
        Selected    = $selected
        NoDataverse = $noDataverse
        Unknown     = @($unknown | Select-Object -Unique)
    }
}

function ConvertTo-RacEnvironment {
    <# Flattens a Power Platform admin API environment into the fields this script uses. #>
    param([Parameter(Mandatory)] $Raw)
    $p = $Raw.properties
    $meta = if ($p.PSObject.Properties['linkedEnvironmentMetadata']) { $p.linkedEnvironmentMetadata } else { $null }
    $url = if ($meta -and $meta.PSObject.Properties['instanceUrl'] -and $meta.instanceUrl) {
        ([string] $meta.instanceUrl).TrimEnd('/')
    } else { '' }
    $runtime = ''
    if ($p.PSObject.Properties['states'] -and $p.states -and $p.states.PSObject.Properties['runtime'] -and
        $p.states.runtime -and $p.states.runtime.PSObject.Properties['id']) {
        $runtime = [string] $p.states.runtime.id
    }
    [pscustomobject]@{
        EnvironmentId     = [string] $Raw.name
        DisplayName       = [string] $p.displayName
        InstanceUrl       = $url
        Sku               = if ($p.PSObject.Properties['environmentSku']) { [string] $p.environmentSku } else { '' }
        ProvisioningState = if ($p.PSObject.Properties['provisioningState']) { [string] $p.provisioningState } else { '' }
        RuntimeState      = $runtime
    }
}

function Get-RacEnvironmentApiHost {
    <#
    Host of an environment's Power Platform API: the environment ID in lowercase without dashes, with a dot before
    its last two characters. 12345678-9abc-def0-1234-56789abcdef0 -> 123456789abcdef0123456789abcde.f0.<suffix>.
    #>
    param(
        [Parameter(Mandatory)] [string] $EnvironmentId,
        [string] $Suffix = 'environment.api.powerplatform.com'
    )
    $id = $EnvironmentId.ToLowerInvariant().Replace('-', '')
    if ($id.Length -lt 3 -or $id -notmatch '^[a-z0-9]+$') { throw "Not an environment ID: $EnvironmentId" }
    '{0}.{1}.{2}' -f $id.Substring(0, $id.Length - 2), $id.Substring($id.Length - 2), $Suffix
}

function Get-RacThreatDetectionSetting {
    <#
    The copilotSecurityWebhookSettings the admin center saves. FailClose is "Set error behavior: Block the query";
    the default is "Allow the agent to respond", so an unreachable Rubrik Agent Cloud doesn't block every tool call.
    #>
    param(
        [Parameter(Mandatory)] [string] $AppId,
        [Parameter(Mandatory)] [string] $Endpoint,
        [bool] $FailClose = $false
    )
    [ordered]@{
        enableSecurityWebhook      = $true
        securityWebhookAppId       = $AppId
        securityWebhookEndpoint    = $Endpoint
        securityWebhookIsFailClose = $FailClose
    }
}

function Test-RacThreatDetectionMatch {
    <# True when an environment's current copilotSecurityWebhookSettings already equal the wanted ones. #>
    param(
        [AllowNull()] $Current,
        [Parameter(Mandatory)] $Wanted
    )
    if ($null -eq $Current) { return $false }
    foreach ($name in 'enableSecurityWebhook', 'securityWebhookAppId', 'securityWebhookEndpoint', 'securityWebhookIsFailClose') {
        if (-not $Current.PSObject.Properties[$name]) { return $false }
    }
    ([bool] $Current.enableSecurityWebhook -eq [bool] $Wanted.enableSecurityWebhook) -and
    ([string] $Current.securityWebhookAppId -ieq [string] $Wanted.securityWebhookAppId) -and
    ([string] $Current.securityWebhookEndpoint -ceq [string] $Wanted.securityWebhookEndpoint) -and
    ([bool] $Current.securityWebhookIsFailClose -eq [bool] $Wanted.securityWebhookIsFailClose)
}

# ---------------------------------------------------------------------------------------------------------------
# HTTP helpers, also shipped to the parallel workers
# ---------------------------------------------------------------------------------------------------------------

function ConvertFrom-RacErrorBody {
    <#
    Error code and message from an HTTP error body. Dataverse and Graph send {"error":{"code","message"}}; other
    Microsoft APIs send {"code","message"} at the top level, or plain text. Never throws.
    #>
    param(
        [AllowNull()] [AllowEmptyString()] [string] $Body,
        [AllowNull()] [AllowEmptyString()] [string] $Fallback
    )
    $result = [pscustomobject]@{ Code = ''; Message = [string] $Fallback }
    if (-not $Body) { return $result }
    $result.Message = $Body
    $json = $null
    try { $json = $Body | ConvertFrom-Json -ErrorAction Stop } catch { return $result }
    # Some APIs send the message as a bare JSON string.
    if ($json -is [string]) { $result.Message = $json.Trim(); return $result }
    if ($json -isnot [pscustomobject]) { return $result }
    $source = if ($json.PSObject.Properties['error'] -and $json.error -is [pscustomobject]) { $json.error } else { $json }
    if ($source.PSObject.Properties['code'] -and $source.code) { $result.Code = [string] $source.code }
    if ($source.PSObject.Properties['message'] -and $source.message) { $result.Message = [string] $source.message }
    $result
}

function Invoke-RacRequest {
    <#
    Invoke-RestMethod with retries on 429 and 5xx, honouring Retry-After. A final failure throws an exception
    whose Data holds HttpStatus, Code (the Dataverse or Graph error code) and Message. Pass -Response to get the
    status code and response headers of a successful call (StatusCode, Headers).
    #>
    param(
        [Parameter(Mandatory)] [string] $Method,
        [Parameter(Mandatory)] [string] $Uri,
        [Parameter(Mandatory)] [string] $Token,
        $Body,
        [hashtable] $ExtraHeaders = @{},
        [int] $MaxAttempts = 6,
        [hashtable] $Response
    )
    $headers = @{
        Authorization      = "Bearer $Token"
        Accept             = 'application/json'
        'OData-MaxVersion' = '4.0'
        'OData-Version'    = '4.0'
    }
    foreach ($k in $ExtraHeaders.Keys) { $headers[$k] = $ExtraHeaders[$k] }
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 10 -Compress } else { $null }

    for ($attempt = 1; ; $attempt++) {
        try {
            $params = @{ Method = $Method; Uri = $Uri; Headers = $headers }
            if ($null -ne $json) {
                $params.Body = [Text.Encoding]::UTF8.GetBytes($json)
                $params.ContentType = 'application/json; charset=utf-8'
            }
            $statusCode = 0
            $responseHeaders = $null
            $result = Invoke-RestMethod @params -StatusCodeVariable statusCode -ResponseHeadersVariable responseHeaders
            if ($null -ne $Response) {
                $Response.StatusCode = [int] $statusCode
                $Response.Headers = $responseHeaders
            }
            return $result
        } catch {
            $status = 0
            $retryAfter = $null
            # Not $response: PowerShell names ignore case, so that would assign to the [hashtable] $Response parameter.
            $errorResponse = $_.Exception.PSObject.Properties['Response'] ? $_.Exception.Response : $null
            if ($errorResponse) {
                $status = [int] $errorResponse.StatusCode
                if ($errorResponse.Headers -and $errorResponse.Headers.RetryAfter -and $errorResponse.Headers.RetryAfter.Delta) {
                    $retryAfter = [int] [math]::Ceiling($errorResponse.Headers.RetryAfter.Delta.TotalSeconds)
                }
            }
            $parsed = ConvertFrom-RacErrorBody -Body ($_.ErrorDetails ? $_.ErrorDetails.Message : $null) `
                -Fallback $_.Exception.Message
            $code = $parsed.Code
            $message = $parsed.Message
            $retryable = ($status -eq 429 -or $status -ge 500 -or $status -eq 0)
            if ($retryable -and $attempt -lt $MaxAttempts) {
                $delay = if ($retryAfter) { $retryAfter } else { [math]::Min(60, [math]::Pow(2, $attempt)) }
                Start-Sleep -Seconds $delay
                continue
            }
            $ex = [System.Exception]::new("$Method $Uri failed: HTTP $status $code $message")
            $ex.Data['HttpStatus'] = $status
            $ex.Data['Code'] = $code
            $ex.Data['Message'] = $message
            throw $ex
        }
    }
}

function Get-RacAppToken {
    <# Client-credentials token for the app, retried while a new secret or app propagates in Entra. #>
    param(
        [Parameter(Mandatory)] [string] $TenantId,
        [Parameter(Mandatory)] [string] $ClientId,
        [Parameter(Mandatory)] [securestring] $Secret,
        [Parameter(Mandatory)] [string] $Scope,
        [string] $Authority = 'https://login.microsoftonline.com',
        [int] $TimeoutSeconds = 180
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            $plain = [System.Net.NetworkCredential]::new('', $Secret).Password
            $resp = Invoke-RestMethod -Method Post -Uri "$Authority/$TenantId/oauth2/v2.0/token" -Body @{
                client_id     = $ClientId
                client_secret = $plain
                scope         = $Scope
                grant_type    = 'client_credentials'
            }
            return $resp.access_token
        } catch {
            if ((Get-Date) -gt $deadline) { throw "Could not get a token for the app: $($_.Exception.Message)" }
            Start-Sleep -Seconds 15
        } finally {
            $plain = $null
        }
    }
}

function Invoke-RacEnvironmentSetup {
    <#
    Sets up one environment: role solution, application user, role assignment, access check. Returns one report
    row. Runs inside a parallel worker; everything it needs is passed in.
    #>
    param(
        [Parameter(Mandatory)] $Environment,
        [Parameter(Mandatory)] [string] $DataverseToken,
        [AllowEmptyString()] [string] $AppId,
        [Parameter(Mandatory)] [string] $TenantId,
        [AllowNull()] [securestring] $Secret,
        [Parameter(Mandatory)] [string] $SolutionBase64,
        [Parameter(Mandatory)] [string] $SolutionVersion,
        [Parameter(Mandatory)] [string] $SolutionUniqueName,
        [Parameter(Mandatory)] [string] $RoleId,
        [Parameter(Mandatory)] [string] $RoleName,
        [Parameter(Mandatory)] [string] $ManualRoleName,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $VerifyTables,
        [Parameter(Mandatory)] [string] $Authority,
        [bool] $DryRun,
        # How long to keep retrying the access check while a new role assignment takes effect.
        [int] $AccessCheckSeconds = 180
    )
    $row = [ordered]@{
        EnvironmentId   = $Environment.EnvironmentId
        DisplayName     = $Environment.DisplayName
        InstanceUrl     = $Environment.InstanceUrl
        Status          = 'error'
        Solution        = ''
        AppUser         = ''
        RoleAssignment  = ''
        Detail          = ''
    }
    $api = "$($Environment.InstanceUrl)/api/data/v9.2"
    $t = $DataverseToken
    $notes = [System.Collections.Generic.List[string]]::new()
    # Set while the admin's call acts on the app's user, so a failure there isn't blamed on the admin's account.
    $targetStep = ''

    try {
        # 1. Role solution.
        $filter = "uniquename eq '$SolutionUniqueName'"
        $installed = (Invoke-RacRequest -Method Get -Token $t -Uri "$api/solutions?`$select=solutionid,uniquename,version,ismanaged&`$filter=$filter").value |
            Select-Object -First 1
        $action = Get-RacSolutionAction -Installed $installed -BundledVersion $SolutionVersion
        if ($action -eq 'conflict') {
            $row.Status = 'import_failed'
            $row.Solution = 'conflict'
            $row.Detail = "An unmanaged solution named $SolutionUniqueName exists."
            return [pscustomobject] $row
        }
        if ($action -in 'import', 'upgrade') {
            if ($DryRun) {
                $notes.Add("would $action solution $SolutionVersion")
            } else {
                $actionName = if ($action -eq 'import') { 'ImportSolutionAsync' } else { 'StageAndUpgradeAsync' }
                $body = @{
                    OverwriteUnmanagedCustomizations = $false
                    PublishWorkflows                 = $false
                    CustomizationFile                = $SolutionBase64
                }
                $started = $null
                for ($try = 1; $try -le 6 -and -not $started; $try++) {
                    try {
                        $started = Invoke-RacRequest -Method Post -Token $t -Uri "$api/$actionName" -Body $body
                    } catch {
                        # Dataverse runs one import per environment at a time.
                        if ($_.Exception.Data['Message'] -match 'Cannot start another' -and $try -lt 6) {
                            Start-Sleep -Seconds 30
                        } else { throw }
                    }
                }
                $deadline = (Get-Date).AddMinutes(10)
                while ($true) {
                    Start-Sleep -Seconds 10
                    $op = Invoke-RacRequest -Method Get -Token $t -Uri "$api/asyncoperations($($started.AsyncOperationId))?`$select=statecode,statuscode,message,friendlymessage"
                    if ($op.statecode -eq 3) { break }
                    if ((Get-Date) -gt $deadline) {
                        $row.Status = 'import_failed'
                        $row.Solution = "$action timed out"
                        $row.Detail = "The solution $action was still running after 10 minutes."
                        return [pscustomobject] $row
                    }
                }
                if ($op.statuscode -ne 30) {
                    $msg = if ($op.friendlymessage) { $op.friendlymessage } else { $op.message }
                    # Dataverse can fail an import without any message; name the job so support can look it up.
                    if (-not $msg) {
                        $msg = "The solution $action failed (async operation $($started.AsyncOperationId), status $($op.statuscode))."
                    }
                    $row.Status = 'import_failed'
                    $row.Solution = "$action failed"
                    $row.Detail = [string] $msg
                    return [pscustomobject] $row
                }
            }
        }
        $row.Solution = if ($action -eq 'present') { "present $($installed.version)" } else { "$action $SolutionVersion" }

        # 2. Role, by the solution's fixed ID; flag a hand-made role left from the manual setup.
        $rootBu = (Invoke-RacRequest -Method Get -Token $t -Uri "$api/businessunits?`$select=businessunitid&`$filter=_parentbusinessunitid_value eq null").value |
            Select-Object -First 1
        $nameFilter = "(name eq '$RoleName' or name eq '$ManualRoleName') and _businessunitid_value eq $($rootBu.businessunitid)"
        $named = @((Invoke-RacRequest -Method Get -Token $t -Uri "$api/roles?`$select=roleid,name&`$filter=$nameFilter").value)
        $roleExists = [bool] ($named | Where-Object { $_.roleid -eq $RoleId })
        $duplicate = [bool] ($named | Where-Object { $_.roleid -ne $RoleId })
        if (-not $roleExists -and -not ($DryRun -and $action -ne 'present')) {
            $row.Status = 'role_not_installed'
            $row.Detail = ("The $SolutionUniqueName solution is installed, but its '$RoleName' role ($RoleId) isn't in " +
                "the environment's root business unit. A rerun alone won't fix this.")
            return [pscustomobject] $row
        }

        if (-not $AppId) {
            # Dry run without an app: nothing more to check.
            $row.Status = 'dry_run'
            $notes.Add('would add the app user and assign the role')
            $row.Detail = $notes -join '; '
            return [pscustomobject] $row
        }

        # 3. Application user.
        $user = (Invoke-RacRequest -Method Get -Token $t -Uri "$api/systemusers?`$select=systemuserid,isdisabled&`$filter=applicationid eq $AppId").value |
            Select-Object -First 1
        if ($user) {
            $row.AppUser = 'present'
            if ($user.isdisabled) {
                $row.Status = 'app_user_disabled'
                $row.Detail = "The app's application user exists but is disabled."
                return [pscustomobject] $row
            }
        } elseif ($DryRun) {
            $row.AppUser = 'would create'
        } else {
            # A new app can take a minute to become visible to Dataverse.
            $deadline = (Get-Date).AddMinutes(3)
            $targetStep = "create the app's application user"
            while (-not $user) {
                try {
                    $user = Invoke-RacRequest -Method Post -Token $t -Uri "$api/systemusers?`$select=systemuserid,isdisabled" `
                        -ExtraHeaders @{ Prefer = 'return=representation' } -Body @{
                        applicationid             = $AppId
                        'businessunitid@odata.bind' = "/businessunits($($rootBu.businessunitid))"
                    }
                } catch {
                    if ((Get-Date) -gt $deadline) { throw }
                    Start-Sleep -Seconds 20
                }
            }
            $targetStep = ''
            $row.AppUser = 'created'
        }

        # 4. Role assignment.
        if ($user -and $roleExists) {
            $assigned = @((Invoke-RacRequest -Method Get -Token $t -Uri "$api/systemusers($($user.systemuserid))/systemuserroles_association?`$select=roleid&`$filter=roleid eq $RoleId").value)
            if ($assigned.Count -gt 0) {
                $row.RoleAssignment = 'present'
            } elseif ($DryRun) {
                $row.RoleAssignment = 'would assign'
            } else {
                $targetStep = "assign the role to the app's application user"
                Invoke-RacRequest -Method Post -Token $t -Uri "$api/systemusers($($user.systemuserid))/systemuserroles_association/`$ref" `
                    -Body @{ '@odata.id' = "$api/roles($RoleId)" } | Out-Null
                $targetStep = ''
                $row.RoleAssignment = 'assigned'
            }
        } else {
            $row.RoleAssignment = 'would assign'
        }

        if ($DryRun) {
            $row.Status = 'dry_run'
            $row.Detail = $notes -join '; '
            return [pscustomobject] $row
        }

        # 5. Read every table as the app, the way Rubrik Agent Cloud will. New assignments can take a minute.
        if (-not $Secret) {
            $row.Status = 'ok'
            $notes.Add('access not checked (no client secret)')
        } else {
            $appToken = Get-RacAppToken -TenantId $TenantId -ClientId $AppId -Secret $Secret `
                -Scope "$($Environment.InstanceUrl)/.default" -Authority $Authority
            $deadline = (Get-Date).AddSeconds($AccessCheckSeconds)
            while ($true) {
                $failure = $null
                foreach ($table in $VerifyTables.Keys) {
                    try {
                        Invoke-RacRequest -Method Get -Token $appToken -MaxAttempts 3 `
                            -Uri "$api/$($table)?`$select=$($VerifyTables[$table])&`$top=1" | Out-Null
                    } catch {
                        $failure = @{ Table = $table; Data = $_.Exception.Data; Message = $_.Exception.Message }
                        break
                    }
                }
                if (-not $failure) { $row.Status = 'ok'; break }
                if ((Get-Date) -ge $deadline) {
                    $row.Status = Get-RacFailureStatus -DataverseCode ([string] $failure.Data['Code']) `
                        -RuntimeState $Environment.RuntimeState
                    $notes.Add("The app cannot read $($failure.Table): $($failure.Data['Code']) $($failure.Data['Message'])")
                    break
                }
                Start-Sleep -Seconds 20
            }
        }
        if ($row.Status -eq 'ok' -and $duplicate) {
            $row.Status = 'duplicate_role_name'
            $notes.Add("a hand-made '$ManualRoleName' role from a manual setup also exists; this app doesn't use it. " +
                "Delete it only if no other application user still holds it")
        }
        $row.Detail = $notes -join '; '
    } catch {
        $row.Status = Get-RacFailureStatus -DataverseCode ([string] $_.Exception.Data['Code']) `
            -RuntimeState $Environment.RuntimeState -HttpStatus ([int] $_.Exception.Data['HttpStatus']) -Caller Admin
        # The admin makes these two calls, but they act on the app's user. Privileges are checked on the caller, so a
        # role code still means the admin; "user disabled" could be either account, so don't guess.
        $ambiguousDisabled = ($targetStep -and $row.Status -eq 'admin_user_disabled')
        if ($ambiguousDisabled) { $row.Status = 'error' }
        # Inside the switch, $_ is the status, not the error.
        $failureMessage = $_.Exception.Message
        # Dataverse's own code and message, without the request line, for the admin_* causes.
        $dataverseSaid = ('{0} {1}' -f $_.Exception.Data['Code'], $_.Exception.Data['Message']).Trim()
        # The fix is added later from StatusFixes; this is only the cause.
        $row.Detail = switch ($row.Status) {
            'token_expired' { 'The sign-in expired during the run (HTTP 401).' }
            'admin_role_missing' {
                ('Your signed-in account has no System Administrator role in this environment, so the script ' +
                    "can't set it up. Dataverse said: $dataverseSaid")
            }
            'admin_user_disabled' {
                ("Your signed-in account is disabled in this environment, so the script can't set it up; often it " +
                    "isn't in the environment's security group. Dataverse said: $dataverseSaid")
            }
            default {
                if ($ambiguousDisabled) {
                    ("Dataverse refused to $targetStep because a user is disabled; that can be your signed-in " +
                        "account or the app's application user. Dataverse said: $dataverseSaid")
                } else { $failureMessage }
            }
        }
    }
    [pscustomobject] $row
}

function Test-RacWebhookEndpoint {
    <#
    Checks the webhook is live: an unauthenticated POST to its validate route must be refused with 401. A removed
    webhook has no route (404) and an unreachable host fails. Returns $null if live, else a sentence for the admin.
    #>
    param([Parameter(Mandatory)] [string] $Endpoint)
    $uri = $Endpoint.TrimEnd('/') + '/validate'
    try {
        $resp = Invoke-WebRequest -Method Post -Uri $uri -Body '{}' -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 20
    } catch {
        return "The webhook URL can't be reached: $($_.Exception.Message)"
    }
    $status = [int] $resp.StatusCode
    if ($status -eq 401) { return $null }
    if ($status -eq 404) {
        return 'The webhook URL was not found (HTTP 404). Copy it again from Rubrik Agent Cloud; the connection may have been deleted.'
    }
    "The webhook URL answered HTTP $status instead of 401. Copy it again from Rubrik Agent Cloud."
}

function Invoke-RacThreatDetectionSetup {
    <#
    Turns on threat detection (tool blocking) in one environment the way the admin center does on Save: read the
    current settings, have Copilot Studio validate the app and endpoint, save the settings, wait for the save and
    read them back. Returns one report row. Runs inside a parallel worker; everything it needs is passed in.
    Without -PowerPlatformToken the Copilot Studio check is skipped: it needs a token with the delegated
    CopilotStudio.AdminActions.Invoke permission, which the Azure sign-in doesn't have.
    Statuses: already, configured, saved, would_configure, check_failed, timed_out, token_expired, failed.
    #>
    param(
        [Parameter(Mandatory)] $Environment,
        [Parameter(Mandatory)] [string] $BapToken,
        [string] $PowerPlatformToken,
        [Parameter(Mandatory)] [string] $AppId,
        [Parameter(Mandatory)] [string] $Endpoint,
        [Parameter(Mandatory)] [string] $BapEnvironmentUri,
        [string] $EnvironmentApiSuffix,
        [string] $TestApiVersion,
        [bool] $DryRun,
        [int] $SaveTimeoutSeconds = 180
    )
    $row = [ordered]@{
        EnvironmentId   = $Environment.EnvironmentId
        DisplayName     = $Environment.DisplayName
        ThreatDetection = ''
        Detail          = ''
    }
    $wanted = Get-RacThreatDetectionSetting -AppId $AppId -Endpoint $Endpoint
    $envUri = $BapEnvironmentUri -f $Environment.EnvironmentId

    function Get-HeaderValue([hashtable] $Response, [string] $Name) {
        # Response header names differ in case between HTTP/1.1 and HTTP/2.
        if (-not $Response -or -not $Response.Headers) { return $null }
        foreach ($key in $Response.Headers.Keys) {
            if ($key -ieq $Name) { return [string] @($Response.Headers[$key])[0] }
        }
        $null
    }

    function Get-CurrentSetting {
        $envObject = Invoke-RacRequest -Method Get -Uri $envUri -Token $BapToken
        if ($envObject.PSObject.Properties['properties'] -and
            $envObject.properties.PSObject.Properties['copilotSecurityWebhookSettings']) {
            return $envObject.properties.copilotSecurityWebhookSettings
        }
        $null
    }

    try {
        # 1. Already set the same way: nothing to do.
        if (Test-RacThreatDetectionMatch -Current (Get-CurrentSetting) -Wanted $wanted) {
            $row.ThreatDetection = 'already'
            return [pscustomobject] $row
        }

        # 2. With a Power Platform token: Copilot Studio gets a token for the app and calls the endpoint, as the
        #    admin center's Save does first, so a missing service principal, a wrong app ID or a dead webhook fails
        #    before anything changes. Without one, the caller has checked the service principal and webhook.
        if ($PowerPlatformToken) {
            $apiHost = Get-RacEnvironmentApiHost -EnvironmentId $Environment.EnvironmentId -Suffix $EnvironmentApiSuffix
            $testUri = "https://$apiHost/powervirtualagents/api/securityExtensibility/test?api-version=$TestApiVersion"
            $check = $null
            try {
                $check = Invoke-RacRequest -Method Post -Uri $testUri -Token $PowerPlatformToken -MaxAttempts 3 `
                    -Body ([ordered]@{ endpoint = $Endpoint; appId = $AppId })
            } catch {
                # A failed check can come back as an error status whose body is the same {isValid, errorMessage} object.
                $original = $_.Exception
                $parsedCheck = $null
                try { $parsedCheck = [string] $original.Data['Message'] | ConvertFrom-Json -ErrorAction Stop } catch { $parsedCheck = $null }
                if ($parsedCheck -isnot [pscustomobject] -or -not $parsedCheck.PSObject.Properties['isValid']) { throw $original }
                $check = $parsedCheck
            }
            if (-not $check.isValid) {
                $row.ThreatDetection = 'check_failed'
                $row.Detail = if ($check.PSObject.Properties['errorMessage']) { [string] $check.errorMessage } else { 'Copilot Studio rejected the app or endpoint.' }
                return [pscustomobject] $row
            }
        }
        if ($DryRun) {
            $row.ThreatDetection = 'would_configure'
            return [pscustomobject] $row
        }

        # 3. Save. The admin API answers 202 with a Location to poll.
        $saved = @{}
        Invoke-RacRequest -Method Patch -Uri $envUri -Token $BapToken -Response $saved `
            -Body @{ properties = @{ copilotSecurityWebhookSettings = $wanted } } | Out-Null
        $location = Get-HeaderValue $saved 'Location'
        if ($saved.StatusCode -eq 202 -and $location) {
            $deadline = (Get-Date).AddSeconds($SaveTimeoutSeconds)
            while ($true) {
                $wait = 5
                $retryAfter = Get-HeaderValue $saved 'Retry-After'
                if ($retryAfter) { [int]::TryParse($retryAfter, [ref] $wait) | Out-Null }
                Start-Sleep -Seconds ([math]::Max(1, [math]::Min(30, $wait)))
                $poll = @{}
                $op = Invoke-RacRequest -Method Get -Uri $location -Token $BapToken -Response $poll
                $state = $null
                if ($op -and $op.PSObject.Properties['state'] -and $op.state.PSObject.Properties['id']) { $state = [string] $op.state.id }
                elseif ($op -and $op.PSObject.Properties['status']) { $state = [string] $op.status }
                if ($state -in 'Failed', 'Canceled', 'Cancelled') { throw "The admin API reported the save as $state." }
                if ($poll.StatusCode -ne 202 -or $state -eq 'Succeeded') { break }
                if ((Get-Date) -gt $deadline) {
                    $row.ThreatDetection = 'timed_out'
                    $row.Detail = "The save was still running after $SaveTimeoutSeconds s; check the environment in the admin center."
                    return [pscustomobject] $row
                }
                $saved = $poll
            }
        }

        # 4. Read back. The admin API's environment read does not return these settings today (2026-11), so an
        #    accepted save is reported as saved; configured is kept for when the read returns them.
        $after = Get-CurrentSetting
        if (Test-RacThreatDetectionMatch -Current $after -Wanted $wanted) {
            $row.ThreatDetection = 'configured'
        } elseif ($null -eq $after) {
            $row.ThreatDetection = 'saved'
            $row.Detail = 'The admin API accepted the save; Microsoft does not return the setting to confirm it.'
        } else {
            $row.ThreatDetection = 'failed'
            $row.Detail = 'Saved, but the environment reports different threat detection settings.'
        }
    } catch {
        if ([int] $_.Exception.Data['HttpStatus'] -eq 401) {
            $row.ThreatDetection = 'token_expired'
            $row.Detail = 'The sign-in expired during the run (HTTP 401). Rerun ToolBlocking to finish this environment.'
        } else {
            $row.ThreatDetection = 'failed'
            $row.Detail = $_.Exception.Message
        }
    }
    [pscustomobject] $row
}

# ---------------------------------------------------------------------------------------------------------------
# Tenant-level steps
# ---------------------------------------------------------------------------------------------------------------

function ConvertFrom-RacAzToken {
    <# Get-AzAccessToken returns a SecureString token in newer Az.Accounts versions and a string in older ones. #>
    param([Parameter(Mandatory)] $AccessToken)
    if ($AccessToken.Token -is [securestring]) {
        return [System.Net.NetworkCredential]::new('', $AccessToken.Token).Password
    }
    [string] $AccessToken.Token
}

function Get-RacAzToken {
    param([Parameter(Mandatory)] [string] $Resource)
    $WhatIfPreference = $false
    ConvertFrom-RacAzToken -AccessToken (Get-AzAccessToken -ResourceUrl $Resource -WarningAction SilentlyContinue)
}

function Get-RacTenantEnvironment {
    <# Every environment in the tenant, from the Power Platform admin API. #>
    $token = Get-RacAzToken -Resource $script:Cloud.BapResource
    $uri = $script:Cloud.BapEnvironments
    $all = [System.Collections.Generic.List[object]]::new()
    while ($uri) {
        $page = Invoke-RacRequest -Method Get -Token $token -Uri $uri
        foreach ($raw in $page.value) { $all.Add((ConvertTo-RacEnvironment -Raw $raw)) }
        $uri = if ($page.PSObject.Properties['nextLink']) { $page.nextLink } else { $null }
    }
    $all.ToArray()
}

function Invoke-RacGraph {
    <#
    Microsoft Graph call as the signed-in admin, with a Graph token from the Azure sign-in. The Microsoft Graph
    PowerShell module isn't used: it ships its own copy of the Microsoft sign-in libraries, and loading it next to
    Az.Accounts in one process makes its sign-in hang.
    #>
    param(
        [Parameter(Mandatory)] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,
        $Body
    )
    $token = Get-RacAzToken -Resource $script:Cloud.Graph
    $params = @{ Method = $Method; Uri = "$($script:Cloud.Graph)$Path"; Token = $token }
    if ($null -ne $Body) { $params.Body = $Body }
    Invoke-RacRequest @params
}

function Test-RacGraphAccess {
    <#
    Checks the signed-in admin can make the Graph changes Setup needs. The token comes from Azure
    PowerShell's own app, so a tenant can restrict what it may do; a read that fails here would fail later, mid-run.
    #>
    try {
        Invoke-RacGraph -Method Get -Path '/v1.0/applications?$top=1&$select=id' | Out-Null
    } catch {
        $status = [int] $_.Exception.Data['HttpStatus']
        if ($status -in 401, 403) {
            throw ("The signed-in account can't manage app registrations through Microsoft Graph (HTTP $status " +
                "$($_.Exception.Data['Code'])). Sign in as a Global Administrator, or check that the tenant allows " +
                "Azure PowerShell to call Microsoft Graph.")
        }
        throw
    }
}

function Get-RacServicePrincipal {
    <#
    The app's service principal in this tenant, or $null. Looked up by app ID, so it also finds an app registered
    in another tenant; Setup needs only the service principal, not the app registration.
    #>
    param([Parameter(Mandatory)] [string] $ClientId)
    (Invoke-RacGraph -Method Get -Path "/v1.0/servicePrincipals?`$select=id,appId,displayName&`$filter=appId eq '$ClientId'").value |
        Select-Object -First 1
}

function New-RacServicePrincipal {
    <# Creates the service principal of an existing app in this tenant. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Caller gates it with ShouldProcess.')]
    param([Parameter(Mandatory)] [string] $ClientId)
    Invoke-RacGraph -Method Post -Path '/v1.0/servicePrincipals' -Body @{ appId = $ClientId }
}

function New-RacApp {
    <# Creates the app registration, its service principal and a client secret. Never reuses an existing app. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Caller gates it with ShouldProcess.')]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [int] $LifetimeMonths
    )
    $escaped = $Name.Replace("'", "''")
    $existing = @((Invoke-RacGraph -Method Get -Path "/v1.0/applications?`$select=appId&`$filter=displayName eq '$escaped'").value)
    if ($existing.Count -gt 0) {
        throw ("An app named '$Name' already exists ($($existing[0].appId)). This script only creates new apps: " +
            "pass a different -AppName, or -AppId <its client ID> to use the existing app.")
    }
    $app = Invoke-RacGraph -Method Post -Path '/v1.0/applications' -Body @{
        displayName    = $Name
        signInAudience = 'AzureADMyOrg'
        notes          = 'Created by Initialize-RubrikAgentCloud.ps1 for the Rubrik Agent Cloud Copilot Studio connection.'
    }
    $sp = Invoke-RacGraph -Method Post -Path '/v1.0/servicePrincipals' -Body @{ appId = $app.appId }
    $end = (Get-Date).ToUniversalTime().AddMonths($LifetimeMonths)
    $password = Invoke-RacGraph -Method Post -Path "/v1.0/applications/$($app.id)/addPassword" -Body @{
        passwordCredential = @{ displayName = 'Rubrik Agent Cloud'; endDateTime = $end.ToString('o') }
    }
    # Graph returns the new secret once, as plain text; hold it only as a SecureString from here on.
    $secret = [securestring]::new()
    foreach ($ch in $password.secretText.ToCharArray()) { $secret.AppendChar($ch) }
    $secret.MakeReadOnly()
    $password = $null
    [pscustomobject]@{
        ObjectId     = $app.id
        AppId        = $app.appId
        DisplayName  = $Name
        SpId         = $sp.id
        Secret       = $secret
        SecretExpiry = $end
    }
}

function Connect-RacService {
    <#
    Signs in once, to Azure. That one sign-in issues every token the script uses: Power Platform admin API,
    Dataverse and Microsoft Graph. Returns the tenant ID.
    #>
    param(
        [string] $Tenant,
        [switch] $DeviceCode
    )
    # -WhatIf guards changes to the tenant, not signing in: run the sign-in for real even in a dry run.
    $WhatIfPreference = $false
    # The script needs tokens, not an Azure subscription. Az.Accounts 5+ otherwise stops to ask which subscription to
    # use, which also fails when there's no keyboard input. Process scope: the user's own Az settings are untouched.
    Update-AzConfig -LoginExperienceV2 Off -Scope Process | Out-Null
    $azParams = @{ WarningAction = 'SilentlyContinue'; ErrorAction = 'Stop' }
    if ($Tenant) { $azParams.TenantId = $Tenant }
    if ($DeviceCode) { $azParams.UseDeviceAuthentication = $true }
    Write-Host 'Signing in...'
    $ctx = Connect-AzAccount @azParams
    $resolvedTenant = if ($Tenant) { $Tenant } else { $ctx.Context.Tenant.Id }
    if (-not $resolvedTenant) { throw 'Signed in, but could not tell which tenant; pass -TenantId.' }
    Write-Host "Signed in as $($ctx.Context.Account.Id) to tenant $resolvedTenant."
    Test-RacGraphAccess
    $resolvedTenant
}

function Read-RacConfirmation {
    param([string] $Prompt)
    $answer = Read-Host "$Prompt [y/N]"
    $answer -match '^(y|yes)$'
}

# ---------------------------------------------------------------------------------------------------------------
# Phases
# ---------------------------------------------------------------------------------------------------------------

function Invoke-RacSetup {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()
    $dryRun = [bool] $WhatIfPreference

    # Checked before sign-in: both go into Graph and Dataverse filters, where a typo would fail every environment.
    $appIdText = if ($AppId) { ConvertTo-RacGuid -Name AppId -Value $AppId } else { '' }
    if ($TenantId) { [void] (ConvertTo-RacGuid -Name TenantId -Value $TenantId) }

    # Solution file and its integrity.
    $solutionFile = if ($SolutionPath) { $SolutionPath } else { Join-Path $PSScriptRoot $script:SolutionFileName }
    if (-not (Test-Path -LiteralPath $solutionFile)) { throw "Solution file not found: $solutionFile" }
    $solutionVersion = $script:SolutionVersion
    if ($script:SolutionSha256 -like '__*') {
        Write-Warning 'Development copy of the script: the solution file is not checked against a bundled hash.'
        $solutionVersion = Read-RacSolutionVersion -Path $solutionFile
    } else {
        $actual = (Get-FileHash -LiteralPath $solutionFile -Algorithm SHA256).Hash
        if ($actual -ine $script:SolutionSha256) {
            throw "Solution file $solutionFile does not match this script (SHA-256 $actual, expected $($script:SolutionSha256))."
        }
    }
    $solutionBase64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $solutionFile)))

    $include = $Environments
    if ($EnvironmentsCsv) {
        $include = @(Import-Csv -LiteralPath $EnvironmentsCsv | ForEach-Object { $_.EnvironmentId } | Where-Object { $_ })
        if ($include.Count -eq 0) { throw "$EnvironmentsCsv has no EnvironmentId values." }
    }

    $tenant = Connect-RacService -Tenant $TenantId -DeviceCode:$UseDeviceCode

    # 1. Environments. Fails before any write when the selection is too large or names an unknown environment.
    Write-Host 'Listing environments...'
    $all = Get-RacTenantEnvironment
    $selection = Select-RacEnvironment -All $all -Include $include -Exclude $ExcludeEnvironments -Max $script:MaxEnvironmentsPerConnection
    if ($selection.Unknown.Count -gt 0) {
        throw "No environment matches: $($selection.Unknown -join ', ')"
    }
    $notReady = @($selection.Selected | Where-Object { $_.ProvisioningState -and $_.ProvisioningState -ne 'Succeeded' })
    $targets = @($selection.Selected | Where-Object { -not ($_.ProvisioningState -and $_.ProvisioningState -ne 'Succeeded') })
    Write-Host ("{0} environments in the tenant; {1} selected with Dataverse ({2} still provisioning), {3} without Dataverse." -f
        $all.Count, $selection.Selected.Count, $notReady.Count, $selection.NoDataverse.Count)
    if ($targets.Count -eq 0) { throw 'No environments to set up.' }

    # An existing app needs a service principal here; look it up first so the confirmation says if one is created.
    $existingSp = $null
    if ($appIdText) {
        $existingSp = Get-RacServicePrincipal -ClientId $appIdText
        if (-not $existingSp -and $dryRun) {
            Write-Warning "App $appIdText has no service principal in this tenant; a real run would create it."
        }
    }

    if (-not $dryRun -and -not $Force) {
        $what = if (-not $appIdText) { "create app '$AppName'" } elseif ($existingSp) { "use app '$($existingSp.displayName)' ($appIdText)" } else { "create the service principal of app $appIdText, use the app," }
        if (-not (Read-RacConfirmation "This will $what and set up $($targets.Count) environments. Continue?")) {
            Write-Host 'Stopped; nothing was changed.'
            return
        }
    }

    # 2. App.
    $app = $null
    $secret = $null
    $secretExpiry = $null
    $created = $false
    if ($appIdText) {
        $sp = $existingSp
        if (-not $sp -and $PSCmdlet.ShouldProcess("Entra tenant $tenant", "Create the service principal of app $appIdText")) {
            $sp = New-RacServicePrincipal -ClientId $appIdText
            Write-Host "Created the service principal of app $appIdText."
        }
        $appName = if ($sp) { $sp.displayName } else { $appIdText }
        $app = [pscustomobject]@{ AppId = $appIdText; DisplayName = $appName }
        Write-Host "Using app '$appName' ($appIdText)."
        $entered = Read-Host -AsSecureString 'Client secret, to check access (press Enter to skip the check)'
        if ($entered.Length -gt 0) { $secret = $entered }
    } elseif ($PSCmdlet.ShouldProcess("Entra tenant $tenant", "Create app '$AppName', service principal and client secret")) {
        $app = New-RacApp -Name $AppName -LifetimeMonths $SecretLifetimeMonths
        $secret = $app.Secret
        $secretExpiry = $app.SecretExpiry
        $created = $true
        Write-Host "Created app '$($app.DisplayName)' ($($app.AppId)); secret expires $($secretExpiry.ToString('yyyy-MM-dd'))."
    } else {
        # -WhatIf: still check the name so a real run won't stop on it.
        $escaped = $AppName.Replace("'", "''")
        if (@((Invoke-RacGraph -Method Get -Path "/v1.0/applications?`$select=appId&`$filter=displayName eq '$escaped'").value).Count -gt 0) {
            Write-Warning "An app named '$AppName' already exists; a real run would stop here."
        }
    }

    # 3. Environments, in parallel.
    Write-Host "Getting Dataverse tokens for $($targets.Count) environments..."
    $tokens = @{}
    $i = 0
    foreach ($e in $targets) {
        $i++
        Write-Progress -Activity 'Dataverse tokens' -Status $e.DisplayName -PercentComplete (100 * $i / $targets.Count)
        $tokens[$e.EnvironmentId] = Get-RacAzToken -Resource $e.InstanceUrl
    }
    Write-Progress -Activity 'Dataverse tokens' -Completed

    $functions = @{}
    foreach ($name in 'ConvertFrom-RacErrorBody', 'Invoke-RacRequest', 'Get-RacAppToken', 'Get-RacSolutionAction', 'Get-RacFailureStatus', 'Invoke-RacEnvironmentSetup') {
        $functions[$name] = (Get-Item "function:$name").ScriptBlock.ToString()
    }
    $common = @{
        AppId              = if ($app) { $app.AppId } else { '' }
        TenantId           = $tenant
        Secret             = $secret
        SolutionBase64     = $solutionBase64
        SolutionVersion    = $solutionVersion
        SolutionUniqueName = $script:SolutionUniqueName
        RoleId             = $script:RoleId
        RoleName           = $script:RoleName
        ManualRoleName     = $script:ManualRoleName
        VerifyTables       = $script:VerifyTables
        Authority          = $script:Cloud.Authority
        DryRun             = $dryRun
    }

    Write-Host "Setting up $($targets.Count) environments, $ThrottleLimit at a time..."
    $started = Get-Date
    $rows = $targets | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $ErrorActionPreference = 'Stop'
        $functionSources = $using:functions
        foreach ($name in $functionSources.Keys) {
            Set-Item -Path "function:$name" -Value ([scriptblock]::Create($functionSources[$name]))
        }
        $setupParams = $using:common
        $tokenTable = $using:tokens
        $result = Invoke-RacEnvironmentSetup -Environment $_ -DataverseToken $tokenTable[$_.EnvironmentId] @setupParams
        Write-Host ("  {0,-40} {1}" -f $_.DisplayName, $result.Status)
        $result
    }
    $rows = @($rows) + @($notReady | ForEach-Object {
            [pscustomobject][ordered]@{
                EnvironmentId = $_.EnvironmentId; DisplayName = $_.DisplayName; InstanceUrl = $_.InstanceUrl
                Status = 'not_ready'; Solution = ''; AppUser = ''; RoleAssignment = ''
                Detail = "The environment is still being provisioned (state $($_.ProvisioningState))."
            }
        }) + @($selection.NoDataverse | ForEach-Object {
            [pscustomobject][ordered]@{
                EnvironmentId = $_.EnvironmentId; DisplayName = $_.DisplayName; InstanceUrl = ''
                Status = 'no_dataverse'; Solution = ''; AppUser = ''; RoleAssignment = ''
                Detail = 'No Dataverse database; Rubrik Agent Cloud cannot connect to it.'
            }
        })
    $elapsed = (Get-Date) - $started

    $appIdForFix = if ($app) { $app.AppId } else { '' }
    $rows = Add-RacFixToRows -Rows $rows -Fixes $script:StatusFixes -AppId $appIdForFix

    # 4. Report.
    $dir = if ($ReportDirectory) { $ReportDirectory } else { (Get-Location).Path }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $csv = Join-Path $dir "rac-onboarding-$stamp.csv"
    # The report is local and wanted for a dry run too, so write it regardless of -WhatIf.
    $rows | Sort-Object Status, DisplayName | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding utf8 -WhatIf:$false
    $summaryLines = @(
        "Tenant:           $tenant"
        "App:              $(if ($app) { "$($app.DisplayName) ($($app.AppId))" } else { 'not created (-WhatIf)' })"
        "Secret expires:   $(if ($secretExpiry) { $secretExpiry.ToString('yyyy-MM-dd') } else { 'n/a' })"
        "Script:           $($script:ScriptVersion)"
        "Solution:         $($script:SolutionUniqueName) $solutionVersion"
        "Environments:     $($rows.Count) in $([int] $elapsed.TotalMinutes) min"
    ) + @($rows | Group-Object Status | Sort-Object Name | ForEach-Object { "  {0,-20} {1}" -f $_.Name, $_.Count })
    $summary = Join-Path $dir "rac-onboarding-$stamp.summary.txt"
    $summaryLines | Set-Content -LiteralPath $summary -Encoding utf8 -WhatIf:$false
    Write-Host ''
    $summaryLines | ForEach-Object { Write-Host $_ }
    Write-Host "Report:           $csv"

    # 5. Hand-off.
    if ($created) {
        $ready = @($rows | Where-Object { $_.Status -in $script:ReadyStatuses }).Count
        Write-Host ''
        Write-Host "Enter these in Rubrik Agent Cloud when you create the Copilot Studio connection ($ready environments ready):"
        Write-Host "  Tenant ID / Directory ID: $tenant"
        Write-Host "  Client ID / Application ID: $($app.AppId)"
        Write-Host 'The client secret is shown once and is not saved anywhere. Make sure no one can see your screen.'
        [void] (Read-Host 'Press Enter to show the client secret')
        Write-Host "  Client secret: $([System.Net.NetworkCredential]::new('', $secret).Password)"
        [void] (Read-Host 'Copy it now, then press Enter to clear the screen')
        Clear-Host
        Write-Host "Done. Report: $csv"
    } elseif ($app -and -not $dryRun) {
        # -AppId: say what to do in Rubrik Agent Cloud for the environments this run newly set up.
        $handoff = @(Get-RacExistingAppHandoff -Rows $rows -AppId $app.AppId -AppName $app.DisplayName -TenantId $tenant `
            -ReportPath $csv -ReadyStatuses $script:ReadyStatuses)
        if ($handoff.Count -gt 0) {
            Write-Host ''
            $handoff | ForEach-Object { Write-Host $_ }
        }
    }
}

function Read-RacSolutionVersion {
    <# Reads the version from solution.xml inside a solution zip. #>
    param([Parameter(Mandatory)] [string] $Path)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Path))
    try {
        $entry = $zip.Entries | Where-Object { $_.FullName -ieq 'solution.xml' } | Select-Object -First 1
        if (-not $entry) { throw "$Path has no solution.xml." }
        $reader = [IO.StreamReader]::new($entry.Open())
        try { ([xml] $reader.ReadToEnd()).ImportExportXml.SolutionManifest.Version } finally { $reader.Dispose() }
    } finally { $zip.Dispose() }
}

function Invoke-RacToolBlocking {
    <#
    Prints the tool blocking steps. Tool blocking uses the Rubrik connection app: an admin creates its service
    principal once with the printed Azure CLI command. Without -ConfigureThreatDetection it changes nothing and needs
    no sign-in; with it, it turns threat detection on in every environment that finished Setup.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()
    if (-not $ConnectionAppId) { throw '-ConnectionAppId is required for -Phase ToolBlocking.' }
    $parsedAppId = ConvertTo-RacGuid -Name ConnectionAppId -Value $ConnectionAppId
    $parsedTenantId = if ($TenantId) { ConvertTo-RacGuid -Name TenantId -Value $TenantId } else { '' }
    if (-not $WebhookUrl) { throw '-WebhookUrl is required for -Phase ToolBlocking.' }
    $uri = $null
    if (-not [Uri]::TryCreate($WebhookUrl, [UriKind]::Absolute, [ref] $uri) -or $uri.Scheme -ne 'https') {
        throw "-WebhookUrl must be an https URL: $WebhookUrl"
    }
    if ($ConfigureThreatDetection -and -not $ReportPath) {
        throw '-ConfigureThreatDetection needs -ReportPath: the Setup report lists the environments to configure.'
    }
    $appIdText = $parsedAppId.ToString()
    $tenantArg = if ($TenantId) { $parsedTenantId.ToString() } else { '<tenant ID>' }
    $ready = @()
    if ($ReportPath) {
        $ready = @(Import-Csv -LiteralPath $ReportPath | Where-Object { $_.Status -in $script:ReadyStatuses } | Sort-Object DisplayName)
    }

    Write-Host 'Tool blocking, two parts:'
    Write-Host ''
    Write-Host 'A. Once per tenant: create the service principal of the Rubrik connection app. It requests no'
    Write-Host '   permissions or roles. Run as an Application Administrator or Cloud Application Administrator:'
    Write-Host "     az login --tenant $tenantArg"
    Write-Host "     az ad sp create --id $appIdText"
    Write-Host '   Rerunning it fails harmlessly if the service principal is already there.'
    Write-Host ''

    $manual = $ready
    if ($ConfigureThreatDetection) {
        $manual = @()
        if ($ready.Count -eq 0) {
            Write-Host 'B. No environment in the report finished Setup; nothing to configure.'
            return
        }
        Write-Host "B. Turning on threat detection in $($ready.Count) environments (Allow the agent to respond)."
        Write-Warning ('This uses the calls the Power Platform admin center makes on Save. Microsoft does not document ' +
            'or support them for external use, and they can change without notice. Copilot Studio''s own check of the ' +
            'app and webhook is not run; the script checks the service principal and that the webhook answers instead. ' +
            'Each environment is read back afterwards; anything not confirmed is listed for the admin center.')
        Write-Host '   Part A must be done first; the script stops if the service principal is missing.'
        $dryRun = [bool] $WhatIfPreference
        if (-not $dryRun -and -not $Force) {
            if (-not (Read-RacConfirmation "Turn on threat detection in $($ready.Count) environments?")) {
                Write-Host 'Stopped; nothing was changed.'
                return
            }
        }
        $tenant = Connect-RacService -Tenant $TenantId -DeviceCode:$UseDeviceCode
        if ($TenantId -and $tenant -ne $parsedTenantId.ToString()) { Write-Warning "Signed in to tenant $tenant, not $TenantId." }
        $bapToken = Get-RacAzToken -Resource $script:Cloud.BapResource
        # Copilot Studio's own check (run by the admin center before Save) needs a delegated permission the Azure
        # sign-in lacks, so check here what it most often catches, before anything changes.
        $sp = @((Invoke-RacGraph -Method Get -Path "/v1.0/servicePrincipals?`$select=id&`$filter=appId eq '$appIdText'").value)
        if ($sp.Count -eq 0) {
            Write-Host "Stopped; nothing was changed. App $appIdText has no service principal in this tenant: do part A first."
            return
        }
        $webhookProblem = Test-RacWebhookEndpoint -Endpoint $WebhookUrl
        if ($webhookProblem) {
            Write-Host "Stopped; nothing was changed. $webhookProblem"
            return
        }

        $functions = @{}
        foreach ($name in 'ConvertFrom-RacErrorBody', 'Invoke-RacRequest', 'Get-RacEnvironmentApiHost',
            'Get-RacThreatDetectionSetting', 'Test-RacThreatDetectionMatch', 'Invoke-RacThreatDetectionSetup') {
            $functions[$name] = (Get-Item "function:$name").ScriptBlock.ToString()
        }
        $common = @{
            BapToken          = $bapToken
            AppId             = $appIdText
            Endpoint          = $WebhookUrl
            BapEnvironmentUri = $script:Cloud.BapEnvironment
            DryRun            = $dryRun
        }
        $parallel = [math]::Min($ThrottleLimit, $script:MaxThreatDetectionParallel)
        $rows = @($ready | ForEach-Object -ThrottleLimit $parallel -Parallel {
                $ErrorActionPreference = 'Stop'
                $functionSources = $using:functions
                foreach ($name in $functionSources.Keys) {
                    Set-Item -Path "function:$name" -Value ([scriptblock]::Create($functionSources[$name]))
                }
                $tdParams = $using:common
                $result = Invoke-RacThreatDetectionSetup -Environment $_ @tdParams
                Write-Host ("  {0,-40} {1}" -f $_.DisplayName, $result.ThreatDetection)
                $result
            })

        $dir = if ($ReportDirectory) { $ReportDirectory } else { (Get-Location).Path }
        $csv = Join-Path $dir "rac-toolblocking-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
        $rows | Sort-Object ThreatDetection, DisplayName | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding utf8 -WhatIf:$false
        Write-Host ''
        $rows | Group-Object ThreatDetection | Sort-Object Name | ForEach-Object { Write-Host ("  {0,-24} {1}" -f $_.Name, $_.Count) }
        Write-Host "Report: $csv"
        $done = @('already', 'configured', 'saved', 'would_configure')
        $manual = @($rows | Where-Object { $_.ThreatDetection -notin $done })
        if ($manual.Count -eq 0) { return }
        Write-Host ''
        Write-Host "Set these $($manual.Count) up in the admin center (see Detail in the report for why):"
    } else {
        Write-Host 'B. In every environment, turn on threat detection in the admin center (or rerun with -ConfigureThreatDetection):'
    }

    Write-Host '  1. Power Platform admin center > Security > Threat detection > Additional threat detection.'
    Write-Host '  2. Select the environment, then Set up.'
    Write-Host '  3. Select "Allow Copilot Studio to share data with a threat detection provider".'
    Write-Host "  4. Azure Entra App ID: $appIdText"
    Write-Host "  5. Endpoint link: $WebhookUrl"
    Write-Host '  6. Set error behavior: Allow the agent to respond.'
    Write-Host '  7. Save. Repeat for every environment below.'
    if ($manual.Count -gt 0) {
        Write-Host ''
        if (-not $ConfigureThreatDetection) { Write-Host "$($manual.Count) environments finished Setup:" }
        $manual | ForEach-Object { Write-Host ("  [ ] {0,-40} {1}" -f $_.DisplayName, $_.EnvironmentId) }
    }
}

# Run only when executed, not when dot-sourced (the tests dot-source this file to reach the helpers).
if ($MyInvocation.InvocationName -ne '.') {
    if (-not $Phase) { throw 'Specify -Phase Setup or -Phase ToolBlocking. Run Get-Help ./Initialize-RubrikAgentCloud.ps1 -Full for details.' }
    switch ($Phase) {
        'Setup' { Invoke-RacSetup -WhatIf:$WhatIfPreference }
        'ToolBlocking' { Invoke-RacToolBlocking -WhatIf:$WhatIfPreference }
    }
}
