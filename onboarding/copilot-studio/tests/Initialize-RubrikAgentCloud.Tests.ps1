#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
# Unit tests for the pure helpers in Initialize-RubrikAgentCloud.ps1. No network.
#   Invoke-Pester ./tests

BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'Initialize-RubrikAgentCloud.ps1')
}

Describe 'Get-RacSolutionAction' {
    It 'returns <Expected> for <Name>' -ForEach @(
        @{ Name = 'not installed'; Installed = $null; Expected = 'import' }
        @{ Name = 'older managed'; Installed = [pscustomobject]@{ version = '1.0.0.0'; ismanaged = $true }; Expected = 'upgrade' }
        @{ Name = 'same managed'; Installed = [pscustomobject]@{ version = '1.0.1.0'; ismanaged = $true }; Expected = 'present' }
        @{ Name = 'newer managed'; Installed = [pscustomobject]@{ version = '1.2.0.0'; ismanaged = $true }; Expected = 'present' }
        @{ Name = 'unmanaged copy'; Installed = [pscustomobject]@{ version = '1.0.0.0'; ismanaged = $false }; Expected = 'conflict' }
        @{ Name = 'numeric not string compare'; Installed = [pscustomobject]@{ version = '1.0.9.0'; ismanaged = $true }; Expected = 'upgrade' }
    ) {
        $bundled = if ($Name -eq 'numeric not string compare') { '1.0.10.0' } else { '1.0.1.0' }
        Get-RacSolutionAction -Installed $Installed -BundledVersion $bundled | Should -Be $Expected
    }
}

Describe 'Get-RacFailureStatus' {
    It 'maps <Code> / <Runtime> to <Expected>' -ForEach @(
        @{ Code = '0x80040225'; Runtime = ''; Expected = 'app_user_disabled' }
        @{ Code = '0x80042f09'; Runtime = ''; Expected = 'app_role_missing' }
        @{ Code = '0x80040220'; Runtime = ''; Expected = 'app_role_missing' }
        @{ Code = ''; Runtime = 'AdminMode'; Expected = 'environment_admin_mode' }
        @{ Code = '0x80040220'; Runtime = 'AdminMode'; Expected = 'app_role_missing' }
        @{ Code = ''; Runtime = 'Enabled'; Expected = 'error' }
    ) {
        Get-RacFailureStatus -DataverseCode $Code -RuntimeState $Runtime | Should -Be $Expected
    }

    It 'maps HTTP 401 to token_expired whatever the Dataverse code' {
        Get-RacFailureStatus -DataverseCode '' -RuntimeState 'Enabled' -HttpStatus 401 | Should -Be 'token_expired'
        Get-RacFailureStatus -DataverseCode '0x80040220' -RuntimeState 'Enabled' -HttpStatus 403 | Should -Be 'app_role_missing'
    }

    It 'maps <Code> on the admin''s own call to <Expected>' -ForEach @(
        @{ Code = '0x80042f09'; Expected = 'admin_role_missing' }
        @{ Code = '0x80040220'; Expected = 'admin_role_missing' }
        @{ Code = '0x80040225'; Expected = 'admin_user_disabled' }
    ) {
        Get-RacFailureStatus -DataverseCode $Code -RuntimeState 'Enabled' -HttpStatus 403 -Caller Admin | Should -Be $Expected
    }

    It 'keeps the other mappings for the admin''s own calls' {
        Get-RacFailureStatus -DataverseCode '' -RuntimeState 'Enabled' -HttpStatus 401 -Caller Admin | Should -Be 'token_expired'
        Get-RacFailureStatus -DataverseCode '' -RuntimeState 'AdminMode' -Caller Admin | Should -Be 'environment_admin_mode'
        Get-RacFailureStatus -DataverseCode '' -RuntimeState 'Enabled' -Caller Admin | Should -Be 'error'
    }
}

Describe 'Add-RacFixToDetail' {
    It 'appends the fix after the cause, with the app ID' {
        $row = [pscustomobject]@{ Status = 'app_user_disabled'; Detail = "The app's application user exists but is disabled." }
        (Add-RacFixToDetail -Row $row -Fixes $script:StatusFixes -AppId 'abc').Detail |
            Should -Be "The app's application user exists but is disabled. To fix: In the Power Platform admin center, open Environments > this environment > Settings > Users + permissions > Application users, select the app and choose Activate, then rerun Setup with -AppId abc."
    }

    It 'ends the cause with a full stop' {
        $row = [pscustomobject]@{ Status = 'app_role_missing'; Detail = 'The app cannot read bots: 0x80042f09 denied' }
        (Add-RacFixToDetail -Row $row -Fixes $script:StatusFixes -AppId 'abc').Detail |
            Should -BeLike 'The app cannot read bots: 0x80042f09 denied. To fix: *'
    }

    It 'says to run Setup without -WhatIf when there is no app yet' {
        $row = [pscustomobject]@{ Status = 'not_ready'; Detail = 'The environment is still being provisioned.' }
        $d = (Add-RacFixToDetail -Row $row -Fixes $script:StatusFixes -AppId '').Detail
        $d | Should -BeLike '*then rerun Setup without -WhatIf.'
        $d | Should -Not -BeLike '*-AppId*'
    }

    It 'adds the fix to every row that needs it, in Add-RacFixToRows' {
        $rows = @(
            [pscustomobject]@{ Status = 'ok'; Detail = '' }
            [pscustomobject]@{ Status = 'app_user_disabled'; Detail = "The app's application user exists but is disabled." }
            [pscustomobject]@{ Status = 'not_ready'; Detail = 'The environment is still being provisioned.' }
        )
        $out = Add-RacFixToRows -Rows $rows -Fixes $script:StatusFixes -AppId 'abc'
        $out.Count | Should -Be 3
        $out[0].Detail | Should -Be ''
        $out[1].Detail | Should -BeLike '*To fix: *-AppId abc.'
        $out[2].Detail | Should -BeLike '*To fix: *-AppId abc.'
    }

    It 'is called by Setup before the report is written, so no report loses its fixes' {
        $setup = (Get-Command Invoke-RacSetup).ScriptBlock.ToString()
        $call = $setup.IndexOf('Add-RacFixToRows -Rows $rows')
        $call | Should -BeGreaterThan 0 -Because 'Invoke-RacSetup must add the fixes'
        $call | Should -BeLessThan $setup.IndexOf('Export-Csv') -Because 'the fixes must be added before the CSV is written'
    }

    It 'words every fix as "Setup with -AppId {0}", so the no-app wording can replace it' {
        foreach ($status in $script:StatusFixes.Keys) {
            $script:StatusFixes[$status] | Should -BeLike '*Setup with -AppId {0}*' -Because "the $status fix must name the rerun"
        }
    }

    It 'leaves <Status> unchanged' -ForEach @(
        @{ Status = 'ok' }
        @{ Status = 'duplicate_role_name' }
        @{ Status = 'no_dataverse' }
        @{ Status = 'dry_run' }
    ) {
        $row = [pscustomobject]@{ Status = $Status; Detail = 'as is' }
        (Add-RacFixToDetail -Row $row -Fixes $script:StatusFixes -AppId 'abc').Detail | Should -Be 'as is'
    }

    It 'has a fix for every status that needs action, and the README lists every status' {
        $needAction = 'not_ready', 'import_failed', 'role_not_installed', 'environment_admin_mode', 'admin_role_missing',
            'admin_user_disabled', 'app_role_missing', 'app_user_disabled', 'token_expired', 'error'
        @($script:StatusFixes.Keys) | Sort-Object | Should -Be ($needAction | Sort-Object)
        $readme = Get-Content -Raw (Join-Path $PSScriptRoot '..' 'README.md')
        foreach ($s in $needAction + 'ok', 'duplicate_role_name', 'no_dataverse', 'dry_run') {
            # Contains, not -BeLike: a backtick is the escape character in a wildcard pattern.
            $readme.Contains("| ``$s`` |") | Should -BeTrue -Because "README's status table should list $s"
        }
    }
}

Describe 'Get-RacExistingAppHandoff' {
    BeforeAll {
        $script:handoffParams = @{
            AppId         = '00000000-0000-0000-0000-000000000001'
            AppName       = 'Rubrik Agent Cloud'
            TenantId      = '00000000-0000-0000-0000-000000000000'
            ReportPath    = './rac-onboarding-20261111-120000.csv'
            ReadyStatuses = $script:ReadyStatuses
        }
    }

    It 'counts the newly set up environments that are ready and names the app, tenant and report' {
        $rows = @(
            [pscustomobject]@{ Status = 'ok'; AppUser = 'created' }
            [pscustomobject]@{ Status = 'duplicate_role_name'; AppUser = 'created' }
            [pscustomobject]@{ Status = 'ok'; AppUser = 'present' }
            [pscustomobject]@{ Status = 'no_dataverse'; AppUser = '' }
        )
        $lines = @(Get-RacExistingAppHandoff -Rows $rows @handoffParams)
        $lines.Count | Should -Be 4
        $lines[0] | Should -Be "2 environments were newly set up for app 'Rubrik Agent Cloud' (00000000-0000-0000-0000-000000000001)."
        $lines[1] | Should -BeLike '*tenant ID 00000000-0000-0000-0000-000000000000, client ID 00000000-0000-0000-0000-000000000001 *'
        $lines[2] | Should -BeLike '*within an hour*choose Edit.'
        $lines[3] | Should -Be '- If tool blocking is on, run the ToolBlocking phase for them with -ReportPath ./rac-onboarding-20261111-120000.csv.'
    }

    It 'returns nothing when every environment was already set up' {
        $rows = @(
            [pscustomobject]@{ Status = 'ok'; AppUser = 'present' }
            [pscustomobject]@{ Status = 'duplicate_role_name'; AppUser = 'present' }
        )
        @(Get-RacExistingAppHandoff -Rows $rows @handoffParams).Count | Should -Be 0
    }

    It 'does not count newly set up environments that are not ready' {
        $rows = @(
            [pscustomobject]@{ Status = 'ok'; AppUser = 'created' }
            [pscustomobject]@{ Status = 'app_role_missing'; AppUser = 'created' }
            [pscustomobject]@{ Status = 'error'; AppUser = 'created' }
        )
        @(Get-RacExistingAppHandoff -Rows $rows @handoffParams)[0] | Should -BeLike '1 environment was newly set up *'
        @(Get-RacExistingAppHandoff -Rows $rows[1..2] @handoffParams).Count | Should -Be 0
    }
}

Describe 'ConvertTo-RacGuid' {
    It 'returns the canonical form' {
        ConvertTo-RacGuid -Name AppId -Value '{6F9619FF-8B86-D011-B42D-00C04FC964FF}' | Should -Be '6f9619ff-8b86-d011-b42d-00c04fc964ff'
    }

    It 'names the parameter and leaves the value out of the error' {
        { ConvertTo-RacGuid -Name AppId -Value 'abc~SecretLookingValue' } | Should -Throw -ExpectedMessage '-AppId must be a GUID*'
        try { ConvertTo-RacGuid -Name AppId -Value 'abc~SecretLookingValue' } catch { $_.Exception.Message | Should -Not -BeLike '*SecretLookingValue*' }
    }

    It 'rejects an empty value' {
        { ConvertTo-RacGuid -Name TenantId -Value '' } | Should -Throw -ExpectedMessage '-TenantId must be a GUID*'
    }
}

Describe 'ConvertFrom-RacErrorBody' {
    It 'reads <Name>' -ForEach @(
        @{ Name = 'a Dataverse/Graph nested error'; Body = '{"error":{"code":"0x80040220","message":"no privilege"}}'; Code = '0x80040220'; Message = 'no privilege' }
        @{ Name = 'a top-level error'; Body = '{"code":"AccessDenied","message":"denied"}'; Code = 'AccessDenied'; Message = 'denied' }
        @{ Name = 'plain text'; Body = 'Bad Gateway'; Code = ''; Message = 'Bad Gateway' }
        @{ Name = 'a JSON body without code'; Body = '{"foo":1}'; Code = ''; Message = '{"foo":1}' }
        @{ Name = 'a JSON array'; Body = '[1,2]'; Code = ''; Message = '[1,2]' }
        @{ Name = 'a bare JSON string (Resource Query Service 403)'; Body = "`n`"App-only callers are not authorized to use Resource Query Service.`""; Code = ''; Message = 'App-only callers are not authorized to use Resource Query Service.' }
        @{ Name = 'no body'; Body = $null; Code = ''; Message = 'fallback' }
    ) {
        $r = ConvertFrom-RacErrorBody -Body $Body -Fallback 'fallback'
        $r.Code | Should -Be $Code
        $r.Message | Should -Be $Message
    }
}

Describe 'ConvertTo-RacEnvironment' {
    It 'flattens an admin API environment' {
        $raw = [pscustomobject]@{
            name       = 'env-1'
            properties = [pscustomobject]@{
                displayName               = 'Sales'
                environmentSku            = 'Sandbox'
                provisioningState         = 'Succeeded'
                states                    = [pscustomobject]@{ runtime = [pscustomobject]@{ id = 'AdminMode' } }
                linkedEnvironmentMetadata = [pscustomobject]@{ instanceUrl = 'https://org1.crm.dynamics.com/' }
            }
        }
        $e = ConvertTo-RacEnvironment -Raw $raw
        $e.EnvironmentId | Should -Be 'env-1'
        $e.DisplayName | Should -Be 'Sales'
        $e.InstanceUrl | Should -Be 'https://org1.crm.dynamics.com'
        $e.RuntimeState | Should -Be 'AdminMode'
    }

    It 'leaves InstanceUrl empty for an environment without Dataverse' {
        $raw = [pscustomobject]@{ name = 'env-2'; properties = [pscustomobject]@{ displayName = 'Teams' } }
        (ConvertTo-RacEnvironment -Raw $raw).InstanceUrl | Should -Be ''
    }
}

Describe 'Invoke-RacEnvironmentSetup' {
    # Drives the per-environment flow against a fake Dataverse: each test sets up what the environment holds and
    # checks the status and the writes the script makes.
    BeforeAll {
        $script:roleId = 'd33916b0-e1ba-455c-a7ca-0d7c5f7d98f7'
        $script:appId = '11111111-1111-1111-1111-111111111111'
        $script:baseParams = @{
            Environment        = [pscustomobject]@{ EnvironmentId = 'e1'; DisplayName = 'Env 1'; InstanceUrl = 'https://org.crm.dynamics.com'; RuntimeState = 'Enabled' }
            DataverseToken     = 'admin-token'
            AppId              = $script:appId
            TenantId           = '99999999-0000-4000-8000-000000000000'
            Secret             = $null
            SolutionBase64     = 'UEs='
            SolutionVersion    = '1.0.1.0'
            SolutionUniqueName = 'RubrikAgentCloudReader'
            RoleId             = $script:roleId
            RoleName           = 'Rubrik Agent Cloud Reader (Managed)'
            ManualRoleName     = 'Rubrik Agent Cloud Reader'
            VerifyTables       = [ordered]@{ bots = 'botid' }
            Authority          = 'https://login.microsoftonline.com'
            DryRun             = $false
        }

        function New-DataverseError([string] $code) {
            $ex = [System.Exception]::new("HTTP 403 $code")
            $ex.Data['HttpStatus'] = 403
            $ex.Data['Code'] = $code
            $ex.Data['Message'] = 'denied'
            $ex
        }

        # State of the fake environment, reset per test.
        function Reset-Fake {
            $script:fake = @{
                Solution  = $null      # $null or @{ version; ismanaged }
                Roles     = @()        # role IDs with the role's name in the root business unit
                User      = $null      # $null or @{ systemuserid; isdisabled }
                Assigned  = $false
                ReadError = $null      # Dataverse code returned when the app reads a table
                AdminError = $null     # Dataverse code returned when the admin lists solutions
                AssignError = $null    # Dataverse code returned when the admin assigns the role to the app user
                ImportFails = $false   # the solution import ends in failure with no message
                Expired   = $false     # the admin's token is rejected with HTTP 401
                Writes    = [System.Collections.Generic.List[string]]::new()
            }
        }

        Mock Start-Sleep {}
        Mock Get-RacAppToken { 'app-token' }
        Mock Invoke-RacRequest {
            $f = $script:fake
            switch -Regex ($Uri) {
                '/solutions\?' {
                    if ($f.Expired) {
                        $ex = [System.Exception]::new('HTTP 401'); $ex.Data['HttpStatus'] = 401; $ex.Data['Code'] = ''; $ex.Data['Message'] = ''
                        throw $ex
                    }
                    if ($f.AdminError) { throw (New-DataverseError $f.AdminError) }
                    return @{ value = @($f.Solution | Where-Object { $_ }) }
                }
                '/(ImportSolutionAsync|StageAndUpgradeAsync)$' {
                    $f.Writes.Add($Matches[1])
                    $f.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
                    if ($f.Roles -notcontains $script:roleId) { $f.Roles += $script:roleId }
                    return @{ AsyncOperationId = 'op1' }
                }
                '/asyncoperations\(' {
                    if ($f.ImportFails) { return @{ statecode = 3; statuscode = 31; message = ''; friendlymessage = '' } }
                    return @{ statecode = 3; statuscode = 30 }
                }
                '/businessunits\?' { return @{ value = @(@{ businessunitid = 'bu1' }) } }
                '/roles\?' { return @{ value = @($f.Roles | ForEach-Object { @{ roleid = $_ } }) } }
                'systemuserroles_association/\$ref$' {
                    if ($f.AssignError) { throw (New-DataverseError $f.AssignError) }
                    $f.Writes.Add('assign'); $f.Assigned = $true; return $null
                }
                'systemuserroles_association\?' { return @{ value = @(if ($f.Assigned) { @{ roleid = $script:roleId } }) } }
                '/systemusers\?\$select=systemuserid,isdisabled&\$filter' { return @{ value = @($f.User | Where-Object { $_ }) } }
                '/systemusers\?\$select=systemuserid,isdisabled$' {
                    $f.Writes.Add('create-user')
                    $f.User = @{ systemuserid = 'u1'; isdisabled = $false }
                    return $f.User
                }
                '/bots\?' {
                    if ($f.ReadError) { throw (New-DataverseError $f.ReadError) }
                    return @{ value = @() }
                }
                default { throw "unexpected request $Method $Uri" }
            }
        }
    }

    BeforeEach { Reset-Fake }

    It 'sets up a fresh environment: import, create user, assign role' {
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'ok'
        $script:fake.Writes | Should -Be @('ImportSolutionAsync', 'create-user', 'assign')
        $r.AppUser | Should -Be 'created'
        $r.RoleAssignment | Should -Be 'assigned'
    }

    It 'makes no writes on a rerun when everything is in place' {
        $script:fake.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
        $script:fake.Roles = @($roleId)
        $script:fake.User = @{ systemuserid = 'u1'; isdisabled = $false }
        $script:fake.Assigned = $true
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'ok'
        $script:fake.Writes.Count | Should -Be 0
    }

    It 'upgrades an older solution without touching the role assignment' {
        $script:fake.Solution = @{ version = '1.0.0.0'; ismanaged = $true }
        $script:fake.Roles = @($roleId)
        $script:fake.User = @{ systemuserid = 'u1'; isdisabled = $false }
        $script:fake.Assigned = $true
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'ok'
        $script:fake.Writes | Should -Be @('StageAndUpgradeAsync')
    }

    It 'names the import job when a failed import comes back with no message' {
        $script:fake.ImportFails = $true
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'import_failed'
        $r.Detail | Should -Be 'The solution import failed (async operation op1, status 31).'
    }

    It 'stops on an unmanaged solution with the same name' {
        $script:fake.Solution = @{ version = '1.0.0.0'; ismanaged = $false }
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'import_failed'
        $script:fake.Writes.Count | Should -Be 0
    }

    It 'reports a disabled app user without enabling it' {
        $script:fake.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
        $script:fake.Roles = @($roleId)
        $script:fake.User = @{ systemuserid = 'u1'; isdisabled = $true }
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'app_user_disabled'
        $script:fake.Writes.Count | Should -Be 0
    }

    It 'flags a hand-made role from the manual setup' {
        $script:fake.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
        $script:fake.Roles = @($roleId, 'other-role')
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'duplicate_role_name'
    }

    It 'classifies a failed access check with Dataverse code <Code> as <Expected>' -ForEach @(
        @{ Code = '0x80040220'; Runtime = 'Enabled'; Expected = 'app_role_missing' }
        @{ Code = '0x80040225'; Runtime = 'Enabled'; Expected = 'app_user_disabled' }
        @{ Code = '0x80040216'; Runtime = 'AdminMode'; Expected = 'environment_admin_mode' }
    ) {
        $script:fake.ReadError = $Code
        $p = $baseParams.Clone()
        $p.Secret = ConvertTo-SecureString 'x' -AsPlainText -Force
        $p.Environment = [pscustomobject]@{ EnvironmentId = 'e1'; DisplayName = 'Env 1'; InstanceUrl = 'https://org.crm.dynamics.com'; RuntimeState = $Runtime }
        $p.AccessCheckSeconds = 0
        (Invoke-RacEnvironmentSetup @p).Status | Should -Be $Expected
    }

    It 'reports token_expired when the admin token is rejected' {
        $script:fake.Expired = $true
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'token_expired'
        $r.Detail | Should -BeLike '*HTTP 401*'
        $script:fake.Writes.Count | Should -Be 0
    }

    It 'reports <Expected> when the admin''s own call fails with <Code>' -ForEach @(
        @{ Code = '0x80042f09'; Expected = 'admin_role_missing'; Hint = '*System Administrator role*' }
        @{ Code = '0x80040220'; Expected = 'admin_role_missing'; Hint = '*System Administrator role*' }
        @{ Code = '0x80040225'; Expected = 'admin_user_disabled'; Hint = '*security group*' }
    ) {
        $script:fake.AdminError = $Code
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be $Expected
        $r.Detail | Should -BeLike $Hint
        $r.Detail | Should -BeLike "*Dataverse said: $Code denied*"
        # Only Dataverse's code and message, not the failed request line.
        $r.Detail | Should -Not -BeLike '*HTTP 403*'
        $script:fake.Writes.Count | Should -Be 0
    }

    It 'does not blame the admin''s account for a disabled user while assigning the app user''s role' {
        $script:fake.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
        $script:fake.Roles = @($roleId)
        $script:fake.User = @{ systemuserid = 'u1'; isdisabled = $false }
        $script:fake.AssignError = '0x80040225'
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'error'
        $r.Detail | Should -BeLike "*assign the role to the app's application user*your signed-in account or the app's application user*0x80040225*"
    }

    It 'still reports admin_role_missing for a privilege error while assigning the role' {
        $script:fake.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
        $script:fake.Roles = @($roleId)
        $script:fake.User = @{ systemuserid = 'u1'; isdisabled = $false }
        $script:fake.AssignError = '0x80040220'
        (Invoke-RacEnvironmentSetup @baseParams).Status | Should -Be 'admin_role_missing'
    }

    It 'says the app, not the admin, failed the access check' {
        $script:fake.ReadError = '0x80042f09'
        $p = $baseParams.Clone()
        $p.Secret = ConvertTo-SecureString 'x' -AsPlainText -Force
        $p.AccessCheckSeconds = 0
        $r = Invoke-RacEnvironmentSetup @p
        $r.Status | Should -Be 'app_role_missing'
        $r.Detail | Should -BeLike '*the app cannot read bots*'
    }

    It 'reports role_not_installed when the role is absent after the solution is in place' {
        $script:fake.Solution = @{ version = '1.0.1.0'; ismanaged = $true }
        $r = Invoke-RacEnvironmentSetup @baseParams
        $r.Status | Should -Be 'role_not_installed'
        $r.Detail | Should -BeLike "*won't fix this*"
        $script:fake.Writes.Count | Should -Be 0
    }

    It 'writes nothing in a dry run' {
        $p = $baseParams.Clone()
        $p.DryRun = $true
        $r = Invoke-RacEnvironmentSetup @p
        $r.Status | Should -Be 'dry_run'
        $script:fake.Writes.Count | Should -Be 0
    }
}

Describe 'Select-RacEnvironment' {
    BeforeAll {
        function New-Env([string] $id, [string] $name, [string] $url) {
            [pscustomobject]@{ EnvironmentId = $id; DisplayName = $name; InstanceUrl = $url; ProvisioningState = 'Succeeded'; RuntimeState = '' }
        }
        $script:envs = @(
            New-Env 'a' 'Alpha' 'https://a.crm.dynamics.com'
            New-Env 'b' 'Beta' 'https://b.crm.dynamics.com'
            New-Env 'c' 'Gamma' ''
        )
    }

    It 'selects every environment with Dataverse for All' {
        $s = Select-RacEnvironment -All $envs
        $s.Selected.EnvironmentId | Should -Be @('a', 'b')
        $s.NoDataverse.EnvironmentId | Should -Be @('c')
    }

    It 'matches by ID or display name, case-insensitively' {
        $s = Select-RacEnvironment -All $envs -Include 'A', 'beta'
        $s.Selected.EnvironmentId | Should -Be @('a', 'b')
    }

    It 'splits a comma list passed as one string, as bash and zsh do' {
        $s = Select-RacEnvironment -All $envs -Include 'Alpha, b' -Exclude 'b,'
        @($s.Selected.EnvironmentId) | Should -Be @('a')
        $s.Unknown.Count | Should -Be 0
    }

    It 'applies exclusions' {
        $s = Select-RacEnvironment -All $envs -Exclude 'Alpha'
        @($s.Selected.EnvironmentId) | Should -Be @('b')
    }

    It 'reports names that match nothing' {
        $s = Select-RacEnvironment -All $envs -Include 'a', 'zzz' -Exclude 'yyy'
        $s.Unknown | Should -Be @('zzz', 'yyy')
    }

    It 'fails fast above the per-connection limit' {
        { Select-RacEnvironment -All $envs -Max 1 } | Should -Throw '*at most 1*'
    }

    It 'allows exactly the limit' {
        (Select-RacEnvironment -All $envs -Max 2).Selected.Count | Should -Be 2
    }

    It 'refuses a display name shared by several environments, in <Which>, and lists their IDs' -ForEach @(
        @{ Which = 'Include'; Params = @{ Include = @('Dev') } }
        @{ Which = 'Exclude'; Params = @{ Exclude = @('dev') } }
    ) {
        $dupes = @($envs) + @(
            [pscustomobject]@{ EnvironmentId = 'd1'; DisplayName = 'Dev'; InstanceUrl = 'https://d1.crm.dynamics.com'; Sku = 'Sandbox' }
            [pscustomobject]@{ EnvironmentId = 'd2'; DisplayName = 'Dev'; InstanceUrl = 'https://d2.crm.dynamics.com'; Sku = 'Developer' }
        )
        $err = $null
        try { Select-RacEnvironment -All $dupes @Params } catch { $err = $_.Exception.Message }
        $err | Should -BeLike "*matches 2 environments; use the ID instead*"
        $err | Should -BeLike '*d1*Sandbox*'
        $err | Should -BeLike '*d2*Developer*'
    }

    It 'accepts the ID of an environment whose name is shared' {
        $dupes = @($envs) + @(
            [pscustomobject]@{ EnvironmentId = 'd1'; DisplayName = 'Dev'; InstanceUrl = 'https://d1.crm.dynamics.com' }
            [pscustomobject]@{ EnvironmentId = 'd2'; DisplayName = 'Dev'; InstanceUrl = 'https://d2.crm.dynamics.com' }
        )
        @((Select-RacEnvironment -All $dupes -Include 'd2').Selected.EnvironmentId) | Should -Be @('d2')
    }
}

Describe 'Invoke-RacRequest' {
    It 'reports the HTTP status of a failed call when -Response is passed' {
        Mock Invoke-RestMethod {
            $message = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $message)
        }
        $captured = @{}
        $thrown = $null
        try {
            Invoke-RacRequest -Method Post -Uri 'https://example.invalid/x' -Token 't' -Body @{ a = 1 } -MaxAttempts 1 -Response $captured
        } catch { $thrown = $_.Exception }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Data['HttpStatus'] | Should -Be 403
        $thrown.Message | Should -Match 'HTTP 403'
    }
}

Describe 'Get-RacEnvironmentApiHost' {
    It 'builds the environment API host from the environment ID' {
        Get-RacEnvironmentApiHost -EnvironmentId '12345678-9abc-def0-1234-56789abcdef0' |
            Should -Be '123456789abcdef0123456789abcde.f0.environment.api.powerplatform.com'
    }

    It 'lowercases and strips dashes from a default environment ID' {
        Get-RacEnvironmentApiHost -EnvironmentId 'Default-00000000-1111-2222-3333-444444444455' |
            Should -Be 'default000000001111222233334444444444.55.environment.api.powerplatform.com'
    }

    It 'rejects something that is not an environment ID' {
        { Get-RacEnvironmentApiHost -EnvironmentId 'a/b.c' } | Should -Throw
    }
}

Describe 'Test-RacThreatDetectionMatch' {
    BeforeAll {
        $script:wanted = Get-RacThreatDetectionSetting -AppId 'A1B2C3D4-0000-4000-8000-000000000001' -Endpoint 'https://h.example/a/b/v1/copilot_studio'
    }

    It 'matches the same settings, app ID in any case' {
        $current = [pscustomobject]@{ enableSecurityWebhook = $true; securityWebhookAppId = 'a1b2c3d4-0000-4000-8000-000000000001'; securityWebhookEndpoint = 'https://h.example/a/b/v1/copilot_studio'; securityWebhookIsFailClose = $false }
        Test-RacThreatDetectionMatch -Current $current -Wanted $script:wanted | Should -BeTrue
    }

    It 'does not match fail-closed, another endpoint, disabled, or missing settings' {
        $base = @{ enableSecurityWebhook = $true; securityWebhookAppId = 'a1b2c3d4-0000-4000-8000-000000000001'; securityWebhookEndpoint = 'https://h.example/a/b/v1/copilot_studio'; securityWebhookIsFailClose = $false }
        foreach ($change in @{ securityWebhookIsFailClose = $true }, @{ securityWebhookEndpoint = 'https://h.example/old/v1/copilot_studio' }, @{ enableSecurityWebhook = $false }) {
            $c = $base.Clone(); foreach ($k in $change.Keys) { $c[$k] = $change[$k] }
            Test-RacThreatDetectionMatch -Current ([pscustomobject] $c) -Wanted $script:wanted | Should -BeFalse
        }
        Test-RacThreatDetectionMatch -Current $null -Wanted $script:wanted | Should -BeFalse
        Test-RacThreatDetectionMatch -Current ([pscustomobject]@{ enableSecurityWebhook = $true }) -Wanted $script:wanted | Should -BeFalse
    }
}

Describe 'Test-RacWebhookEndpoint' {
    It 'accepts a live webhook (401 without a token) and posts to its validate route' {
        Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = 401 } }
        Test-RacWebhookEndpoint -Endpoint 'https://h.example/a/b/v1/copilot_studio' | Should -BeNullOrEmpty
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter { $Uri -eq 'https://h.example/a/b/v1/copilot_studio/validate' }
    }

    It 'reports <Name>' -ForEach @(
        @{ Name = 'a removed webhook'; Status = 404; Expected = '*404*' }
        @{ Name = 'an unexpected answer'; Status = 200; Expected = '*HTTP 200*' }
    ) {
        Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = $Status } }
        Test-RacWebhookEndpoint -Endpoint 'https://h.example/v1/copilot_studio' | Should -BeLike $Expected
    }

    It 'reports an unreachable host' {
        Mock Invoke-WebRequest { throw 'No such host is known.' }
        Test-RacWebhookEndpoint -Endpoint 'https://h.example/v1/copilot_studio' | Should -BeLike "*can't be reached*"
    }
}

Describe 'Invoke-RacThreatDetectionSetup' {
    # Drives the per-environment flow against a fake admin API and Copilot Studio check.
    BeforeAll {
        $script:tdParams = @{
            Environment          = [pscustomobject]@{ EnvironmentId = '12345678-9abc-def0-1234-56789abcdef0'; DisplayName = 'test-env' }
            BapToken             = 'bap'
            PowerPlatformToken   = 'pp'
            AppId                = 'a1b2c3d4-0000-4000-8000-000000000001'
            Endpoint             = 'https://h.example/account-1/connection-1/v1/copilot_studio'
            BapEnvironmentUri    = 'https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/{0}?api-version=2020-06-01'
            EnvironmentApiSuffix = 'environment.api.powerplatform.com'
            TestApiVersion       = '2022-03-01-preview'
            DryRun               = $false
        }

        function Reset-TdFake {
            $script:td = @{
                Settings      = $null    # what the environment holds
                ReturnOnRead  = $true    # whether a GET returns copilotSecurityWebhookSettings
                CheckValid    = $true
                CheckAsError  = $false   # return the failed check as an HTTP error instead of a 200
                SaveApplies   = $true
                PollsPending  = 1        # 202 polls before the operation completes
                Expired       = $false   # the save is rejected with HTTP 401
                Writes        = [System.Collections.Generic.List[string]]::new()
                CheckUri      = $null
            }
        }

        Mock Start-Sleep {}
        Mock Invoke-RacRequest {
            $f = $script:td
            if ($Uri -like '*/securityExtensibility/test*') {
                $f.CheckUri = $Uri
                if ($f.CheckValid) { return [pscustomobject]@{ isValid = $true } }
                $body = '{"isValid":false,"errorMessage":"AADSTS7002137: No matching federated identity record found"}'
                if ($f.CheckAsError) {
                    $ex = [System.Exception]::new('HTTP 400'); $ex.Data['HttpStatus'] = 400; $ex.Data['Code'] = ''; $ex.Data['Message'] = $body
                    throw $ex
                }
                return $body | ConvertFrom-Json
            }
            if ($Uri -like '*/lifecycleOperations/*') {
                if ($f.PollsPending -gt 0) {
                    $f.PollsPending--
                    if ($Response) { $Response.StatusCode = 202; $Response.Headers = @{ location = @('https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/lifecycleOperations/op1'); 'retry-after' = @('5') } }
                    return [pscustomobject]@{ state = [pscustomobject]@{ id = 'Running' } }
                }
                if ($Response) { $Response.StatusCode = 200; $Response.Headers = @{} }
                return [pscustomobject]@{ state = [pscustomobject]@{ id = 'Succeeded' } }
            }
            if ($Uri -like '*/scopes/admin/environments/*') {
                if ($Method -eq 'Patch') {
                    if ($f.Expired) {
                        $ex = [System.Exception]::new('HTTP 401'); $ex.Data['HttpStatus'] = 401; $ex.Data['Code'] = ''; $ex.Data['Message'] = ''
                        throw $ex
                    }
                    $f.Writes.Add('patch')
                    if ($f.SaveApplies) { $f.Settings = [pscustomobject] $Body.properties.copilotSecurityWebhookSettings }
                    if ($Response) { $Response.StatusCode = 202; $Response.Headers = @{ location = @('https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/lifecycleOperations/op1'); 'retry-after' = @('5') } }
                    return $null
                }
                $props = [pscustomobject]@{ displayName = 'test-env' }
                if ($f.ReturnOnRead -and $f.Settings) { $props | Add-Member copilotSecurityWebhookSettings $f.Settings }
                return [pscustomobject]@{ properties = $props }
            }
            throw "unexpected request $Method $Uri"
        }
    }

    BeforeEach { Reset-TdFake }

    It 'configures a fresh environment: check, save, poll, read back' {
        $r = Invoke-RacThreatDetectionSetup @tdParams
        $r.ThreatDetection | Should -Be 'configured'
        $script:td.Writes | Should -Be @('patch')
        $script:td.CheckUri | Should -BeLike 'https://123456789abcdef0123456789abcde.f0.environment.api.powerplatform.com/powervirtualagents/api/securityExtensibility/test?api-version=2022-03-01-preview'
        $script:td.Settings.securityWebhookIsFailClose | Should -BeFalse
    }

    It 'changes nothing when the settings already match' {
        $script:td.Settings = [pscustomobject](Get-RacThreatDetectionSetting -AppId $tdParams.AppId -Endpoint $tdParams.Endpoint)
        $r = Invoke-RacThreatDetectionSetup @tdParams
        $r.ThreatDetection | Should -Be 'already'
        $script:td.Writes.Count | Should -Be 0
        $script:td.CheckUri | Should -BeNullOrEmpty
    }

    It 'overwrites settings pointing at an old webhook' {
        $script:td.Settings = [pscustomobject](Get-RacThreatDetectionSetting -AppId $tdParams.AppId -Endpoint 'https://h.example/account-1/connection-0/v1/copilot_studio' -FailClose $true)
        (Invoke-RacThreatDetectionSetup @tdParams).ThreatDetection | Should -Be 'configured'
        $script:td.Settings.securityWebhookEndpoint | Should -Be $tdParams.Endpoint
    }

    It 'stops before saving when Copilot Studio rejects the app or endpoint (200 or error status)' {
        foreach ($asError in $false, $true) {
            Reset-TdFake
            $script:td.CheckValid = $false
            $script:td.CheckAsError = $asError
            $r = Invoke-RacThreatDetectionSetup @tdParams
            $r.ThreatDetection | Should -Be 'check_failed'
            $r.Detail | Should -BeLike '*AADSTS7002137*'
            $script:td.Writes.Count | Should -Be 0
        }
    }

    It 'skips the Copilot Studio check without a Power Platform token' {
        $p = $tdParams.Clone(); $p.Remove('PowerPlatformToken')
        (Invoke-RacThreatDetectionSetup @p).ThreatDetection | Should -Be 'configured'
        $script:td.CheckUri | Should -BeNullOrEmpty
        $script:td.Writes | Should -Be @('patch')
    }

    It 'changes nothing on a dry run without a Power Platform token' {
        $p = $tdParams.Clone(); $p.Remove('PowerPlatformToken'); $p.DryRun = $true
        (Invoke-RacThreatDetectionSetup @p).ThreatDetection | Should -Be 'would_configure'
        $script:td.CheckUri | Should -BeNullOrEmpty
        $script:td.Writes.Count | Should -Be 0
    }

    It 'only checks on a dry run' {
        $p = $tdParams.Clone(); $p.DryRun = $true
        (Invoke-RacThreatDetectionSetup @p).ThreatDetection | Should -Be 'would_configure'
        $script:td.Writes.Count | Should -Be 0
    }

    It 'reports token_expired with a rerun hint when the save is rejected with 401' {
        $script:td.Expired = $true
        $r = Invoke-RacThreatDetectionSetup @tdParams
        $r.ThreatDetection | Should -Be 'token_expired'
        $r.Detail | Should -BeLike '*Rerun ToolBlocking*'
    }

    It 'reports saved when the read does not return the settings' {
        $script:td.ReturnOnRead = $false
        $r = Invoke-RacThreatDetectionSetup @tdParams
        $r.ThreatDetection | Should -Be 'saved'
    }

    It 'reports failed when the save does not take effect' {
        $script:td.Settings = [pscustomobject](Get-RacThreatDetectionSetting -AppId $tdParams.AppId -Endpoint 'https://h.example/old/v1/copilot_studio')
        $script:td.SaveApplies = $false
        (Invoke-RacThreatDetectionSetup @tdParams).ThreatDetection | Should -Be 'failed'
    }

    It 'reports timed_out when the save keeps running' {
        $script:td.PollsPending = 1000
        $p = $tdParams.Clone(); $p.SaveTimeoutSeconds = 0
        (Invoke-RacThreatDetectionSetup @p).ThreatDetection | Should -Be 'timed_out'
    }
}
