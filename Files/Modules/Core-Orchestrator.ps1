<#
.SYNOPSIS
    Core Orchestrator for Snowmountainer Winget Enterprise Updater (PowerShell 5.1).

.DESCRIPTION
    Reads configuration from %ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Config\settings.json
    and policies from HKLM\SOFTWARE\Policies\Snowmountainer\WingetEnterpriseUpdater (registry policies
    take precedence over settings.json). Enforces RequiredPackages (including InstallerOverride,
    scope validation, and PostTasks on every run for packages that are installed or up to date),
    updates installed packages, synchronizes System scheduled task triggers, enforces System task
    cooldown, queues System notifications for later User display, and shows toast notifications in
    User context only when packages were installed, updated, or deferred due to running processes.
    Never writes data under C:\Program Files.

.PARAMETER OverrideScope
    Execution scope of this run ('System', 'SystemOrUnknown', 'User', 'Any'). Set by the scheduled
    tasks. Without it: 'System' for the SYSTEM account, otherwise 'User'.

.NOTES
    Only one instance per context runs at a time (exclusive lock file); a second start exits with 0.
    UpdateMode 'Disabled' stops the whole run: RequiredPackages, updates and PostTasks.
    Exit code: 0 = no failure, 1 = at least one package failed or the run was aborted.
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('System', 'SystemOrUnknown', 'User', 'Any')]
    [System.String]$OverrideScope
)

$ErrorActionPreference = 'Stop'

##================================================
## MARK: Paths & Initialization
##================================================

$AppVendor     = 'Snowmountainer'
$AppFolderName = 'WingetEnterpriseUpdater'

$ProgramDataRoot = Join-Path -Path $env:ProgramData -ChildPath "$AppVendor\$AppFolderName"
$ConfigPath      = Join-Path -Path $ProgramDataRoot -ChildPath 'Config\settings.json'
$PolicyRegPath   = "HKLM:\SOFTWARE\Policies\$AppVendor\$AppFolderName"
$IsSystemAccount = ([System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)
$UseUserLogRoot  = (-not $IsSystemAccount) -or ($OverrideScope -eq 'User')
$RunScope        = if ($OverrideScope) { $OverrideScope } elseif ($IsSystemAccount) { 'System' } else { 'User' }

$LogBaseRoot = if ($UseUserLogRoot) {
    Join-Path -Path $env:LocalAppData -ChildPath "$AppVendor\$AppFolderName"
}
else {
    $ProgramDataRoot
}

$LogDir                = Join-Path -Path $LogBaseRoot -ChildPath 'Logs'
$LockFilePath          = Join-Path -Path $LogBaseRoot -ChildPath 'orchestrator.lock'
$SystemLastRunFilePath = Join-Path -Path $ProgramDataRoot -ChildPath 'last-system-run.json'
$SystemNotifyDir       = Join-Path -Path $ProgramDataRoot -ChildPath 'Notifications'
$SystemNotifyQueuePath = Join-Path -Path $SystemNotifyDir -ChildPath 'pending-system.json'
$UserNotifyStatePath   = Join-Path -Path (Join-Path -Path $env:LocalAppData -ChildPath "$AppVendor\$AppFolderName") -ChildPath 'notification-state.json'

$SystemTaskName = 'Snowmountainer-WingetEnterpriseUpdater-System'
$UserTaskName   = 'Snowmountainer-WingetEnterpriseUpdater-User'
$ModulesRoot    = $PSScriptRoot
$WorkerScript   = Join-Path -Path $ModulesRoot -ChildPath 'Invoke-WinGetWorker.ps1'

# ProgramData folders are only created by SYSTEM: a user run must never become owner of them.
$requiredDirs = @($LogDir)
if ($IsSystemAccount) {
    $requiredDirs = @($ProgramDataRoot, (Split-Path -Path $ConfigPath -Parent), $LogDir)
}

foreach ($dir in $requiredDirs) {
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }
}

$LogFilePath = Join-Path -Path $LogDir -ChildPath ("Core-Orchestrator_{0}.log" -f (Get-Date -Format 'yyyyMMdd'))

function Write-OrchestratorLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [System.String]$Level = 'INFO'
    )

    $entry = '{0} [{1}] [PID:{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $PID, $Message
    Add-Content -LiteralPath $LogFilePath -Value $entry -Encoding UTF8
}

##================================================
## MARK: Instance Lock
##================================================

# The lock is an exclusively opened file. The operating system releases it when the process ends,
# however it ends: no stale locks and no PID reuse. The (empty) lock file itself is never deleted.
$script:LockStream = $null

function Enter-OrchestratorLock {
    [CmdletBinding()]
    [OutputType([System.Boolean])]
    param()

    try {
        $script:LockStream = [System.IO.File]::Open(
            $LockFilePath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None)
        return $true
    }
    catch {
        # PowerShell wraps exceptions of .NET method calls: look at the IOException inside.
        # 32 = ERROR_SHARING_VIOLATION, 33 = ERROR_LOCK_VIOLATION: another instance holds the lock
        $ioError = $_.Exception
        while ($null -ne $ioError.InnerException -and -not ($ioError -is [System.IO.IOException])) {
            $ioError = $ioError.InnerException
        }
        if (($ioError -is [System.IO.IOException]) -and (($ioError.HResult -band 0xFFFF) -in @(32, 33))) {
            return $false
        }
        throw
    }
}

function Exit-OrchestratorLock {
    [CmdletBinding()]
    param()

    if ($null -ne $script:LockStream) {
        try { $script:LockStream.Dispose() } catch { }
        $script:LockStream = $null
    }
}

##================================================
## MARK: Configuration & Policy Merge
##================================================

function Get-RegistryListItems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$SubKeyPath
    )

    if (-not (Test-Path -LiteralPath $SubKeyPath)) {
        return $null
    }

    $item = Get-Item -LiteralPath $SubKeyPath -ErrorAction SilentlyContinue
    if (-not $item) { return @() }

    $values = foreach ($valName in $item.GetValueNames()) {
        $val = $item.GetValue($valName)
        if (-not [string]::IsNullOrWhiteSpace([string]$val)) {
            [string]$val
        }
    }

    return @($values)
}

function Get-NormalizedTaskTime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.String]$RawTime,

        [Parameter(Mandatory = $false)]
        [System.String]$DefaultTime = '07:00'
    )

    if ([string]::IsNullOrWhiteSpace($RawTime)) {
        return $DefaultTime
    }

    $trimmed = $RawTime.Trim()
    $match = [regex]::Match($trimmed, '^([01]?\d|2[0-3]):([0-5]\d)$')
    if (-not $match.Success) {
        return $DefaultTime
    }

    $hour   = [int]$match.Groups[1].Value
    $minute = [int]$match.Groups[2].Value
    return ('{0:D2}:{1:D2}' -f $hour, $minute)
}

function Test-TrustedFileOwner {
    [CmdletBinding()]
    [OutputType([System.Boolean])]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Path
    )

    # SYSTEM and BUILTIN\Administrators (SIDs are independent of the OS language)
    $trustedSids = @('S-1-5-18', 'S-1-5-32-544')
    $ownerSid = (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    return ($trustedSids -contains $ownerSid)
}

function ConvertTo-ConfigBoolean {
    [CmdletBinding()]
    [OutputType([System.Boolean])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [AllowEmptyString()]
        [System.Object]$Value,

        # Returned for unusable values: callers pass the harmless choice
        [Parameter(Mandatory = $true)]
        [System.Boolean]$Fallback,

        [Parameter(Mandatory = $true)]
        [System.String]$Name
    )

    $text = ([string]$Value).Trim()
    if ($text -in @('true', '1')) {
        return $true
    }
    if ($text -in @('false', '0')) {
        return $false
    }

    Write-OrchestratorLog -Message "Invalid boolean '$text' for '$Name' (use true, false, 1 or 0) - using $Fallback." -Level 'WARN'
    return $Fallback
}

function Get-MergedConfiguration {
    [CmdletBinding()]
    param()

    # Defaults of all settings: the only place in the code that defines them. The default values of the
    # ADML presentations and settings.example.json mirror them - keep the three in sync.
    $config = [ordered]@{
        UpdateMode                  = 'AllExceptBlacklist'
        SkipIfProcessRunning        = $true
        LogRetentionDays            = 30
        SystemTaskTime              = '07:00'
        SystemTaskOnLogon           = $true
        SystemTaskLogonDelayMinutes = 10
        SystemTaskCooldownMinutes   = 120
        EnableUserNotifications     = $true
        NotifyOnDeferredProcesses   = $true
        Whitelist                   = @()
        Blacklist                   = @()
        RequiredPackages            = @()
        InstallerOverrides          = @{}
        ProcessMap                  = @{}
    }

    # 1. Load JSON configuration (fail closed: an existing but unusable file aborts the run)
    $hasJsonConfig = Test-Path -LiteralPath $ConfigPath
    if ($hasJsonConfig) {
        if (-not (Test-TrustedFileOwner -Path $ConfigPath)) {
            throw "Untrusted owner of '$ConfigPath' (expected SYSTEM or Administrators) - aborting run."
        }

        try {
            $jsonObj = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -eq $jsonObj -or $jsonObj.GetType().Name -ne 'PSCustomObject') {
                throw 'File is empty or does not contain a JSON object.'
            }
            if ($null -ne $jsonObj.UpdateMode)                  { $config.UpdateMode                  = [string]$jsonObj.UpdateMode }
            if ($null -ne $jsonObj.TargetScope) {
                Write-OrchestratorLog -Message "'TargetScope' in settings.json is no longer supported and ignored." -Level 'WARN'
            }
            if ($null -ne $jsonObj.SkipIfProcessRunning)        { $config.SkipIfProcessRunning = ConvertTo-ConfigBoolean -Value $jsonObj.SkipIfProcessRunning -Fallback $config.SkipIfProcessRunning -Name 'SkipIfProcessRunning' }
            if ($null -ne $jsonObj.LogRetentionDays)            { $config.LogRetentionDays            = [int]$jsonObj.LogRetentionDays }
            if ($null -ne $jsonObj.SystemTaskTime)              { $config.SystemTaskTime              = Get-NormalizedTaskTime -RawTime ([string]$jsonObj.SystemTaskTime) -DefaultTime $config.SystemTaskTime }
            if ($null -ne $jsonObj.SystemTaskOnLogon)           { $config.SystemTaskOnLogon = ConvertTo-ConfigBoolean -Value $jsonObj.SystemTaskOnLogon -Fallback $config.SystemTaskOnLogon -Name 'SystemTaskOnLogon' }
            if ($null -ne $jsonObj.SystemTaskLogonDelayMinutes) { $config.SystemTaskLogonDelayMinutes = [Math]::Max(0, [int]$jsonObj.SystemTaskLogonDelayMinutes) }
            if ($null -ne $jsonObj.SystemTaskCooldownMinutes)   { $config.SystemTaskCooldownMinutes   = [Math]::Max(0, [int]$jsonObj.SystemTaskCooldownMinutes) }
            if ($null -ne $jsonObj.EnableUserNotifications)     { $config.EnableUserNotifications = ConvertTo-ConfigBoolean -Value $jsonObj.EnableUserNotifications -Fallback $config.EnableUserNotifications -Name 'EnableUserNotifications' }
            if ($null -ne $jsonObj.NotifyOnDeferredProcesses)   { $config.NotifyOnDeferredProcesses = ConvertTo-ConfigBoolean -Value $jsonObj.NotifyOnDeferredProcesses -Fallback $config.NotifyOnDeferredProcesses -Name 'NotifyOnDeferredProcesses' }
            if ($null -ne $jsonObj.Whitelist)                   { $config.Whitelist                   = @($jsonObj.Whitelist | ForEach-Object { [string]$_ }) }
            if ($null -ne $jsonObj.Blacklist)                   { $config.Blacklist                   = @($jsonObj.Blacklist | ForEach-Object { [string]$_ }) }

            if ($null -ne $jsonObj.InstallerOverrides) {
                $ovrMap = @{}
                foreach ($prop in $jsonObj.InstallerOverrides.PSObject.Properties) {
                    if (-not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
                        $ovrMap[$prop.Name] = [string]$prop.Value
                    }
                }
                $config.InstallerOverrides = $ovrMap
            }

            if ($null -ne $jsonObj.RequiredPackages) {
                $normalizedReq = foreach ($entry in @($jsonObj.RequiredPackages)) {
                    if ($entry -is [string]) {
                        $pkgId = [string]$entry
                        $fallbackOvr = if ($config.InstallerOverrides.ContainsKey($pkgId)) { $config.InstallerOverrides[$pkgId] } else { $null }
                        [PSCustomObject]@{
                            Id                = $pkgId
                            Scope             = 'System'
                            InstallIfMissing  = $true
                            InstallerOverride = $fallbackOvr
                            PostTasks         = @()
                        }
                    }
                    elseif ($null -ne $entry -and -not [string]::IsNullOrWhiteSpace([string]$entry.Id)) {
                        $pkgId = [string]$entry.Id
                        $pkgOvr = if (-not [string]::IsNullOrWhiteSpace([string]$entry.InstallerOverride)) {
                            [string]$entry.InstallerOverride
                        }
                        elseif ($config.InstallerOverrides.ContainsKey($pkgId)) {
                            $config.InstallerOverrides[$pkgId]
                        }
                        else {
                            $null
                        }

                        [PSCustomObject]@{
                            Id                = $pkgId
                            Scope             = if (-not [string]::IsNullOrWhiteSpace([string]$entry.Scope)) { [string]$entry.Scope } else { 'System' }
                            InstallIfMissing  = if ($null -ne $entry.InstallIfMissing) { ConvertTo-ConfigBoolean -Value $entry.InstallIfMissing -Fallback $false -Name "InstallIfMissing ($pkgId)" } else { $true }
                            InstallerOverride = $pkgOvr
                            PostTasks         = if ($null -ne $entry.PostTasks) { @($entry.PostTasks) } else { @() }
                        }
                    }
                }
                $config.RequiredPackages = @($normalizedReq)
            }

            if ($null -ne $jsonObj.ProcessMap) {
                $map = @{}
                foreach ($prop in $jsonObj.ProcessMap.PSObject.Properties) {
                    $map[$prop.Name] = @($prop.Value | ForEach-Object { [string]$_ })
                }
                $config.ProcessMap = $map
            }
        }
        catch {
            throw "Failed to read '$ConfigPath': $($_.Exception.Message) - aborting run."
        }
    }
    else {
        Write-OrchestratorLog -Message "No settings.json found at '$ConfigPath'." -Level 'WARN'
    }

    # Without any explicit configuration the defaults would update every package
    if (-not $hasJsonConfig -and -not (Test-Path -LiteralPath $PolicyRegPath)) {
        throw "No configuration found (neither '$ConfigPath' nor policy '$PolicyRegPath') - aborting run."
    }

    # 2. Intune / GPO registry policies (HKLM\SOFTWARE\Policies\...) take precedence
    if (Test-Path -LiteralPath $PolicyRegPath) {
        $polItem = Get-Item -LiteralPath $PolicyRegPath -ErrorAction SilentlyContinue
        if ($polItem) {
            $valUpdateMode = $polItem.GetValue('UpdateMode', $null)
            if ($null -ne $valUpdateMode -and (-not [string]::IsNullOrWhiteSpace([string]$valUpdateMode))) {
                $config.UpdateMode = [string]$valUpdateMode
            }

            if ($null -ne $polItem.GetValue('TargetScope', $null)) {
                Write-OrchestratorLog -Message "Policy value 'TargetScope' is no longer supported and ignored." -Level 'WARN'
            }

            $valSkipProc = $polItem.GetValue('SkipIfProcessRunning', $null)
            if ($null -ne $valSkipProc) {
                $config.SkipIfProcessRunning = ConvertTo-ConfigBoolean -Value $valSkipProc -Fallback $config.SkipIfProcessRunning -Name 'SkipIfProcessRunning'
            }

            $valRetention = $polItem.GetValue('LogRetentionDays', $null)
            if ($null -ne $valRetention) {
                $config.LogRetentionDays = [int]$valRetention
            }

            $valTaskTime = $polItem.GetValue('SystemTaskTime', $null)
            if ($null -ne $valTaskTime -and (-not [string]::IsNullOrWhiteSpace([string]$valTaskTime))) {
                $config.SystemTaskTime = Get-NormalizedTaskTime -RawTime ([string]$valTaskTime) -DefaultTime $config.SystemTaskTime
            }

            $valOnLogon = $polItem.GetValue('SystemTaskOnLogon', $null)
            if ($null -ne $valOnLogon) {
                $config.SystemTaskOnLogon = ConvertTo-ConfigBoolean -Value $valOnLogon -Fallback $config.SystemTaskOnLogon -Name 'SystemTaskOnLogon'
            }

            $valLogonDelay = $polItem.GetValue('SystemTaskLogonDelayMinutes', $null)
            if ($null -ne $valLogonDelay) {
                $config.SystemTaskLogonDelayMinutes = [Math]::Max(0, [int]$valLogonDelay)
            }

            $valCooldown = $polItem.GetValue('SystemTaskCooldownMinutes', $null)
            if ($null -ne $valCooldown) {
                $config.SystemTaskCooldownMinutes = [Math]::Max(0, [int]$valCooldown)
            }

            $valEnableNotify = $polItem.GetValue('EnableUserNotifications', $null)
            if ($null -ne $valEnableNotify) {
                $config.EnableUserNotifications = ConvertTo-ConfigBoolean -Value $valEnableNotify -Fallback $config.EnableUserNotifications -Name 'EnableUserNotifications'
            }

            $valNotifyDeferred = $polItem.GetValue('NotifyOnDeferredProcesses', $null)
            if ($null -ne $valNotifyDeferred) {
                $config.NotifyOnDeferredProcesses = ConvertTo-ConfigBoolean -Value $valNotifyDeferred -Fallback $config.NotifyOnDeferredProcesses -Name 'NotifyOnDeferredProcesses'
            }
        }

        $polWhitelist = Get-RegistryListItems -SubKeyPath (Join-Path -Path $PolicyRegPath -ChildPath 'Whitelist')
        if ($null -ne $polWhitelist) { $config.Whitelist = $polWhitelist }

        $polBlacklist = Get-RegistryListItems -SubKeyPath (Join-Path -Path $PolicyRegPath -ChildPath 'Blacklist')
        if ($null -ne $polBlacklist) { $config.Blacklist = $polBlacklist }

        $polOverridesPath = Join-Path -Path $PolicyRegPath -ChildPath 'InstallerOverrides'
        if (Test-Path -LiteralPath $polOverridesPath) {
            $ovItem = Get-Item -LiteralPath $polOverridesPath -ErrorAction SilentlyContinue
            if ($ovItem) {
                foreach ($pkgId in $ovItem.GetValueNames()) {
                    $ovVal = [string]$ovItem.GetValue($pkgId)
                    if (-not [string]::IsNullOrWhiteSpace($pkgId) -and (-not [string]::IsNullOrWhiteSpace($ovVal))) {
                        $config.InstallerOverrides[$pkgId] = $ovVal
                    }
                }
            }
        }

        $polProcessMapPath = Join-Path -Path $PolicyRegPath -ChildPath 'ProcessMap'
        if (Test-Path -LiteralPath $polProcessMapPath) {
            $pmItem = Get-Item -LiteralPath $polProcessMapPath -ErrorAction SilentlyContinue
            if ($pmItem) {
                foreach ($pkgId in $pmItem.GetValueNames()) {
                    $pmVal = [string]$pmItem.GetValue($pkgId)
                    if (-not [string]::IsNullOrWhiteSpace($pkgId) -and (-not [string]::IsNullOrWhiteSpace($pmVal))) {
                        $procs = @($pmVal -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                        if ($procs.Count -gt 0) {
                            $config.ProcessMap[$pkgId] = $procs
                        }
                    }
                }
            }
        }

        $polReqPkgPath = Join-Path -Path $PolicyRegPath -ChildPath 'RequiredPackages'
        if (Test-Path -LiteralPath $polReqPkgPath) {
            $rpItem = Get-Item -LiteralPath $polReqPkgPath -ErrorAction SilentlyContinue
            if ($rpItem) {
                $policyReqList = foreach ($pkgId in $rpItem.GetValueNames()) {
                    if ([string]::IsNullOrWhiteSpace($pkgId)) { continue }
                    $rawSpec = [string]$rpItem.GetValue($pkgId)
                    $parts   = @($rawSpec -split '\|')

                    $pScope    = if ($parts.Count -ge 1 -and (-not [string]::IsNullOrWhiteSpace($parts[0]))) { $parts[0].Trim() } else { 'System' }
                    $pInstall  = if ($parts.Count -ge 2 -and (-not [string]::IsNullOrWhiteSpace($parts[1]))) { ConvertTo-ConfigBoolean -Value $parts[1] -Fallback $false -Name "InstallIfMissing ($pkgId)" } else { $true }
                    $pOverride = if ($parts.Count -ge 3 -and (-not [string]::IsNullOrWhiteSpace($parts[2]))) { $parts[2].Trim() } elseif ($config.InstallerOverrides.ContainsKey($pkgId)) { $config.InstallerOverrides[$pkgId] } else { $null }
                    $pPattern  = if ($parts.Count -ge 4 -and (-not [string]::IsNullOrWhiteSpace($parts[3]))) { $parts[3].Trim() } else { $null }

                    $pTasks = @()
                    if (-not [string]::IsNullOrWhiteSpace($pPattern)) {
                        $pTasks += [PSCustomObject]@{
                            Type        = 'RemoveDesktopShortcuts'
                            NamePattern = $pPattern
                        }
                    }

                    [PSCustomObject]@{
                        Id                = $pkgId
                        Scope             = $pScope
                        InstallIfMissing  = $pInstall
                        InstallerOverride = $pOverride
                        PostTasks         = $pTasks
                    }
                }

                if (@($policyReqList).Count -gt 0) {
                    $config.RequiredPackages = @($policyReqList)
                }
            }
        }

        $polPostTasksRoot = Join-Path -Path $PolicyRegPath -ChildPath 'PostTasks'
        if (Test-Path -LiteralPath $polPostTasksRoot) {
            $parsedPolicyTasksByPkg = @{}

            $addParsedPolicyTask = {
                param([string]$PkgKey, [PSCustomObject]$TaskObj)
                if (-not $parsedPolicyTasksByPkg.ContainsKey($PkgKey)) {
                    $parsedPolicyTasksByPkg[$PkgKey] = @()
                }
                $parsedPolicyTasksByPkg[$PkgKey] += $TaskObj
            }

            $cfPath = Join-Path -Path $polPostTasksRoot -ChildPath 'CopyFile'
            if (Test-Path -LiteralPath $cfPath) {
                $cfItem = Get-Item -LiteralPath $cfPath -ErrorAction SilentlyContinue
                if ($cfItem) {
                    foreach ($entryName in ($cfItem.GetValueNames() | Sort-Object)) {
                        $pkgId = ($entryName -split '#')[0].Trim()
                        $parts = @(([string]$cfItem.GetValue($entryName)) -split '\|')
                        if (-not [string]::IsNullOrWhiteSpace($pkgId) -and $parts.Count -ge 2) {
                            $ov = if ($parts.Count -ge 3 -and (-not [string]::IsNullOrWhiteSpace($parts[2]))) { ConvertTo-ConfigBoolean -Value $parts[2] -Fallback $false -Name "Overwrite ($pkgId)" } else { $true }
                            & $addParsedPolicyTask $pkgId ([PSCustomObject]@{
                                Type            = 'CopyFile'
                                SourcePath      = $parts[0].Trim()
                                DestinationPath = $parts[1].Trim()
                                Overwrite       = $ov
                            })
                        }
                    }
                }
            }

            $cdPath = Join-Path -Path $polPostTasksRoot -ChildPath 'CopyDirectory'
            if (Test-Path -LiteralPath $cdPath) {
                $cdItem = Get-Item -LiteralPath $cdPath -ErrorAction SilentlyContinue
                if ($cdItem) {
                    foreach ($entryName in ($cdItem.GetValueNames() | Sort-Object)) {
                        $pkgId = ($entryName -split '#')[0].Trim()
                        $parts = @(([string]$cdItem.GetValue($entryName)) -split '\|')
                        if (-not [string]::IsNullOrWhiteSpace($pkgId) -and $parts.Count -ge 2) {
                            $ov = if ($parts.Count -ge 3 -and (-not [string]::IsNullOrWhiteSpace($parts[2]))) { ConvertTo-ConfigBoolean -Value $parts[2] -Fallback $false -Name "Overwrite ($pkgId)" } else { $true }
                            & $addParsedPolicyTask $pkgId ([PSCustomObject]@{
                                Type            = 'CopyDirectory'
                                SourcePath      = $parts[0].Trim()
                                DestinationPath = $parts[1].Trim()
                                Overwrite       = $ov
                            })
                        }
                    }
                }
            }

            $dfPath = Join-Path -Path $polPostTasksRoot -ChildPath 'DeleteFile'
            if (Test-Path -LiteralPath $dfPath) {
                $dfItem = Get-Item -LiteralPath $dfPath -ErrorAction SilentlyContinue
                if ($dfItem) {
                    foreach ($entryName in ($dfItem.GetValueNames() | Sort-Object)) {
                        $pkgId = ($entryName -split '#')[0].Trim()
                        $targetVal = ([string]$dfItem.GetValue($entryName)).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($pkgId) -and (-not [string]::IsNullOrWhiteSpace($targetVal))) {
                            & $addParsedPolicyTask $pkgId ([PSCustomObject]@{
                                Type = 'DeleteFile'
                                Path = $targetVal
                            })
                        }
                    }
                }
            }

            $ddPath = Join-Path -Path $polPostTasksRoot -ChildPath 'DeleteDirectory'
            if (Test-Path -LiteralPath $ddPath) {
                $ddItem = Get-Item -LiteralPath $ddPath -ErrorAction SilentlyContinue
                if ($ddItem) {
                    foreach ($entryName in ($ddItem.GetValueNames() | Sort-Object)) {
                        $pkgId = ($entryName -split '#')[0].Trim()
                        $targetVal = ([string]$ddItem.GetValue($entryName)).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($pkgId) -and (-not [string]::IsNullOrWhiteSpace($targetVal))) {
                            & $addParsedPolicyTask $pkgId ([PSCustomObject]@{
                                Type = 'DeleteDirectory'
                                Path = $targetVal
                            })
                        }
                    }
                }
            }

            $rvPath = Join-Path -Path $polPostTasksRoot -ChildPath 'SetRegistryValue'
            if (Test-Path -LiteralPath $rvPath) {
                $rvItem = Get-Item -LiteralPath $rvPath -ErrorAction SilentlyContinue
                if ($rvItem) {
                    $knownTypes = @('String', 'ExpandString', 'DWord', 'QWord', 'MultiString')
                    foreach ($entryName in ($rvItem.GetValueNames() | Sort-Object)) {
                        $pkgId = ($entryName -split '#')[0].Trim()
                        $parts = @(([string]$rvItem.GetValue($entryName)) -split '\|')
                        if (-not [string]::IsNullOrWhiteSpace($pkgId) -and $parts.Count -ge 4) {
                            $lastPart = $parts[$parts.Count - 1].Trim()
                            $hasTrailingType = ($parts.Count -ge 5) -and ($knownTypes -contains $lastPart)

                            if ($hasTrailingType) {
                                $vType = $lastPart
                                $valSlice = @($parts[3..($parts.Count - 2)])
                            }
                            elseif ($parts.Count -ge 5 -and (-not [string]::IsNullOrWhiteSpace($parts[4]))) {
                                $vType = $parts[4].Trim()
                                $valSlice = @($parts[3])
                            }
                            else {
                                $vType = 'String'
                                $valSlice = @($parts[3])
                            }

                            $valPayload = if ($vType -eq 'MultiString') {
                                [string[]]@($valSlice | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                            }
                            else {
                                ($valSlice -join '|')
                            }

                            & $addParsedPolicyTask $pkgId ([PSCustomObject]@{
                                Type      = 'SetRegistryValue'
                                Hive      = $parts[0].Trim()
                                KeyPath   = $parts[1].Trim()
                                ValueName = $parts[2].Trim()
                                Value     = $valPayload
                                ValueType = $vType
                            })
                        }
                    }
                }
            }

            foreach ($reqPkg in @($config.RequiredPackages)) {
                if ($parsedPolicyTasksByPkg.ContainsKey($reqPkg.Id)) {
                    $reqPkg.PostTasks = @($reqPkg.PostTasks) + @($parsedPolicyTasksByPkg[$reqPkg.Id])
                }
            }
        }
    }

    # Any unknown mode would otherwise behave like AllExceptBlacklist
    $validModes = @('AllExceptBlacklist', 'WhitelistOnly', 'Disabled')
    if ($validModes -notcontains $config.UpdateMode) {
        throw "Invalid UpdateMode '$($config.UpdateMode)' (allowed: $($validModes -join ', ')) - aborting run."
    }

    return [PSCustomObject]$config
}

##================================================
## MARK: Helpers (Process, Task Sync & Cooldown)
##================================================

function Get-RunningMappedProcesses {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Collections.Hashtable]$ProcessMap
    )

    if (-not $ProcessMap.ContainsKey($PackageId)) {
        return @()
    }

    $matched = @()
    foreach ($name in @($ProcessMap[$PackageId])) {
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $cleanName = $name -replace '\.exe$', ''
        $running = Get-Process -Name $cleanName -ErrorAction SilentlyContinue
        if ($running) {
            $matched += $cleanName
        }
    }

    return @($matched | Select-Object -Unique)
}

function Test-PackageProcessRunning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Collections.Hashtable]$ProcessMap
    )

    $procs = Get-RunningMappedProcesses -PackageId $PackageId -ProcessMap $ProcessMap
    return ($procs.Count -gt 0)
}

function Sync-SystemScheduledTaskTriggers {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$TaskTime,

        [Parameter(Mandatory = $true)]
        [System.Boolean]$OnLogon,

        [Parameter(Mandatory = $true)]
        [System.Int32]$LogonDelayMinutes
    )

    if (-not $IsSystemAccount) { return }

    try {
        $existingTask = Get-ScheduledTask -TaskName $SystemTaskName -ErrorAction SilentlyContinue
        if (-not $existingTask) {
            Write-OrchestratorLog -Message "Scheduled task '$SystemTaskName' not found - skipping trigger sync." -Level 'DEBUG'
            return
        }

        $parsedTime = [datetime]::ParseExact($TaskTime, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        $dailyStartAt = (Get-Date).Date.AddHours($parsedTime.Hour).AddMinutes($parsedTime.Minute)

        $triggers = @()
        $dailyTrigger = New-ScheduledTaskTrigger -Daily -At $dailyStartAt
        $triggers += $dailyTrigger

        if ($OnLogon) {
            $logonTrigger = New-ScheduledTaskTrigger -AtLogOn
            if ($LogonDelayMinutes -gt 0) {
                $logonTrigger.Delay = ("PT{0}M" -f $LogonDelayMinutes)
            }
            $triggers += $logonTrigger
        }

        $currentDailyStart = $null
        $currentLogonEnabled = $false
        $currentLogonDelayMinutes = 0

        foreach ($trg in @($existingTask.Triggers)) {
            $cimClass = $trg.CimClass.CimClassName
            if ($cimClass -eq 'MSFT_TaskDailyTrigger') {
                if (-not [string]::IsNullOrWhiteSpace($trg.StartBoundary)) {
                    $dt = [datetime]$trg.StartBoundary
                    $currentDailyStart = $dt.ToString('HH:mm')
                }
            }
            elseif ($cimClass -eq 'MSFT_TaskLogonTrigger') {
                $currentLogonEnabled = [bool]$trg.Enabled
                if (-not [string]::IsNullOrWhiteSpace($trg.Delay)) {
                    $ts = [System.Xml.XmlConvert]::ToTimeSpan($trg.Delay)
                    $currentLogonDelayMinutes = [int][Math]::Round($ts.TotalMinutes)
                }
            }
        }

        $needsUpdate = ($currentDailyStart -ne $TaskTime) -or ($currentLogonEnabled -ne $OnLogon) -or ($OnLogon -and ($currentLogonDelayMinutes -ne $LogonDelayMinutes))

        if ($needsUpdate) {
            Set-ScheduledTask -TaskName $SystemTaskName -Trigger $triggers -ErrorAction Stop | Out-Null
            Write-OrchestratorLog -Message "Synchronized triggers for '$SystemTaskName': DailyAt=$TaskTime, OnLogon=$OnLogon, LogonDelayMinutes=$LogonDelayMinutes."
        }
    }
    catch {
        Write-OrchestratorLog -Message "Failed to synchronize triggers for '$SystemTaskName': $_" -Level 'WARN'
    }
}

function Test-SystemTaskCooldownActive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Int32]$CooldownMinutes
    )

    if (-not $IsSystemAccount -or ($CooldownMinutes -le 0)) {
        return $false
    }

    if (-not (Test-Path -LiteralPath $SystemLastRunFilePath)) {
        return $false
    }

    try {
        $data = Get-Content -LiteralPath $SystemLastRunFilePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace([string]$data.CompletedAtUtc)) {
            return $false
        }

        $lastRunUtc = [datetime]::Parse([string]$data.CompletedAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        $elapsedMinutes = ([datetime]::UtcNow - $lastRunUtc).TotalMinutes

        if ($elapsedMinutes -lt $CooldownMinutes) {
            Write-OrchestratorLog -Message ("System task cooldown active: last run completed {0:N1} min ago (Cooldown={1} min) - skipping duplicate run." -f $elapsedMinutes, $CooldownMinutes)
            return $true
        }
    }
    catch {
        Write-OrchestratorLog -Message "Failed to evaluate System task cooldown file '$SystemLastRunFilePath': $_" -Level 'WARN'
    }

    return $false
}

function Save-SystemTaskLastRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Int32]$Installed,

        [Parameter(Mandatory = $true)]
        [System.Int32]$Updated,

        [Parameter(Mandatory = $true)]
        [System.Int32]$Skipped,

        [Parameter(Mandatory = $true)]
        [System.Int32]$Failed
    )

    if (-not $IsSystemAccount) { return }

    try {
        $payload = [PSCustomObject]@{
            CompletedAtUtc = [datetime]::UtcNow.ToString('o')
            Installed      = $Installed
            Updated        = $Updated
            Skipped        = $Skipped
            Failed         = $Failed
        } | ConvertTo-Json -Compress

        Set-Content -LiteralPath $SystemLastRunFilePath -Value $payload -Encoding UTF8 -Force
    }
    catch {
        Write-OrchestratorLog -Message "Failed to write '$SystemLastRunFilePath': $_" -Level 'WARN'
    }
}

function Invoke-LogRetentionCleanup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Int32]$RetentionDays
    )

    if ($RetentionDays -le 0) { return }

    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    Get-ChildItem -LiteralPath $LogDir -Filter '*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff } |
        ForEach-Object {
            try {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                Write-OrchestratorLog -Message "Removed expired log (retention $RetentionDays days): $($_.Name)"
            }
            catch {
                Write-OrchestratorLog -Message "Failed to remove expired log '$($_.Name)': $_" -Level 'WARN'
            }
        }
}

##================================================
## MARK: Notifications (Queue & Toast)
##================================================

function Add-NotificationEvent {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$EventList = @(),

        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $false)]
        [System.String]$Detail = ''
    )

    $items = @($EventList)
    $existing = $items | Where-Object { $_.Id -eq $PackageId } | Select-Object -First 1
    if ($existing) {
        return ,$items
    }

    $updated = @($items + [PSCustomObject]@{
        Id     = $PackageId
        Detail = $Detail
    })
    return ,$updated
}

function Save-SystemNotificationQueue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Boolean]$Enabled,

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$InstalledList = @(),

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$UpdatedList = @(),

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$DeferredList = @()
    )

    if (-not $IsSystemAccount -or (-not $Enabled)) {
        return
    }

    $instArr = @($InstalledList)
    $updArr  = @($UpdatedList)
    $defArr  = @($DeferredList)

    $hasActionableEvents = ($instArr.Count -gt 0) -or ($updArr.Count -gt 0) -or ($defArr.Count -gt 0)
    if (-not $hasActionableEvents) {
        Write-OrchestratorLog -Message "No install, update, or deferred-process events in System run - skipping notification queue."
        return
    }

    try {
        if (-not (Test-Path -LiteralPath $SystemNotifyDir)) {
            New-Item -Path $SystemNotifyDir -ItemType Directory -Force | Out-Null
        }

        $queueObj = [PSCustomObject]@{
            RunId        = [guid]::NewGuid().ToString()
            CreatedAtUtc = [datetime]::UtcNow.ToString('o')
            Installed    = $instArr
            Updated      = $updArr
            Deferred     = $defArr
        }

        $queueObj | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $SystemNotifyQueuePath -Encoding UTF8 -Force
        Write-OrchestratorLog -Message "Queued System notification (RunId=$($queueObj.RunId), Installed=$($instArr.Count), Updated=$($updArr.Count), Deferred=$($defArr.Count))."
    }
    catch {
        Write-OrchestratorLog -Message "Failed to write System notification queue '$SystemNotifyQueuePath': $_" -Level 'WARN'
    }
}

function Get-PendingSystemNotification {
    [CmdletBinding()]
    param()

    if (-not (Test-Path -LiteralPath $SystemNotifyQueuePath)) {
        return $null
    }

    try {
        $queue = Get-Content -LiteralPath $SystemNotifyQueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $queue -or [string]::IsNullOrWhiteSpace([string]$queue.RunId)) {
            return $null
        }

        $lastShownRunId = $null
        if (Test-Path -LiteralPath $UserNotifyStatePath) {
            try {
                $state = Get-Content -LiteralPath $UserNotifyStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
                $lastShownRunId = [string]$state.LastShownSystemRunId
            }
            catch {
                $lastShownRunId = $null
            }
        }

        if ($lastShownRunId -eq [string]$queue.RunId) {
            return $null
        }

        return $queue
    }
    catch {
        Write-OrchestratorLog -Message "Failed to read System notification queue '$SystemNotifyQueuePath': $_" -Level 'WARN'
        return $null
    }
}

function Save-UserNotificationState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$SystemRunId
    )

    try {
        $stateDir = Split-Path -Path $UserNotifyStatePath -Parent
        if (-not (Test-Path -LiteralPath $stateDir)) {
            New-Item -Path $stateDir -ItemType Directory -Force | Out-Null
        }

        $stateObj = [PSCustomObject]@{
            LastShownSystemRunId = $SystemRunId
            ShownAtUtc           = [datetime]::UtcNow.ToString('o')
        } | ConvertTo-Json -Compress

        Set-Content -LiteralPath $UserNotifyStatePath -Value $stateObj -Encoding UTF8 -Force
    }
    catch {
        Write-OrchestratorLog -Message "Failed to save user notification state '$UserNotifyStatePath': $_" -Level 'WARN'
    }
}

function Escape-XmlText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.String]$Text = ''
    )

    return [System.Security.SecurityElement]::Escape($Text)
}

function Show-UserToastNotification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Title,

        [Parameter(Mandatory = $true)]
        [System.String[]]$Lines
    )

    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    $escapedTitle = Escape-XmlText -Text $Title

    # ToastGeneric shows one title and at most two body texts. Further lines are appended to the second
    # body text, separated by line breaks (the former ToastText04 template dropped the third line).
    $bodyLines = @($Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $bodyTexts = New-Object System.Collections.Generic.List[string]
    if ($bodyLines.Count -ge 1) {
        $bodyTexts.Add($bodyLines[0])
    }
    if ($bodyLines.Count -ge 2) {
        $bodyTexts.Add(($bodyLines[1..($bodyLines.Count - 1)] -join "`n"))
    }

    $textNodes = @("<text>$escapedTitle</text>")
    foreach ($bodyText in $bodyTexts) {
        $textNodes += "<text>$(Escape-XmlText -Text $bodyText)</text>"
    }

    $xmlString = @"
<toast>
  <visual>
    <binding template="ToastGeneric">
      $($textNodes -join "`n      ")
    </binding>
  </visual>
</toast>
"@

    $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]

    $xmlDoc = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xmlDoc.LoadXml($xmlString)

    $toast = New-Object Windows.UI.Notifications.ToastNotification $xmlDoc
    $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId)
    $notifier.Show($toast)
}

function Start-UserNotificationTask {
    [CmdletBinding()]
    param()

    # Without this the queued notification is only shown by the next user run (logon + delay).
    # Best effort: a failure only means that the notification arrives with that next run.
    try {
        $task = Get-ScheduledTask -TaskName $UserTaskName -ErrorAction Stop
        Start-ScheduledTask -InputObject $task -ErrorAction Stop
        Write-OrchestratorLog -Message "Started scheduled task '$UserTaskName' to show the queued notification."
    }
    catch {
        Write-OrchestratorLog -Message "Could not start scheduled task '$UserTaskName' (the notification is shown by the next user run): $($_.Exception.Message)" -Level 'WARN'
    }
}

function Invoke-UserNotificationDispatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Boolean]$Enabled,

        [Parameter(Mandatory = $true)]
        [System.Boolean]$IncludeDeferred,

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$UserInstalled = @(),

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$UserUpdated = @(),

        [AllowEmptyCollection()]
        [Parameter(Mandatory = $false)]
        [System.Object[]]$UserDeferred = @()
    )

    if ($IsSystemAccount -or (-not $Enabled)) {
        return
    }

    [System.Object[]]$combinedInstalled = @()
    [System.Object[]]$combinedUpdated   = @()
    [System.Object[]]$combinedDeferred  = @()

    $pendingSys = Get-PendingSystemNotification
    if ($null -ne $pendingSys) {
        foreach ($item in @($pendingSys.Installed)) {
            if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item.Id)) {
                $combinedInstalled = Add-NotificationEvent -EventList $combinedInstalled -PackageId ([string]$item.Id) -Detail ([string]$item.Detail)
            }
        }
        foreach ($item in @($pendingSys.Updated)) {
            if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item.Id)) {
                $combinedUpdated = Add-NotificationEvent -EventList $combinedUpdated -PackageId ([string]$item.Id) -Detail ([string]$item.Detail)
            }
        }
        if ($IncludeDeferred) {
            foreach ($item in @($pendingSys.Deferred)) {
                if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item.Id)) {
                    $combinedDeferred = Add-NotificationEvent -EventList $combinedDeferred -PackageId ([string]$item.Id) -Detail ([string]$item.Detail)
                }
            }
        }
    }

    foreach ($item in @($UserInstalled)) {
        if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item.Id)) {
            $combinedInstalled = Add-NotificationEvent -EventList $combinedInstalled -PackageId ([string]$item.Id) -Detail ([string]$item.Detail)
        }
    }
    foreach ($item in @($UserUpdated)) {
        if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item.Id)) {
            $combinedUpdated = Add-NotificationEvent -EventList $combinedUpdated -PackageId ([string]$item.Id) -Detail ([string]$item.Detail)
        }
    }
    if ($IncludeDeferred) {
        foreach ($item in @($UserDeferred)) {
            if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item.Id)) {
                $combinedDeferred = Add-NotificationEvent -EventList $combinedDeferred -PackageId ([string]$item.Id) -Detail ([string]$item.Detail)
            }
        }
    }

    $totalEvents = $combinedInstalled.Count + $combinedUpdated.Count + $combinedDeferred.Count
    if ($totalEvents -eq 0) {
        if ($null -ne $pendingSys) {
            Save-UserNotificationState -SystemRunId ([string]$pendingSys.RunId)
        }
        Write-OrchestratorLog -Message "No install, update, or reportable deferred-process events - suppressing toast notification."
        return
    }

    $lines = New-Object System.Collections.Generic.List[string]

    if ($combinedInstalled.Count -gt 0) {
        $ids = ($combinedInstalled | ForEach-Object { $_.Id }) -join ', '
        $lines.Add("Installed ($($combinedInstalled.Count)): $ids")
    }
    if ($combinedUpdated.Count -gt 0) {
        $ids = ($combinedUpdated | ForEach-Object { $_.Id }) -join ', '
        $lines.Add("Updated ($($combinedUpdated.Count)): $ids")
    }
    if ($combinedDeferred.Count -gt 0) {
        $ids = ($combinedDeferred | ForEach-Object { $_.Id }) -join ', '
        $lines.Add("Deferred - app running ($($combinedDeferred.Count)): $ids")
    }

    try {
        Show-UserToastNotification -Title 'Winget Enterprise Updater' -Lines $lines.ToArray()
        Write-OrchestratorLog -Message "Displayed user toast notification: $($lines -join ' | ')"
        if ($null -ne $pendingSys) {
            Save-UserNotificationState -SystemRunId ([string]$pendingSys.RunId)
        }
    }
    catch {
        Write-OrchestratorLog -Message "Failed to display user toast notification: $_" -Level 'WARN'
    }
}

##================================================
## MARK: Main Execution
##================================================

$lockAcquired = $false

try {
    $lockAcquired = Enter-OrchestratorLock
    if (-not $lockAcquired) {
        Write-OrchestratorLog -Message "Another orchestrator instance is already running (lock '$LockFilePath') - exiting this run." -Level 'WARN'
        exit 0
    }

    Write-OrchestratorLog -Message "=== Starting Snowmountainer WingetEnterpriseUpdater Core-Orchestrator (Modules: $ModulesRoot) ==="

    if (-not (Test-Path -LiteralPath $WorkerScript)) {
        throw "Worker script not found: $WorkerScript"
    }

    $cfg = Get-MergedConfiguration
    Write-OrchestratorLog -Message "Active configuration: UpdateMode=$($cfg.UpdateMode), RunScope=$RunScope, SkipIfProcessRunning=$($cfg.SkipIfProcessRunning), LogRetentionDays=$($cfg.LogRetentionDays), SystemTaskTime=$($cfg.SystemTaskTime), SystemTaskOnLogon=$($cfg.SystemTaskOnLogon), SystemTaskLogonDelayMinutes=$($cfg.SystemTaskLogonDelayMinutes), SystemTaskCooldownMinutes=$($cfg.SystemTaskCooldownMinutes), EnableUserNotifications=$($cfg.EnableUserNotifications), NotifyOnDeferredProcesses=$($cfg.NotifyOnDeferredProcesses), RequiredPackages=$($cfg.RequiredPackages.Count), InstallerOverrides=$($cfg.InstallerOverrides.Count)"

    if ($IsSystemAccount) {
        Sync-SystemScheduledTaskTriggers -TaskTime $cfg.SystemTaskTime -OnLogon $cfg.SystemTaskOnLogon -LogonDelayMinutes $cfg.SystemTaskLogonDelayMinutes
    }

    # Disabled switches off the whole run (RequiredPackages, updates and PostTasks). The trigger
    # synchronization above and the log cleanup below still run.
    if ($cfg.UpdateMode -eq 'Disabled') {
        Write-OrchestratorLog -Message 'UpdateMode is set to Disabled - RequiredPackages, updates and PostTasks are skipped, exiting run.'
        Invoke-LogRetentionCleanup -RetentionDays $cfg.LogRetentionDays
        exit 0
    }

    if (Test-SystemTaskCooldownActive -CooldownMinutes $cfg.SystemTaskCooldownMinutes) {
        Invoke-LogRetentionCleanup -RetentionDays $cfg.LogRetentionDays
        exit 0
    }

    # Dot-source worker functions using the orchestrator log file
    . $WorkerScript -Scope $RunScope -LogFilePath $LogFilePath

    $updatedCount   = 0
    $installedCount = 0
    $skippedCount   = 0
    $failedCount    = 0
    $handledIds     = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $rebootPendingIds = New-Object 'System.Collections.Generic.List[string]'

    [System.Object[]]$notifyInstalled = @()
    [System.Object[]]$notifyUpdated   = @()
    [System.Object[]]$notifyDeferred  = @()

    ##------------------------------------------------
    ## Phase 1: Required Packages & PostTasks
    ##------------------------------------------------
    if ($cfg.RequiredPackages.Count -gt 0) {
        Write-OrchestratorLog -Message "Phase 1: Evaluating $($cfg.RequiredPackages.Count) required package(s) from RequiredPackages..."

        foreach ($req in $cfg.RequiredPackages) {
            $reqId = $req.Id

            # User packages belong to the user run. Not marked as handled: Phase 2 still
            # updates a machine-wide copy of the same package.
            if ($RunScope -in @('System', 'SystemOrUnknown') -and $req.Scope -eq 'User') {
                Write-OrchestratorLog -Message "Skipping required package '$reqId' in System run (Scope=User)."
                $skippedCount++
                continue
            }

            $null = $handledIds.Add($reqId)

            if ($cfg.Blacklist -contains $reqId) {
                Write-OrchestratorLog -Message "Skipping required package '$reqId' (listed in Blacklist)." -Level 'WARN'
                $skippedCount++
                continue
            }

            if ($cfg.SkipIfProcessRunning) {
                $runningProcs = @(Get-RunningMappedProcesses -PackageId $reqId -ProcessMap $cfg.ProcessMap)
                if ($runningProcs.Count -gt 0) {
                    $procText = $runningProcs -join ', '
                    Write-OrchestratorLog -Message "Skipping required package '$reqId' (running process: $procText)."
                    $skippedCount++
                    $notifyDeferred = Add-NotificationEvent -EventList $notifyDeferred -PackageId $reqId -Detail "Process running: $procText"
                    continue
                }
            }

            $reqResult = Invoke-WinGetPackageInstallOrUpgrade `
                -Id $reqId `
                -TargetScope $RunScope `
                -PackageScope $req.Scope `
                -AllowInstall $req.InstallIfMissing `
                -InstallerOverride $req.InstallerOverride

            if ($reqResult.RebootRequired) {
                $rebootPendingIds.Add($reqId)
            }

            if ($reqResult.Success) {
                switch ($reqResult.Action) {
                    'Installed' {
                        $installedCount++
                        $notifyInstalled = Add-NotificationEvent -EventList $notifyInstalled -PackageId $reqId -Detail 'Required package installed'
                    }
                    'Updated' {
                        $updatedCount++
                        $notifyUpdated = Add-NotificationEvent -EventList $notifyUpdated -PackageId $reqId -Detail 'Required package updated'
                    }
                    'Deferred' {
                        $skippedCount++
                        $notifyDeferred = Add-NotificationEvent -EventList $notifyDeferred -PackageId $reqId -Detail 'Package or files in use'
                    }
                    'SkippedSystemScope'  { $skippedCount++ }
                    'SkippedMachineScope' { $skippedCount++ }
                }

                # PostTasks are idempotent and run on every run for a package that is present (installed,
                # updated or already up to date), so that changes by the application or a user are corrected.
                $taskList = @($req.PostTasks)
                if ($taskList.Count -gt 0) {
                    if ($reqResult.Action -in @('Installed', 'Updated', 'AlreadyUpToDate')) {
                        Write-OrchestratorLog -Message "Running $($taskList.Count) PostTask(s) for '$reqId' (Action: $($reqResult.Action))..."
                        Invoke-RequiredPackagePostTasks -PackageId $reqId -PostTasks $taskList
                    }
                    else {
                        Write-OrchestratorLog -Message "Skipping $($taskList.Count) PostTask(s) for '$reqId' (Action: $($reqResult.Action))."
                    }
                }
            }
            else {
                $failedCount++
            }
        }
    }

    ##------------------------------------------------
    ## Phase 2: Regular Package Updates (Whitelist / AllExceptBlacklist)
    ##------------------------------------------------
    Write-OrchestratorLog -Message "Phase 2: Searching for available package updates (RunScope: $RunScope)..."
    $availableUpdates = @(Get-AvailableWinGetUpdates)
    if (Test-WinGetUpdateScanFailed) {
        Write-OrchestratorLog -Message 'Phase 2: the update scan failed - no package was evaluated for updates.' -Level 'ERROR'
        $failedCount++
    }
    Write-OrchestratorLog -Message "Found packages with available updates: $($availableUpdates.Count)"

    foreach ($pkg in $availableUpdates) {
        $pkgId = $pkg.Id

        if ($handledIds.Contains($pkgId)) {
            Write-OrchestratorLog -Message "Skipping '$pkgId' in Phase 2 (already processed via RequiredPackages)."
            continue
        }

        if ($cfg.Blacklist -contains $pkgId) {
            Write-OrchestratorLog -Message "Skipping '$pkgId' (Blacklist)."
            $skippedCount++
            continue
        }

        if ($cfg.UpdateMode -eq 'WhitelistOnly' -and ($cfg.Whitelist -notcontains $pkgId)) {
            Write-OrchestratorLog -Message "Skipping '$pkgId' (not in Whitelist while UpdateMode=WhitelistOnly)."
            $skippedCount++
            continue
        }

        if ($cfg.SkipIfProcessRunning) {
            $runningProcs = @(Get-RunningMappedProcesses -PackageId $pkgId -ProcessMap $cfg.ProcessMap)
            if ($runningProcs.Count -gt 0) {
                $procText = $runningProcs -join ', '
                Write-OrchestratorLog -Message "Skipping '$pkgId' (running process: $procText)."
                $skippedCount++
                $notifyDeferred = Add-NotificationEvent -EventList $notifyDeferred -PackageId $pkgId -Detail "Process running: $procText"
                continue
            }
        }

        if ($RunScope -eq 'User') {
            $installedScope = Get-WinGetInstalledPackageScope -Id $pkgId
            if ($installedScope -eq 'Machine') {
                Write-OrchestratorLog -Message "Skipping '$pkgId' in User run (installed scope is 'Machine')."
                $skippedCount++
                continue
            }
        }

        if ($RunScope -eq 'System') {
            # winget also lists upgradable packages that are not installed machine-wide (framework packages,
            # for example). The machine-scope upgrade finds nothing for them.
            if (-not (Test-WinGetListEntry -Id $pkgId -Scope 'machine')) {
                Write-OrchestratorLog -Message "Skipping '$pkgId' in System run (no installation found at machine scope)."
                $skippedCount++
                continue
            }
        }

        $phase2Override = if ($cfg.InstallerOverrides.ContainsKey($pkgId)) { $cfg.InstallerOverrides[$pkgId] } else { $null }
        $ovrLogText = if (-not [string]::IsNullOrWhiteSpace($phase2Override)) { " [Override: $phase2Override]" } else { '' }

        Write-OrchestratorLog -Message "Starting update: $($pkg.Name) ($pkgId) [$($pkg.InstalledVersion) -> $($pkg.AvailableVersion)]$ovrLogText"
        $updResult = Invoke-WinGetSingleUpdate -Id $pkgId -TargetScope $RunScope -InstallerOverride $phase2Override

        if ($updResult.RebootRequired) {
            $rebootPendingIds.Add($pkgId)
        }

        if ($updResult.Success) {
            if ($updResult.Action -eq 'Updated') {
                $updatedCount++
                $notifyUpdated = Add-NotificationEvent -EventList $notifyUpdated -PackageId $pkgId -Detail "$($pkg.InstalledVersion) -> $($pkg.AvailableVersion)"
            }
            elseif ($updResult.Action -eq 'Deferred') {
                $skippedCount++
                $notifyDeferred = Add-NotificationEvent -EventList $notifyDeferred -PackageId $pkgId -Detail 'Package or files in use'
            }
        }
        else {
            $failedCount++
        }
    }

    if ($IsSystemAccount) {
        Save-SystemNotificationQueue `
            -Enabled $cfg.EnableUserNotifications `
            -InstalledList $notifyInstalled `
            -UpdatedList $notifyUpdated `
            -DeferredList $notifyDeferred

        Save-SystemTaskLastRun `
            -Installed $installedCount `
            -Updated $updatedCount `
            -Skipped $skippedCount `
            -Failed $failedCount

        # The queue is otherwise shown only by the next user run (logon + delay). Start the user task now,
        # so that logged-on users see the notification right after this run.
        $deferredForToast = if ($cfg.NotifyOnDeferredProcesses) { $notifyDeferred.Count } else { 0 }
        if ($cfg.EnableUserNotifications -and (($notifyInstalled.Count + $notifyUpdated.Count + $deferredForToast) -gt 0)) {
            Start-UserNotificationTask
        }
    }
    else {
        Invoke-UserNotificationDispatch `
            -Enabled $cfg.EnableUserNotifications `
            -IncludeDeferred $cfg.NotifyOnDeferredProcesses `
            -UserInstalled $notifyInstalled `
            -UserUpdated $notifyUpdated `
            -UserDeferred $notifyDeferred
    }

    Invoke-LogRetentionCleanup -RetentionDays $cfg.LogRetentionDays
    if ($rebootPendingIds.Count -gt 0) {
        Write-OrchestratorLog -Message "A restart is required to finish: $($rebootPendingIds -join ', ')" -Level 'WARN'
    }
    Write-OrchestratorLog -Message "=== Run completed | Installed: $installedCount | Updated: $updatedCount | Skipped: $skippedCount | Failed: $failedCount ==="

    # Any failed package is reported to the task scheduler (Last Run Result), also if others succeeded
    if ($failedCount -gt 0) {
        exit 1
    }
    exit 0
}
catch {
    Write-OrchestratorLog -Message "Critical error in Core-Orchestrator: $_" -Level 'ERROR'
    exit 1
}
finally {
    if ($lockAcquired) {
        Exit-OrchestratorLock
    }
}
