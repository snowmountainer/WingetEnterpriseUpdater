<#
.SYNOPSIS
    WinGet Worker module for Snowmountainer Winget Enterprise Updater (PowerShell 5.1).

.DESCRIPTION
    Dot-sourced by Core-Orchestrator.ps1 (and uses its ConvertTo-ConfigBoolean). Provides WinGet query, installation, and upgrade
    functions using Microsoft.WinGet.Client with automatic fallback to winget.exe CLI when
    running under NT AUTHORITY\SYSTEM or when WinRT Out-Of-Process COM activation is blocked.
    Also provides declarative PostTask handlers: RemoveDesktopShortcuts, CopyFile,
    CopyDirectory, DeleteFile, DeleteDirectory, and SetRegistryValue.

    winget.exe calls are limited by a timeout (the process tree is terminated on expiry), use
    --source winget and --disable-interactivity, and their exit codes are mapped to an outcome
    (Success, UpToDate, Deferred, Failed). The update scan runs once per run.

.PARAMETER Scope
    Execution scope ('System', 'SystemOrUnknown', 'User', 'Any').

.PARAMETER LogFilePath
    Full path to the active log file managed by Core-Orchestrator.ps1.
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('System', 'SystemOrUnknown', 'User', 'Any')]
    [System.String]$Scope = 'System',

    [Parameter(Mandatory = $true)]
    [System.String]$LogFilePath
)

$script:WorkerScope       = $Scope
$script:WorkerLogFile     = $LogFilePath
$script:UseCliFallback    = $false
$script:WinGetExePath     = $null
$script:WinGetInitialized = $false

# Source used for every winget call. msstore packages are deliberately out of scope: they cannot be
# updated from the SYSTEM account.
$script:WinGetSourceName         = 'winget'
# Upper limits for a single winget.exe call. On expiry the whole process tree is terminated.
$script:CliQueryTimeoutSeconds   = 300    # list / upgrade scan (may include a source refresh)
$script:CliInstallTimeoutSeconds = 1800   # install / upgrade of one package
# Update scan: performed once per run and reused (Phase 1 asks per required package, Phase 2 once more).
$script:UpdateScanCache          = $null
$script:UpdateScanFailed         = $false

# winget.exe exit codes (HRESULTs, key = signed Int32 as text; source: winget-cli AppInstallerErrors.h)
#   Success  : the package is in the requested state
#   UpToDate : nothing to do
#   Deferred : package or files in use - retried by the next run
#   Failed   : listed only to name the code in the log; every code that is not listed is a failure as well
$script:WinGetExitCodeMap = @{
    '0'           = @{ Outcome = 'Success';  RebootRequired = $false; Name = 'OK' }
    '-1978334967' = @{ Outcome = 'Success';  RebootRequired = $true;  Name = 'INSTALL_REBOOT_REQUIRED_TO_FINISH' }          # 0x8A150109
    '-1978334965' = @{ Outcome = 'Success';  RebootRequired = $true;  Name = 'INSTALL_REBOOT_INITIATED' }                    # 0x8A15010B
    '-1978335189' = @{ Outcome = 'UpToDate'; RebootRequired = $false; Name = 'UPDATE_NOT_APPLICABLE' }                       # 0x8A15002B
    '-1978335135' = @{ Outcome = 'UpToDate'; RebootRequired = $false; Name = 'PACKAGE_ALREADY_INSTALLED' }                   # 0x8A150061
    '-1978334963' = @{ Outcome = 'UpToDate'; RebootRequired = $false; Name = 'INSTALL_ALREADY_INSTALLED' }                   # 0x8A15010D
    '-1978334962' = @{ Outcome = 'UpToDate'; RebootRequired = $false; Name = 'INSTALL_DOWNGRADE' }                           # 0x8A15010E
    '-1978334975' = @{ Outcome = 'Deferred'; RebootRequired = $false; Name = 'INSTALL_PACKAGE_IN_USE' }                      # 0x8A150101
    '-1978334974' = @{ Outcome = 'Deferred'; RebootRequired = $false; Name = 'INSTALL_INSTALL_IN_PROGRESS' }                 # 0x8A150102
    '-1978334973' = @{ Outcome = 'Deferred'; RebootRequired = $false; Name = 'INSTALL_FILE_IN_USE' }                         # 0x8A150103
    '-1978334959' = @{ Outcome = 'Deferred'; RebootRequired = $false; Name = 'INSTALL_PACKAGE_IN_USE_BY_APPLICATION' }       # 0x8A150111
    '-1978335212' = @{ Outcome = 'Failed';   RebootRequired = $false; Name = 'NO_APPLICATIONS_FOUND' }                       # 0x8A150014
}

function Write-WorkerLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [System.String]$Level = 'INFO'
    )

    $entry = '{0} [{1}] [Scope:{2}] [PID:{3}] {4}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $script:WorkerScope, $PID, $Message
    Add-Content -LiteralPath $script:WorkerLogFile -Value $entry -Encoding UTF8
}

##================================================
## MARK: WinGet Initialization & CLI Discovery
##================================================

function Resolve-WinGetExecutablePath {
    [CmdletBinding()]
    param()

    $cmd = Get-Command -Name 'winget.exe' -ErrorAction SilentlyContinue
    if ($cmd -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) {
        return $cmd.Source
    }

    $localApp = Join-Path -Path $env:LocalAppData -ChildPath 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $localApp -PathType Leaf) {
        return $localApp
    }

    $windowsAppsRoot = Join-Path -Path $env:ProgramFiles -ChildPath 'WindowsApps'
    if (Test-Path -LiteralPath $windowsAppsRoot -PathType Container) {
        $candidates = Get-ChildItem -LiteralPath $windowsAppsRoot -Filter 'Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe' -Directory -ErrorAction SilentlyContinue |
            Sort-Object -Property Name -Descending
        foreach ($dir in $candidates) {
            $exe = Join-Path -Path $dir.FullName -ChildPath 'winget.exe'
            if (Test-Path -LiteralPath $exe -PathType Leaf) {
                return $exe
            }
        }
    }

    return $null
}

function Initialize-WinGetBackend {
    [CmdletBinding()]
    param()

    if ($script:WinGetInitialized) {
        return
    }

    $script:WinGetInitialized = $true
    $script:WinGetExePath = Resolve-WinGetExecutablePath

    try {
        $mod = Get-Module -Name 'Microsoft.WinGet.Client' -ListAvailable |
            Sort-Object -Property Version -Descending |
            Select-Object -First 1

        if ($mod) {
            Import-Module -Name $mod.Path -Force -ErrorAction Stop
            Write-WorkerLog -Message "Loaded module 'Microsoft.WinGet.Client' ($($mod.Version))."

            try {
                $null = Get-WinGetSource -ErrorAction Stop
                $script:UseCliFallback = $false
                return
            }
            catch {
                $errText = [string]$_
                Write-WorkerLog -Message "Get-WinGetSource reported $errText - enabling winget.exe CLI fallback." -Level 'WARN'
            }
        }
        else {
            Write-WorkerLog -Message "Module 'Microsoft.WinGet.Client' not found - enabling winget.exe CLI fallback." -Level 'WARN'
        }
    }
    catch {
        Write-WorkerLog -Message "Failed to import 'Microsoft.WinGet.Client': $_ - enabling winget.exe CLI fallback." -Level 'WARN'
    }

    $script:UseCliFallback = $true
    if ([string]::IsNullOrWhiteSpace($script:WinGetExePath)) {
        throw "Neither 'Microsoft.WinGet.Client' nor 'winget.exe' is available on this system."
    }
    Write-WorkerLog -Message "CLI fallback active using: $($script:WinGetExePath)"
}

function Get-WinGetModuleSourceSplat {
    [CmdletBinding()]
    [OutputType([System.Collections.Hashtable])]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$CommandName
    )

    # Older module versions have no -Source parameter: only pass it when the cmdlet knows it
    $cmd = Get-Command -Name $CommandName -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and $cmd.Parameters.ContainsKey('Source')) {
        return @{ Source = $script:WinGetSourceName }
    }

    return @{}
}

function Stop-WorkerProcessTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Int32]$ProcessId
    )

    # taskkill /T also ends the installer processes started by winget.exe
    try {
        $taskKill = Join-Path -Path $env:SystemRoot -ChildPath 'System32\taskkill.exe'
        Start-Process -FilePath $taskKill -ArgumentList @('/PID', [string]$ProcessId, '/T', '/F') -WindowStyle Hidden -Wait -ErrorAction Stop
    }
    catch {
        Write-WorkerLog -Message "taskkill failed for PID ${ProcessId}: $($_.Exception.Message)" -Level 'WARN'
        try { Stop-Process -Id $ProcessId -Force -ErrorAction Stop } catch { }
    }
}

function Get-WorkerStreamResult {
    [CmdletBinding()]
    [OutputType([System.String])]
    param(
        [Parameter(Mandatory = $true)]
        [System.Object]$ReadTask,

        [Parameter(Mandatory = $true)]
        [System.String]$StreamName
    )

    try {
        if ($ReadTask.Wait(15000)) {
            return [string]$ReadTask.Result
        }
        Write-WorkerLog -Message "winget.exe $StreamName could not be read completely (a child process still holds the pipe)." -Level 'WARN'
    }
    catch {
        Write-WorkerLog -Message "Reading winget.exe $StreamName failed: $($_.Exception.Message)" -Level 'WARN'
    }

    return ''
}

function Invoke-WinGetCliProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Arguments,

        [Parameter(Mandatory = $false)]
        [ValidateRange(10, 86400)]
        [System.Int32]$TimeoutSeconds = $script:CliQueryTimeoutSeconds
    )

    if ([string]::IsNullOrWhiteSpace($script:WinGetExePath)) {
        $script:WinGetExePath = Resolve-WinGetExecutablePath
    }
    if ([string]::IsNullOrWhiteSpace($script:WinGetExePath)) {
        throw 'winget.exe could not be located.'
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $script:WinGetExePath
    # Unattended run: winget must never wait for input
    $psi.Arguments              = "$Arguments --disable-interactivity"
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()

    # Both pipes are read concurrently: reading them one after the other blocks as soon as winget
    # fills the buffer of the pipe that is not being read at that moment.
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = $false
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        $timedOut = $true
        Write-WorkerLog -Message "winget.exe did not finish within $TimeoutSeconds s (PID $($proc.Id)) - terminating the process tree. Args: $Arguments" -Level 'ERROR'
        Stop-WorkerProcessTree -ProcessId $proc.Id
        $null = $proc.WaitForExit(15000)
    }

    $stdout = Get-WorkerStreamResult -ReadTask $stdoutTask -StreamName 'stdout'
    $stderr = Get-WorkerStreamResult -ReadTask $stderrTask -StreamName 'stderr'
    $exitCode = if ($timedOut) { -1 } else { $proc.ExitCode }
    $proc.Dispose()

    return [PSCustomObject]@{
        ExitCode = $exitCode
        StdOut   = $stdout
        StdErr   = $stderr
        TimedOut = $timedOut
    }
}

function ConvertFrom-WinGetExitCode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Int32]$ExitCode,

        [Parameter(Mandatory = $false)]
        [System.Boolean]$TimedOut = $false
    )

    if ($TimedOut) {
        return [PSCustomObject]@{ Outcome = 'Failed'; RebootRequired = $false; Name = 'TIMEOUT' }
    }

    $key = $ExitCode.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    if ($script:WinGetExitCodeMap.ContainsKey($key)) {
        $entry = $script:WinGetExitCodeMap[$key]
        return [PSCustomObject]@{
            Outcome        = [string]$entry.Outcome
            RebootRequired = [bool]$entry.RebootRequired
            Name           = [string]$entry.Name
        }
    }

    return [PSCustomObject]@{ Outcome = 'Failed'; RebootRequired = $false; Name = 'UNKNOWN' }
}

function New-WinGetOperationResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Boolean]$Success,

        # Installed, Updated, AlreadyUpToDate, Deferred, Failed (plus the Skipped* values of the callers)
        [Parameter(Mandatory = $true)]
        [System.String]$Action,

        [Parameter(Mandatory = $false)]
        [System.Boolean]$RebootRequired = $false
    )

    return [PSCustomObject]@{
        Success        = $Success
        Action         = $Action
        RebootRequired = $RebootRequired
    }
}

function ConvertTo-WinGetOperationResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Object]$CliResult,

        [Parameter(Mandatory = $true)]
        [System.String]$Id,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Installed', 'Updated')]
        [System.String]$SuccessAction,

        [Parameter(Mandatory = $true)]
        [ValidateSet('install', 'upgrade')]
        [System.String]$Verb
    )

    $mapped   = ConvertFrom-WinGetExitCode -ExitCode ([int]$CliResult.ExitCode) -TimedOut ([bool]$CliResult.TimedOut)
    $codeText = 'ExitCode={0} / 0x{1:X8} / {2}' -f $CliResult.ExitCode, ([int]$CliResult.ExitCode), $mapped.Name

    switch ($mapped.Outcome) {
        'Success' {
            if ($mapped.RebootRequired) {
                Write-WorkerLog -Message "CLI $Verb succeeded: $Id ($codeText) - a restart is required to finish the installation." -Level 'WARN'
            }
            else {
                Write-WorkerLog -Message "CLI $Verb succeeded: $Id ($codeText)"
            }
            return (New-WinGetOperationResult -Success $true -Action $SuccessAction -RebootRequired $mapped.RebootRequired)
        }
        'UpToDate' {
            Write-WorkerLog -Message "CLI $Verb for '$Id': nothing to do ($codeText) - treating as up to date."
            return (New-WinGetOperationResult -Success $true -Action 'AlreadyUpToDate')
        }
        'Deferred' {
            Write-WorkerLog -Message "CLI $Verb for '$Id' deferred ($codeText) - package or files are in use, the next run retries." -Level 'WARN'
            return (New-WinGetOperationResult -Success $true -Action 'Deferred')
        }
    }

    $excerpt = (([string]$CliResult.StdOut + "`n" + [string]$CliResult.StdErr).Trim())
    if ($excerpt.Length -gt 2000) {
        $excerpt = $excerpt.Substring($excerpt.Length - 2000)
    }
    $excerpt = [regex]::Replace($excerpt, '\s*[\r\n]+\s*', ' | ')

    Write-WorkerLog -Message "CLI $Verb failed for '$Id' ($codeText). Output: $excerpt" -Level 'ERROR'
    return (New-WinGetOperationResult -Success $false -Action 'Failed')
}

function Get-CliScopeArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.String]$RequestedScope = 'System'
    )

    switch ($RequestedScope) {
        'System'          { return '--scope machine' }
        'SystemOrUnknown' { return '--scope machine' }
        'Machine'         { return '--scope machine' }
        'User'            { return '--scope user' }
        default           { return '' }
    }
}

function ConvertFrom-WinGetCliTable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.String]$RawOutput = ''
    )

    if ([string]::IsNullOrWhiteSpace($RawOutput)) {
        return @()
    }

    # winget pads by display width: East Asian wide characters occupy two columns.
    # A filler behind each of them keeps character index and column position aligned.
    $wideChars = '[\u1100-\u115F\u2E80-\uA4CF\uAC00-\uD7A3\uF900-\uFAFF\uFE30-\uFE6F\uFF00-\uFF60\uFFE0-\uFFE6]'
    $filler    = [string][char]0xE000

    # Drop progress output overwritten by a carriage return, and empty lines
    $lines = @(
        $RawOutput -split "`r?`n" |
            ForEach-Object { ($_ -split "`r")[-1] } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { [regex]::Replace($_, $wideChars, ('$0' + $filler)) }
    )

    $results = @()
    $columns = @()

    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]

        # Column titles are localized, their order is not: Name, Id, Version, Available[, Source].
        # Every table has its own widths, so the positions are read again at each separator.
        if ($line -match '^-{10,}') {
            $columns = @([regex]::Matches($lines[$i - 1], '\S+') | ForEach-Object { $_.Index })
            continue
        }

        if ($columns.Count -lt 4 -or $line.Length -le $columns[3]) {
            continue
        }

        # A table row has a blank in front of every column, summary and hint texts usually do not
        if ($line[$columns[1] - 1] -ne ' ' -or $line[$columns[2] - 1] -ne ' ' -or $line[$columns[3] - 1] -ne ' ') {
            continue
        }

        # Package IDs contain a dot and no blanks (this also skips the header of a following table)
        $id = $line.Substring($columns[1], $columns[2] - $columns[1]).Trim()
        if ($id -notmatch '^\S+\.\S+$') {
            continue
        }
        if ($id[-1] -eq [char]0x2026) {
            Write-WorkerLog -Message "Skipping truncated package ID '$id' in winget output." -Level 'WARN'
            continue
        }

        $end = $line.Length
        if ($columns.Count -ge 5 -and $line.Length -gt $columns[4]) {
            $end = $columns[4]
        }

        $results += [PSCustomObject]@{
            Name             = $line.Substring(0, $columns[1]).Replace($filler, '').Trim()
            Id               = $id
            InstalledVersion = $line.Substring($columns[2], $columns[3] - $columns[2]).Trim()
            AvailableVersion = $line.Substring($columns[3], $end - $columns[3]).Trim()
        }
    }

    return @($results)
}

##================================================
## MARK: Package Query, Install & Upgrade
##================================================

function Test-WinGetListEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Id,

        [Parameter(Mandatory = $true)]
        [ValidateSet('user', 'machine')]
        [System.String]$Scope
    )

    # winget list returns a non-zero exit code if nothing matches
    $res = Invoke-WinGetCliProcess -Arguments ("list --id {0} --exact --scope {1} --source {2} --accept-source-agreements" -f $Id, $Scope, $script:WinGetSourceName) -TimeoutSeconds $script:CliQueryTimeoutSeconds
    return ($res.ExitCode -eq 0)
}

function Get-WinGetInstalledPackageScope {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Id
    )

    try {
        # A user installation is handled by the user run, even if a machine-wide copy exists too
        if (Test-WinGetListEntry -Id $Id -Scope 'user') {
            return 'User'
        }
        if (Test-WinGetListEntry -Id $Id -Scope 'machine') {
            return 'Machine'
        }
    }
    catch {
        Write-WorkerLog -Message "Could not determine the install scope of '$Id': $($_.Exception.Message)" -Level 'WARN'
    }

    return 'User'
}

function Test-WinGetPackageInstalled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Id
    )

    Initialize-WinGetBackend

    if (-not $script:UseCliFallback) {
        try {
            $srcSplat = Get-WinGetModuleSourceSplat -CommandName 'Get-WinGetPackage'
            $pkg = Get-WinGetPackage -Id $Id -MatchOption EqualsCaseInsensitive @srcSplat -ErrorAction Stop
            return ($null -ne $pkg -and @($pkg).Count -gt 0)
        }
        catch {
            Write-WorkerLog -Message "Get-WinGetPackage failed for '$Id': $_ - falling back to CLI check." -Level 'WARN'
        }
    }

    $res = Invoke-WinGetCliProcess -Arguments ("list --id {0} --exact --source {1} --accept-source-agreements" -f $Id, $script:WinGetSourceName) -TimeoutSeconds $script:CliQueryTimeoutSeconds
    return ($res.ExitCode -eq 0 -and ($res.StdOut -match [regex]::Escape($Id)))
}

function Get-AvailableWinGetUpdates {
    [CmdletBinding()]
    param()

    # One scan per run: Phase 1 asks once per required package, Phase 2 asks again.
    if ($null -ne $script:UpdateScanCache) {
        return @($script:UpdateScanCache)
    }

    Initialize-WinGetBackend
    $script:UpdateScanFailed = $false
    $result = $null

    if (-not $script:UseCliFallback) {
        try {
            $srcSplat = Get-WinGetModuleSourceSplat -CommandName 'Get-WinGetPackage'
            $pkgs = Get-WinGetPackage @srcSplat -ErrorAction Stop | Where-Object { $_.IsUpdateAvailable -eq $true }
            # foreach skips $null: @($null) would yield one empty entry when nothing matches
            $result = @(foreach ($p in $pkgs) {
                [PSCustomObject]@{
                    Name             = [string]$p.Name
                    Id               = [string]$p.Id
                    InstalledVersion = [string]$p.InstalledVersion
                    AvailableVersion = if (@($p.AvailableVersions).Count -gt 0) { [string]$p.AvailableVersions[0] } else { '' }
                }
            })
        }
        catch {
            Write-WorkerLog -Message "Get-WinGetPackage update scan failed: $_ - using winget.exe CLI." -Level 'WARN'
            $script:UseCliFallback = $true
        }
    }

    if ($null -eq $result) {
        $res = Invoke-WinGetCliProcess -Arguments ("upgrade --include-unknown --source {0} --accept-source-agreements" -f $script:WinGetSourceName) -TimeoutSeconds $script:CliQueryTimeoutSeconds

        # 0 = scan completed (also without updates); 0x8A150014 NO_APPLICATIONS_FOUND = nothing installed from this source
        if ($res.TimedOut -or ($res.ExitCode -ne 0 -and $res.ExitCode -ne -1978335212)) {
            $script:UpdateScanFailed = $true
            $excerpt = [regex]::Replace(([string]$res.StdOut + ' ' + [string]$res.StdErr).Trim(), '\s*[\r\n]+\s*', ' | ')
            if ($excerpt.Length -gt 1000) {
                $excerpt = $excerpt.Substring($excerpt.Length - 1000)
            }
            Write-WorkerLog -Message "Update scan failed (ExitCode=$($res.ExitCode), TimedOut=$($res.TimedOut)). Output: $excerpt" -Level 'ERROR'
            $result = @()
        }
        else {
            $result = @(ConvertFrom-WinGetCliTable -RawOutput $res.StdOut)
        }
    }

    # A failed scan is cached as well: every further call would only wait for the same timeout again.
    $script:UpdateScanCache = $result
    return @($result)
}

function Test-WinGetUpdateScanFailed {
    [CmdletBinding()]
    [OutputType([System.Boolean])]
    param()

    return [bool]$script:UpdateScanFailed
}

function Invoke-WinGetSingleUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Id,

        [Parameter(Mandatory = $false)]
        [System.String]$TargetScope = 'System',

        [Parameter(Mandatory = $false)]
        [System.String]$InstallerOverride = $null
    )

    Initialize-WinGetBackend

    if (-not $script:UseCliFallback) {
        try {
            $updParams = @{
                Id          = $Id
                Mode        = 'Silent'
                Force       = $true
                ErrorAction = 'Stop'
            }
            $updParams += Get-WinGetModuleSourceSplat -CommandName 'Update-WinGetPackage'
            if ($TargetScope -in @('System', 'SystemOrUnknown', 'Machine')) {
                $updParams['Scope'] = 'System'
            }
            elseif ($TargetScope -eq 'User') {
                $updParams['Scope'] = 'User'
            }
            if (-not [string]::IsNullOrWhiteSpace($InstallerOverride)) {
                $updParams['Override'] = $InstallerOverride
            }

            $out = Update-WinGetPackage @updParams
            $statusText = [string]$out.Status

            if ($statusText -eq 'Ok') {
                $rebootRequired = ($null -ne $out.PSObject.Properties['RebootRequired']) -and [bool]$out.RebootRequired
                if ($rebootRequired) {
                    Write-WorkerLog -Message "Module upgrade succeeded: $Id - a restart is required to finish the installation." -Level 'WARN'
                }
                else {
                    Write-WorkerLog -Message "Module upgrade succeeded: $Id"
                }
                return (New-WinGetOperationResult -Success $true -Action 'Updated' -RebootRequired $rebootRequired)
            }
            if ($statusText -eq 'NoApplicableUpgrade') {
                Write-WorkerLog -Message "Module reports no applicable upgrade for '$Id' - treating as up to date."
                return (New-WinGetOperationResult -Success $true -Action 'AlreadyUpToDate')
            }
            Write-WorkerLog -Message "Module upgrade returned status '$statusText' for '$Id' - trying CLI fallback." -Level 'WARN'
        }
        catch {
            Write-WorkerLog -Message "Module upgrade failed for '$Id': $_ - trying CLI fallback." -Level 'WARN'
        }
    }

    $scopeArg = Get-CliScopeArgument -RequestedScope $TargetScope
    $ovrArg   = if (-not [string]::IsNullOrWhiteSpace($InstallerOverride)) { "--override `"$InstallerOverride`"" } else { '' }
    $cliArgs  = (@("upgrade --id $Id --exact --silent --force", $scopeArg, $ovrArg, "--source $($script:WinGetSourceName) --accept-package-agreements --accept-source-agreements") |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' '

    Write-WorkerLog -Message "Running winget.exe upgrade: Id='$Id', Args='$cliArgs'"
    $res = Invoke-WinGetCliProcess -Arguments $cliArgs -TimeoutSeconds $script:CliInstallTimeoutSeconds

    return (ConvertTo-WinGetOperationResult -CliResult $res -Id $Id -SuccessAction 'Updated' -Verb 'upgrade')
}

function Invoke-WinGetPackageInstallOrUpgrade {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Id,

        [Parameter(Mandatory = $false)]
        [System.String]$TargetScope = 'System',

        [Parameter(Mandatory = $false)]
        [System.String]$PackageScope = 'System',

        [Parameter(Mandatory = $false)]
        [System.Boolean]$AllowInstall = $true,

        [Parameter(Mandatory = $false)]
        [System.String]$InstallerOverride = $null
    )

    Initialize-WinGetBackend

    if ($TargetScope -eq 'User' -and $PackageScope -in @('System', 'Machine')) {
        Write-WorkerLog -Message "Skipping required package '$Id' in User run (PackageScope='$PackageScope')."
        return (New-WinGetOperationResult -Success $true -Action 'SkippedSystemScope')
    }

    $isInstalled = Test-WinGetPackageInstalled -Id $Id

    if ($isInstalled) {
        if ($TargetScope -eq 'User') {
            $instScope = Get-WinGetInstalledPackageScope -Id $Id
            if ($instScope -eq 'Machine') {
                if (-not $AllowInstall) {
                    Write-WorkerLog -Message "Required package '$Id' is installed at Machine scope; treating as AlreadyUpToDate for User PostTasks (InstallIfMissing is disabled)."
                    return (New-WinGetOperationResult -Success $true -Action 'AlreadyUpToDate')
                }
                Write-WorkerLog -Message "Skipping required package '$Id' in User run (installed scope is 'Machine')."
                return (New-WinGetOperationResult -Success $true -Action 'SkippedMachineScope')
            }
        }

        $availList = @(Get-AvailableWinGetUpdates)
        if (Test-WinGetUpdateScanFailed) {
            Write-WorkerLog -Message "Cannot tell whether required package '$Id' needs an update: the update scan failed." -Level 'ERROR'
            return (New-WinGetOperationResult -Success $false -Action 'Failed')
        }

        $hasUpdate = @($availList | Where-Object { $_.Id -eq $Id }).Count -gt 0
        if (-not $hasUpdate) {
            Write-WorkerLog -Message "Required package '$Id' is already installed and up to date."
            return (New-WinGetOperationResult -Success $true -Action 'AlreadyUpToDate')
        }

        $effectiveScope = if (-not [string]::IsNullOrWhiteSpace($PackageScope)) { $PackageScope } else { $TargetScope }
        return (Invoke-WinGetSingleUpdate -Id $Id -TargetScope $effectiveScope -InstallerOverride $InstallerOverride)
    }

    if (-not $AllowInstall) {
        if ($TargetScope -eq 'User') {
            $instScope = Get-WinGetInstalledPackageScope -Id $Id
            if ($instScope -eq 'Machine') {
                Write-WorkerLog -Message "Required package '$Id' is installed at Machine scope; treating as AlreadyUpToDate for User PostTasks (InstallIfMissing is disabled)."
                return (New-WinGetOperationResult -Success $true -Action 'AlreadyUpToDate')
            }
        }

        Write-WorkerLog -Message "Required package '$Id' is not installed and InstallIfMissing is disabled."
        return (New-WinGetOperationResult -Success $true -Action 'SkippedNotInstalled')
    }

    $effectiveInstallScope = if (-not [string]::IsNullOrWhiteSpace($PackageScope)) { $PackageScope } else { $TargetScope }
    $scopeArg = Get-CliScopeArgument -RequestedScope $effectiveInstallScope
    $ovrArg   = if (-not [string]::IsNullOrWhiteSpace($InstallerOverride)) { "--override `"$InstallerOverride`"" } else { '' }
    $cliArgs  = (@("install --id $Id --exact --silent", $scopeArg, $ovrArg, "--source $($script:WinGetSourceName) --accept-package-agreements --accept-source-agreements") |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' '

    Write-WorkerLog -Message "Installing missing required package via winget.exe: Id='$Id', Args='$cliArgs'"
    $res = Invoke-WinGetCliProcess -Arguments $cliArgs -TimeoutSeconds $script:CliInstallTimeoutSeconds

    return (ConvertTo-WinGetOperationResult -CliResult $res -Id $Id -SuccessAction 'Installed' -Verb 'install')
}

##================================================
## MARK: PostTasks (Shortcuts, Files, Directories, Registry)
##================================================

function Expand-WorkerEnvironmentPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PathValue
    )

    $expanded = [System.Environment]::ExpandEnvironmentVariables($PathValue.Trim())

    $expanded = [regex]::Replace($expanded, '\$env:([A-Za-z0-9_]+)', {
        param($match)
        $varName = $match.Groups[1].Value
        $envVal  = [System.Environment]::GetEnvironmentVariable($varName)
        if ($null -ne $envVal) { $envVal } else { $match.Value }
    })

    return $expanded
}

function Remove-DesktopShortcutsByPattern {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.String]$NamePattern
    )

    $desktopRoots = @()
    $isSystem = ([System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)

    if ($isSystem) {
        $publicDesktop = Join-Path -Path $env:Public -ChildPath 'Desktop'
        if (Test-Path -LiteralPath $publicDesktop -PathType Container) {
            $desktopRoots += $publicDesktop
        }
    }
    else {
        $userDesktop = [Environment]::GetFolderPath('Desktop')
        if (-not [string]::IsNullOrWhiteSpace($userDesktop) -and (Test-Path -LiteralPath $userDesktop -PathType Container)) {
            $desktopRoots += $userDesktop
        }
    }

    foreach ($deskDir in $desktopRoots) {
        $allLnk  = @(Get-ChildItem -LiteralPath $deskDir -Filter '*.lnk' -File -ErrorAction SilentlyContinue)
        $matched = @($allLnk | Where-Object { $_.BaseName -like $NamePattern -or $_.Name -like $NamePattern })

        foreach ($lnk in $matched) {
            try {
                Remove-Item -LiteralPath $lnk.FullName -Force -ErrorAction Stop
                Write-WorkerLog -Message "Removed desktop shortcut '$($lnk.FullName)' for '$PackageId'."
            }
            catch {
                Write-WorkerLog -Message "Failed to remove desktop shortcut '$($lnk.FullName)' for '$PackageId': $_" -Level 'WARN'
            }
        }

        Write-WorkerLog -Message "PostTask RemoveDesktopShortcuts for '$PackageId' in '$deskDir' (Pattern='$NamePattern'): $($allLnk.Count) .lnk found, $($matched.Count) matched."
    }
}

function Invoke-PostTaskCopyFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Object]$TaskSpec
    )

    $rawSource = if ($TaskSpec.PSObject.Properties['SourcePath']) { [string]$TaskSpec.SourcePath } else { '' }
    $rawDest   = if ($TaskSpec.PSObject.Properties['DestinationPath']) { [string]$TaskSpec.DestinationPath } else { '' }

    if ([string]::IsNullOrWhiteSpace($rawSource) -or [string]::IsNullOrWhiteSpace($rawDest)) {
        Write-WorkerLog -Message "PostTask CopyFile for '$PackageId' skipped: SourcePath or DestinationPath is missing." -Level 'WARN'
        return
    }

    $overwrite = $true
    if ($TaskSpec.PSObject.Properties['Overwrite'] -and ($null -ne $TaskSpec.Overwrite)) {
        $overwrite = ConvertTo-ConfigBoolean -Value $TaskSpec.Overwrite -Fallback $false -Name "PostTask Overwrite ($PackageId)"
    }

    $sourceResolved = Expand-WorkerEnvironmentPath -PathValue $rawSource
    $destResolved   = Expand-WorkerEnvironmentPath -PathValue $rawDest

    if (-not (Test-Path -LiteralPath $sourceResolved -PathType Leaf)) {
        Write-WorkerLog -Message "PostTask CopyFile for '$PackageId' skipped: source file not found at '$sourceResolved'." -Level 'WARN'
        return
    }

    $destParent = Split-Path -Path $destResolved -Parent
    if ([string]::IsNullOrWhiteSpace($destParent)) {
        Write-WorkerLog -Message "PostTask CopyFile for '$PackageId' skipped: DestinationPath '$destResolved' must include a directory path." -Level 'WARN'
        return
    }

    if ((Test-Path -LiteralPath $destResolved -PathType Leaf) -and (-not $overwrite)) {
        Write-WorkerLog -Message "PostTask CopyFile for '$PackageId': target '$destResolved' already exists and Overwrite is False - keeping existing file."
        return
    }

    if (-not (Test-Path -LiteralPath $destParent -PathType Container)) {
        New-Item -Path $destParent -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    Copy-Item -LiteralPath $sourceResolved -Destination $destResolved -Force:$overwrite -ErrorAction Stop
    Write-WorkerLog -Message "PostTask CopyFile for '$PackageId' succeeded: '$sourceResolved' -> '$destResolved' (Overwrite=$overwrite)."
}

function Invoke-PostTaskCopyDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Object]$TaskSpec
    )

    $rawSource = if ($TaskSpec.PSObject.Properties['SourcePath']) { [string]$TaskSpec.SourcePath } else { '' }
    $rawDest   = if ($TaskSpec.PSObject.Properties['DestinationPath']) { [string]$TaskSpec.DestinationPath } else { '' }

    if ([string]::IsNullOrWhiteSpace($rawSource) -or [string]::IsNullOrWhiteSpace($rawDest)) {
        Write-WorkerLog -Message "PostTask CopyDirectory for '$PackageId' skipped: SourcePath or DestinationPath is missing." -Level 'WARN'
        return
    }

    $overwrite = $true
    if ($TaskSpec.PSObject.Properties['Overwrite'] -and ($null -ne $TaskSpec.Overwrite)) {
        $overwrite = ConvertTo-ConfigBoolean -Value $TaskSpec.Overwrite -Fallback $false -Name "PostTask Overwrite ($PackageId)"
    }

    $sourceResolved = (Expand-WorkerEnvironmentPath -PathValue $rawSource).TrimEnd('\')
    $destResolved   = (Expand-WorkerEnvironmentPath -PathValue $rawDest).TrimEnd('\')

    if (-not (Test-Path -LiteralPath $sourceResolved -PathType Container)) {
        Write-WorkerLog -Message "PostTask CopyDirectory for '$PackageId' skipped: source directory not found at '$sourceResolved'." -Level 'WARN'
        return
    }

    $blockedTargets = @(
        'C:',
        $env:SystemRoot.TrimEnd('\'),
        $env:ProgramFiles.TrimEnd('\'),
        ${env:ProgramFiles(x86)}.TrimEnd('\'),
        $env:ProgramData.TrimEnd('\')
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

    if ($blockedTargets -contains $destResolved) {
        Write-WorkerLog -Message "PostTask CopyDirectory for '$PackageId' blocked: unsafe root destination '$destResolved'." -Level 'ERROR'
        return
    }

    if (-not (Test-Path -LiteralPath $destResolved -PathType Container)) {
        New-Item -Path $destResolved -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    if ($overwrite) {
        $sourceWildcard = Join-Path -Path $sourceResolved -ChildPath '*'
        Copy-Item -Path $sourceWildcard -Destination $destResolved -Recurse -Force -ErrorAction Stop
    }
    else {
        Get-ChildItem -LiteralPath $sourceResolved -Recurse -Force -ErrorAction Stop | ForEach-Object {
            $relativePath = $_.FullName.Substring($sourceResolved.Length).TrimStart('\')
            $targetItem   = Join-Path -Path $destResolved -ChildPath $relativePath

            if ($_.PSIsContainer) {
                if (-not (Test-Path -LiteralPath $targetItem -PathType Container)) {
                    New-Item -Path $targetItem -ItemType Directory -Force -ErrorAction Stop | Out-Null
                }
            }
            else {
                if (-not (Test-Path -LiteralPath $targetItem -PathType Leaf)) {
                    $parentDir = Split-Path -Path $targetItem -Parent
                    if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
                        New-Item -Path $parentDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
                    }
                    Copy-Item -LiteralPath $_.FullName -Destination $targetItem -ErrorAction Stop
                }
            }
        }
    }

    Write-WorkerLog -Message "PostTask CopyDirectory for '$PackageId' succeeded: '$sourceResolved' -> '$destResolved' (Overwrite=$overwrite)."
}

function Resolve-SafePostTaskDeletePath {
    <#
    .SYNOPSIS
        Safety net for DeleteFile / DeleteDirectory: returns the normalized absolute path, or $null if the
        target must not be deleted (the reason is logged as ERROR).

    .DESCRIPTION
        Blocks wildcards, relative and 8.3 short paths, the Windows directory, program, data and profile
        roots (the path itself and every folder above them), the profile folders below C:\Users, paths less
        than two levels below the drive or share root, and reparse points (junctions, symlinks) on the
        target, inside the target and on the parents below the closest protected root.
    #>
    [CmdletBinding()]
    [OutputType([System.String])]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.String]$TaskType,

        [Parameter(Mandatory = $true)]
        [System.String]$Path,

        [Parameter(Mandatory = $true)]
        [ValidateSet('File', 'Directory')]
        [System.String]$ItemType
    )

    $Path = $Path.Trim().Replace('/', '\')

    $deny = {
        param([System.String]$Reason)
        Write-WorkerLog -Message "PostTask $TaskType for '$PackageId' blocked: $Reason (Path='$Path')." -Level 'ERROR'
    }

    if ($Path.IndexOfAny([char[]]@('*', '?')) -ge 0) {
        & $deny 'wildcards are not allowed'
        return $null
    }
    if ($Path -match '~\d') {
        & $deny 'short (8.3) path names are not allowed'
        return $null
    }
    if ($Path -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\?.][^\\]*\\[^\\]+)') {
        & $deny 'only absolute drive or UNC paths are allowed'
        return $null
    }

    try {
        $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    }
    catch {
        & $deny "path is invalid ($($_.Exception.Message))"
        return $null
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    $usersRoot = $null
    if (-not [string]::IsNullOrWhiteSpace($env:SystemDrive)) {
        $usersRoot = "$($env:SystemDrive)\Users"
    }

    $systemRoot = $null
    if (-not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
        $systemRoot = [System.IO.Path]::GetFullPath($env:SystemRoot).TrimEnd('\')
    }

    $protectedRoots = New-Object 'System.Collections.Generic.List[string]'
    $candidates = @(
        $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData,
        $env:Public, $env:UserProfile, $env:AppData, $env:LocalAppData, $env:TEMP, $env:TMP, $usersRoot
    )
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        try {
            $protectedRoots.Add([System.IO.Path]::GetFullPath($candidate).TrimEnd('\'))
        }
        catch { }
    }

    # The path itself or one of its parents is a protected root
    foreach ($root in $protectedRoots) {
        if ($root.Equals($full, $comparison) -or $root.StartsWith($full + '\', $comparison)) {
            & $deny "path is, or contains, the protected location '$root'"
            return $null
        }
    }

    if ($null -ne $systemRoot -and $full.StartsWith($systemRoot + '\', $comparison)) {
        & $deny 'path is inside the Windows directory'
        return $null
    }

    if ($null -ne $usersRoot) {
        $parentOfTarget = [System.IO.Path]::GetDirectoryName($full)
        if ($null -ne $parentOfTarget -and $parentOfTarget.TrimEnd('\').Equals($usersRoot, $comparison)) {
            & $deny 'path is a user profile root'
            return $null
        }
    }

    $rootPart = [System.IO.Path]::GetPathRoot($full).TrimEnd('\')
    $relative = $full.Substring([Math]::Min($rootPart.Length, $full.Length)).Trim('\')
    $depth    = if ($relative.Length -eq 0) { 0 } else { @($relative.Split('\')).Count }
    if ($depth -lt 2) {
        & $deny 'path must be at least two levels below the drive or share root'
        return $null
    }

    # Reparse points: a recursive delete must never be redirected to another location
    try {
        $exists = if ($ItemType -eq 'Directory') {
            Test-Path -LiteralPath $full -PathType Container
        }
        else {
            Test-Path -LiteralPath $full -PathType Leaf
        }

        if ($exists) {
            $reparse = [System.IO.FileAttributes]::ReparsePoint

            if ($ItemType -eq 'Directory') {
                $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
                if (($item.Attributes -band $reparse) -ne 0) {
                    & $deny 'target is a reparse point (junction or symbolic link)'
                    return $null
                }

                $nested = Get-ChildItem -LiteralPath $full -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue |
                    Select-Object -First 1
                if ($null -ne $nested) {
                    & $deny "target contains the reparse point '$($nested.FullName)'"
                    return $null
                }
            }

            $cursor = [System.IO.Path]::GetDirectoryName($full)
            while (-not [string]::IsNullOrEmpty($cursor)) {
                $cursor = $cursor.TrimEnd('\')
                if ($cursor.Length -le $rootPart.Length) { break }

                $isProtectedBase = $false
                foreach ($root in $protectedRoots) {
                    if ($root.Equals($cursor, $comparison)) { $isProtectedBase = $true; break }
                }
                if ($isProtectedBase) { break }

                $parentItem = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
                if (($parentItem.Attributes -band $reparse) -ne 0) {
                    & $deny "parent folder '$cursor' is a reparse point (junction or symbolic link)"
                    return $null
                }

                $cursor = [System.IO.Path]::GetDirectoryName($cursor)
            }
        }
    }
    catch {
        & $deny "the target could not be inspected ($($_.Exception.Message))"
        return $null
    }

    return $full
}

function Invoke-PostTaskDeleteFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Object]$TaskSpec
    )

    $rawPath = if ($TaskSpec.PSObject.Properties['Path'] -and (-not [string]::IsNullOrWhiteSpace([string]$TaskSpec.Path))) {
        [string]$TaskSpec.Path
    }
    elseif ($TaskSpec.PSObject.Properties['TargetPath']) {
        [string]$TaskSpec.TargetPath
    }
    else {
        ''
    }

    if ([string]::IsNullOrWhiteSpace($rawPath)) {
        Write-WorkerLog -Message "PostTask DeleteFile for '$PackageId' skipped: Path is missing." -Level 'WARN'
        return
    }

    $resolvedPath = Resolve-SafePostTaskDeletePath -PackageId $PackageId -TaskType 'DeleteFile' -Path (Expand-WorkerEnvironmentPath -PathValue $rawPath) -ItemType 'File'
    if ([string]::IsNullOrEmpty($resolvedPath)) {
        return
    }

    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) {
        Write-WorkerLog -Message "PostTask DeleteFile for '$PackageId': target file not found at '$resolvedPath' - skipping."
        return
    }

    Remove-Item -LiteralPath $resolvedPath -Force -ErrorAction Stop
    Write-WorkerLog -Message "PostTask DeleteFile for '$PackageId' succeeded: removed '$resolvedPath'."
}

function Invoke-PostTaskDeleteDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Object]$TaskSpec
    )

    $rawPath = if ($TaskSpec.PSObject.Properties['Path'] -and (-not [string]::IsNullOrWhiteSpace([string]$TaskSpec.Path))) {
        [string]$TaskSpec.Path
    }
    elseif ($TaskSpec.PSObject.Properties['TargetPath']) {
        [string]$TaskSpec.TargetPath
    }
    else {
        ''
    }

    if ([string]::IsNullOrWhiteSpace($rawPath)) {
        Write-WorkerLog -Message "PostTask DeleteDirectory for '$PackageId' skipped: Path is missing." -Level 'WARN'
        return
    }

    $resolvedPath = Resolve-SafePostTaskDeletePath -PackageId $PackageId -TaskType 'DeleteDirectory' -Path (Expand-WorkerEnvironmentPath -PathValue $rawPath) -ItemType 'Directory'
    if ([string]::IsNullOrEmpty($resolvedPath)) {
        return
    }

    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Container)) {
        Write-WorkerLog -Message "PostTask DeleteDirectory for '$PackageId': target directory not found at '$resolvedPath' - skipping."
        return
    }

    Remove-Item -LiteralPath $resolvedPath -Recurse -Force -ErrorAction Stop
    Write-WorkerLog -Message "PostTask DeleteDirectory for '$PackageId' succeeded: removed '$resolvedPath'."
}

function Invoke-PostTaskSetRegistryValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $true)]
        [System.Object]$TaskSpec
    )

    $rawHive      = if ($TaskSpec.PSObject.Properties['Hive']) { ([string]$TaskSpec.Hive).Trim() } else { '' }
    $rawKeyPath   = if ($TaskSpec.PSObject.Properties['KeyPath']) { ([string]$TaskSpec.KeyPath).Trim() } else { '' }
    $rawValueName = if ($TaskSpec.PSObject.Properties['ValueName']) { [string]$TaskSpec.ValueName } else { '' }
    $hasValueProp = $TaskSpec.PSObject.Properties['Value'] -and ($null -ne $TaskSpec.Value)
    $rawValue     = if ($hasValueProp) { $TaskSpec.Value } else { '' }
    $rawValueType = if ($TaskSpec.PSObject.Properties['ValueType'] -and (-not [string]::IsNullOrWhiteSpace([string]$TaskSpec.ValueType))) {
        ([string]$TaskSpec.ValueType).Trim()
    }
    else {
        'String'
    }

    if ([string]::IsNullOrWhiteSpace($rawHive) -or [string]::IsNullOrWhiteSpace($rawKeyPath) -or [string]::IsNullOrWhiteSpace($rawValueName)) {
        Write-WorkerLog -Message "PostTask SetRegistryValue for '$PackageId' skipped: Hive, KeyPath, or ValueName is missing." -Level 'WARN'
        return
    }

    $regHiveEnum = switch -Regex ($rawHive) {
        '^(HKLM|HKEY_LOCAL_MACHINE)$' { [Microsoft.Win32.RegistryHive]::LocalMachine }
        '^(HKCU|HKEY_CURRENT_USER)$' { [Microsoft.Win32.RegistryHive]::CurrentUser }
        default { $null }
    }

    if ($null -eq $regHiveEnum) {
        Write-WorkerLog -Message "PostTask SetRegistryValue for '$PackageId' skipped: unsupported Hive '$rawHive' (use HKLM or HKCU)." -Level 'WARN'
        return
    }

    $isAdmin = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($regHiveEnum -eq [Microsoft.Win32.RegistryHive]::LocalMachine -and (-not $isAdmin)) {
        Write-WorkerLog -Message "PostTask SetRegistryValue for '$PackageId' skipped: writing to HKLM requires administrative privileges (current context is non-admin)." -Level 'WARN'
        return
    }

    $cleanSubKey = $rawKeyPath.TrimStart('\')

    $typedValue = switch ($rawValueType) {
        'DWord' {
            [int][System.Convert]::ToInt32([string]$rawValue)
        }
        'QWord' {
            [long][System.Convert]::ToInt64([string]$rawValue)
        }
        'ExpandString' {
            Expand-WorkerEnvironmentPath -PathValue ([string]$rawValue)
        }
        'MultiString' {
            $rawItems = if ($rawValue -is [System.Array]) {
                @($rawValue)
            }
            else {
                @(([string]$rawValue) -split '\|')
            }

            $cleanItems = New-Object 'System.Collections.Generic.List[string]'
            foreach ($entry in $rawItems) {
                $strEntry = ([string]$entry).Trim()
                if (-not [string]::IsNullOrWhiteSpace($strEntry)) {
                    $cleanItems.Add($strEntry)
                }
            }

            [string[]]$arr = $cleanItems.ToArray()
            $arr
        }
        default {
            [string]$rawValue
        }
    }

    if ($rawValueType -eq 'MultiString') {
        $multiArr = [string[]]@($typedValue)
        if ($multiArr.Length -eq 0) {
            Write-WorkerLog -Message "PostTask SetRegistryValue for '$PackageId' skipped: MultiString '$rawValueName' has no non-empty entries." -Level 'WARN'
            return
        }
        $typedValue = $multiArr
    }

    $kindMap = @{
        'String'       = [Microsoft.Win32.RegistryValueKind]::String
        'ExpandString' = [Microsoft.Win32.RegistryValueKind]::ExpandString
        'DWord'        = [Microsoft.Win32.RegistryValueKind]::DWord
        'QWord'        = [Microsoft.Win32.RegistryValueKind]::QWord
        'MultiString'  = [Microsoft.Win32.RegistryValueKind]::MultiString
    }

    $regKind = if ($kindMap.ContainsKey($rawValueType)) {
        $kindMap[$rawValueType]
    }
    else {
        [Microsoft.Win32.RegistryValueKind]::String
    }

    $regView = if ([Environment]::Is64BitOperatingSystem) {
        [Microsoft.Win32.RegistryView]::Registry64
    }
    else {
        [Microsoft.Win32.RegistryView]::Default
    }

    $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($regHiveEnum, $regView)
    try {
        $subKey = $baseKey.CreateSubKey($cleanSubKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree)
        if ($null -eq $subKey) {
            throw "CreateSubKey returned null for '$rawHive\$cleanSubKey'."
        }
        try {
            $subKey.SetValue($rawValueName, $typedValue, $regKind)
        }
        finally {
            $subKey.Dispose()
        }
    }
    finally {
        $baseKey.Dispose()
    }

    Write-WorkerLog -Message "PostTask SetRegistryValue for '$PackageId' succeeded: '$rawHive\$cleanSubKey' [$rawValueName] ($regKind)."
}

function Invoke-RequiredPackagePostTasks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$PackageId,

        [Parameter(Mandatory = $false)]
        [System.Object[]]$PostTasks = @()
    )

    foreach ($task in @($PostTasks)) {
        if ($null -eq $task) { continue }
        $taskType = if ($task.PSObject.Properties['Type']) { [string]$task.Type } else { '' }

        try {
            switch ($taskType) {
                'RemoveDesktopShortcuts' {
                    $pattern = if ($task.PSObject.Properties['NamePattern']) { [string]$task.NamePattern } else { '' }
                    if (-not [string]::IsNullOrWhiteSpace($pattern)) {
                        Remove-DesktopShortcutsByPattern -PackageId $PackageId -NamePattern $pattern
                    }
                }
                'CopyFile' {
                    Invoke-PostTaskCopyFile -PackageId $PackageId -TaskSpec $task
                }
                'CopyDirectory' {
                    Invoke-PostTaskCopyDirectory -PackageId $PackageId -TaskSpec $task
                }
                'DeleteFile' {
                    Invoke-PostTaskDeleteFile -PackageId $PackageId -TaskSpec $task
                }
                'DeleteDirectory' {
                    Invoke-PostTaskDeleteDirectory -PackageId $PackageId -TaskSpec $task
                }
                'SetRegistryValue' {
                    Invoke-PostTaskSetRegistryValue -PackageId $PackageId -TaskSpec $task
                }
                default {
                    Write-WorkerLog -Message "Unknown PostTask type '$taskType' for '$PackageId' - skipping." -Level 'WARN'
                }
            }
        }
        catch {
            Write-WorkerLog -Message "PostTask '$taskType' failed for '$PackageId': $_" -Level 'ERROR'
        }
    }
}
