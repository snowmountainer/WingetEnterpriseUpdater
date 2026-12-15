<#
.SYNOPSIS
    WinGet Worker module for Snowmountainer Winget Enterprise Updater (PowerShell 5.1).

.DESCRIPTION
    Dot-sourced by Core-Orchestrator.ps1 (and uses its ConvertTo-ConfigBoolean). Provides WinGet query, installation, and upgrade
    functions using Microsoft.WinGet.Client with automatic fallback to winget.exe CLI when
    running under NT AUTHORITY\SYSTEM or when WinRT Out-Of-Process COM activation is blocked.
    Also provides declarative PostTask handlers: RemoveDesktopShortcuts, CopyFile,
    CopyDirectory, DeleteFile, DeleteDirectory, and SetRegistryValue.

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

function Invoke-WinGetCliProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Arguments
    )

    if ([string]::IsNullOrWhiteSpace($script:WinGetExePath)) {
        $script:WinGetExePath = Resolve-WinGetExecutablePath
    }
    if ([string]::IsNullOrWhiteSpace($script:WinGetExePath)) {
        throw 'winget.exe could not be located.'
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $script:WinGetExePath
    $psi.Arguments              = $Arguments
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()

    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()

    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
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
    $res = Invoke-WinGetCliProcess -Arguments ("list --id {0} --exact --scope {1} --accept-source-agreements" -f $Id, $Scope)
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
            $pkg = Get-WinGetPackage -Id $Id -MatchOption EqualsCaseInsensitive -ErrorAction Stop
            return ($null -ne $pkg -and @($pkg).Count -gt 0)
        }
        catch {
            Write-WorkerLog -Message "Get-WinGetPackage failed for '$Id': $_ - falling back to CLI check." -Level 'WARN'
        }
    }

    $res = Invoke-WinGetCliProcess -Arguments ("list --id {0} --exact --accept-source-agreements" -f $Id)
    return ($res.ExitCode -eq 0 -and ($res.StdOut -match [regex]::Escape($Id)))
}

function Get-AvailableWinGetUpdates {
    [CmdletBinding()]
    param()

    Initialize-WinGetBackend

    if (-not $script:UseCliFallback) {
        try {
            $pkgs = Get-WinGetPackage -ErrorAction Stop | Where-Object { $_.IsUpdateAvailable -eq $true }
            $mapped = foreach ($p in @($pkgs)) {
                [PSCustomObject]@{
                    Name             = [string]$p.Name
                    Id               = [string]$p.Id
                    InstalledVersion = [string]$p.InstalledVersion
                    AvailableVersion = if (@($p.AvailableVersions).Count -gt 0) { [string]$p.AvailableVersions[0] } else { '' }
                }
            }
            return @($mapped)
        }
        catch {
            Write-WorkerLog -Message "Get-WinGetPackage update scan failed: $_ - using winget.exe CLI." -Level 'WARN'
            $script:UseCliFallback = $true
        }
    }

    $res = Invoke-WinGetCliProcess -Arguments 'upgrade --include-unknown --accept-source-agreements'
    return @(ConvertFrom-WinGetCliTable -RawOutput $res.StdOut)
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
            if ($out.Status -eq 'Ok') {
                Write-WorkerLog -Message "Module upgrade succeeded: $Id"
                return [PSCustomObject]@{ Success = $true; Action = 'Updated' }
            }
            Write-WorkerLog -Message "Module upgrade returned status '$($out.Status)' for '$Id' - trying CLI fallback." -Level 'WARN'
        }
        catch {
            Write-WorkerLog -Message "Module upgrade failed for '$Id': $_ - trying CLI fallback." -Level 'WARN'
        }
    }

    $scopeArg = Get-CliScopeArgument -RequestedScope $TargetScope
    $ovrArg   = if (-not [string]::IsNullOrWhiteSpace($InstallerOverride)) { "--override `"$InstallerOverride`"" } else { '' }
    $cliArgs  = (@("upgrade --id $Id --exact --silent --force", $scopeArg, $ovrArg, '--accept-package-agreements --accept-source-agreements') |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' '

    Write-WorkerLog -Message "Running winget.exe upgrade: Id='$Id', Args='$cliArgs'"
    $res = Invoke-WinGetCliProcess -Arguments $cliArgs

    if ($res.ExitCode -eq 0) {
        Write-WorkerLog -Message "CLI upgrade succeeded: $Id (ExitCode=0)"
        return [PSCustomObject]@{ Success = $true; Action = 'Updated' }
    }

    Write-WorkerLog -Message "CLI upgrade failed for '$Id' (ExitCode=$($res.ExitCode)). StdOut: $($res.StdOut.Trim())" -Level 'ERROR'
    return [PSCustomObject]@{ Success = $false; Action = 'Failed' }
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
        return [PSCustomObject]@{ Success = $true; Action = 'SkippedSystemScope' }
    }

    $isInstalled = Test-WinGetPackageInstalled -Id $Id

    if ($isInstalled) {
        if ($TargetScope -eq 'User') {
            $instScope = Get-WinGetInstalledPackageScope -Id $Id
            if ($instScope -eq 'Machine') {
                if (-not $AllowInstall) {
                    Write-WorkerLog -Message "Required package '$Id' is installed at Machine scope; treating as AlreadyUpToDate for User PostTasks (InstallIfMissing is disabled)."
                    return [PSCustomObject]@{ Success = $true; Action = 'AlreadyUpToDate' }
                }
                Write-WorkerLog -Message "Skipping required package '$Id' in User run (installed scope is 'Machine')."
                return [PSCustomObject]@{ Success = $true; Action = 'SkippedMachineScope' }
            }
        }

        $availList = Get-AvailableWinGetUpdates
        $hasUpdate = @($availList | Where-Object { $_.Id -eq $Id }).Count -gt 0

        if (-not $hasUpdate) {
            Write-WorkerLog -Message "Required package '$Id' is already installed and up to date."
            return [PSCustomObject]@{ Success = $true; Action = 'AlreadyUpToDate' }
        }

        $effectiveScope = if (-not [string]::IsNullOrWhiteSpace($PackageScope)) { $PackageScope } else { $TargetScope }
        return (Invoke-WinGetSingleUpdate -Id $Id -TargetScope $effectiveScope -InstallerOverride $InstallerOverride)
    }

    if (-not $AllowInstall) {
        if ($TargetScope -eq 'User') {
            $instScope = Get-WinGetInstalledPackageScope -Id $Id
            if ($instScope -eq 'Machine') {
                Write-WorkerLog -Message "Required package '$Id' is installed at Machine scope; treating as AlreadyUpToDate for User PostTasks (InstallIfMissing is disabled)."
                return [PSCustomObject]@{ Success = $true; Action = 'AlreadyUpToDate' }
            }
        }

        Write-WorkerLog -Message "Required package '$Id' is not installed and InstallIfMissing is disabled."
        return [PSCustomObject]@{ Success = $true; Action = 'SkippedNotInstalled' }
    }

    $effectiveInstallScope = if (-not [string]::IsNullOrWhiteSpace($PackageScope)) { $PackageScope } else { $TargetScope }
    $scopeArg = Get-CliScopeArgument -RequestedScope $effectiveInstallScope
    $ovrArg   = if (-not [string]::IsNullOrWhiteSpace($InstallerOverride)) { "--override `"$InstallerOverride`"" } else { '' }
    $cliArgs  = (@("install --id $Id --exact --silent", $scopeArg, $ovrArg, '--accept-package-agreements --accept-source-agreements') |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' '

    Write-WorkerLog -Message "Installing missing required package via winget.exe: Id='$Id', Args='$cliArgs'"
    $res = Invoke-WinGetCliProcess -Arguments $cliArgs

    if ($res.ExitCode -eq 0) {
        Write-WorkerLog -Message "CLI installation succeeded: $Id (ExitCode=0)"
        return [PSCustomObject]@{ Success = $true; Action = 'Installed' }
    }

    Write-WorkerLog -Message "CLI installation failed for '$Id' (ExitCode=$($res.ExitCode)). StdOut: $($res.StdOut.Trim())" -Level 'ERROR'
    return [PSCustomObject]@{ Success = $false; Action = 'Failed' }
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

    $resolvedPath = Expand-WorkerEnvironmentPath -PathValue $rawPath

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

    $resolvedPath = (Expand-WorkerEnvironmentPath -PathValue $rawPath).TrimEnd('\')

    $blockedTargets = @(
        'C:',
        $env:SystemRoot.TrimEnd('\'),
        $env:ProgramFiles.TrimEnd('\'),
        ${env:ProgramFiles(x86)}.TrimEnd('\'),
        $env:ProgramData.TrimEnd('\'),
        $env:AppData.TrimEnd('\'),
        $env:LocalAppData.TrimEnd('\'),
        $env:UserProfile.TrimEnd('\')
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

    if ($blockedTargets -contains $resolvedPath) {
        Write-WorkerLog -Message "PostTask DeleteDirectory for '$PackageId' blocked: unsafe root or profile destination '$resolvedPath'." -Level 'ERROR'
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
