<#
.SYNOPSIS
    Installs, repairs or removes Snowmountainer Winget Enterprise Updater (PowerShell 5.1).

.DESCRIPTION
    Install and Repair (identical and repeatable):
      - secure %ProgramData%\Snowmountainer (owner check, icacls); files with an untrusted
        owner are moved to an administrator-only quarantine folder, links are removed
      - copy Modules and PSRun to %ProgramFiles%, ADMX/ADML to %SystemRoot%\PolicyDefinitions
      - copy Microsoft.WinGet.Client for all users if the package contains it and it is missing
      - copy settings.json only if none exists
      - copy Specifications (files of the same name are overwritten)
      - register the System and User scheduled tasks
    Uninstall removes all of the above including configuration, machine logs and state. The module is
    only removed if this script installed it. Registry policies and the per-user data under
    %LocalAppData% are left in place.

    No detection keys are written.
    Log (CMTrace format): %SystemRoot%\Logs\Software\WingetEnterpriseUpdater_Deploy.log

.PARAMETER DeploymentType
    Install (default), Uninstall or Repair.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Deploy.ps1 -DeploymentType Install

.NOTES
    Exit code: 0 = success, 1 = failure (see the log).
#>

#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Uninstall', 'Repair')]
    [System.String]$DeploymentType = 'Install'
)

# A 32-bit host (e.g. the Intune Management Extension) would be redirected to
# "Program Files (x86)" and SysWOW64: start again as a 64-bit process.
if ([System.Environment]::Is64BitOperatingSystem -and -not [System.Environment]::Is64BitProcess) {
    $powershell64 = Join-Path -Path $env:SystemRoot -ChildPath 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    & $powershell64 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -DeploymentType $DeploymentType
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
Set-StrictMode -Version 1.0

##================================================
## MARK: Constants
##================================================

$AppVendor     = 'Snowmountainer'
$AppFolderName = 'WingetEnterpriseUpdater'
$ModuleName    = 'Microsoft.WinGet.Client'

$SystemTaskName = 'Snowmountainer-WingetEnterpriseUpdater-System'
$UserTaskName   = 'Snowmountainer-WingetEnterpriseUpdater-User'

# Well-known SIDs (independent of the OS language)
$SidSystem         = 'S-1-5-18'
$SidAdministrators = 'S-1-5-32-544'
$SidUsers          = 'S-1-5-32-545'
$TrustedSids       = @($SidSystem, $SidAdministrators)

$SourceFiles  = Join-Path -Path $PSScriptRoot -ChildPath 'Files'
$SourceModule = Join-Path -Path $PSScriptRoot -ChildPath "SupportFiles\$ModuleName"

$ProgramVendorDir = Join-Path -Path $env:ProgramFiles -ChildPath $AppVendor
$ProgramDir       = Join-Path -Path $ProgramVendorDir -ChildPath $AppFolderName
$DataVendorDir    = Join-Path -Path $env:ProgramData -ChildPath $AppVendor
$DataDir          = Join-Path -Path $DataVendorDir -ChildPath $AppFolderName
$QuarantineDir    = "$DataDir.quarantine"
$ConfigDir        = Join-Path -Path $DataDir -ChildPath 'Config'
$ConfigPath       = Join-Path -Path $ConfigDir -ChildPath 'settings.json'
$PolicyRegPath    = "HKLM:\SOFTWARE\Policies\$AppVendor\$AppFolderName"
# Remembers which module versions this script installed (used by Uninstall only)
$StatePath        = Join-Path -Path $ProgramDir -ChildPath 'install-state.json'
$PolicyDefDir     = Join-Path -Path $env:SystemRoot -ChildPath 'PolicyDefinitions'
$ModuleTargetRoot = Join-Path -Path $env:ProgramFiles -ChildPath "WindowsPowerShell\Modules\$ModuleName"
$LogDir           = Join-Path -Path $env:SystemRoot -ChildPath 'Logs\Software'
$LogPath          = Join-Path -Path $LogDir -ChildPath "${AppFolderName}_Deploy.log"

##================================================
## MARK: Logging (CMTrace)
##================================================

function Initialize-DeployLog {
    [CmdletBinding()]
    param()

    $null = [System.IO.Directory]::CreateDirectory($LogDir)

    if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt 5MB)) {
        Move-Item -LiteralPath $LogPath -Destination ([System.IO.Path]::ChangeExtension($LogPath, '.lo_')) -Force
    }
}

function Write-DeployLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateSet('Info', 'Warning', 'Error')]
        [System.String]$Severity = 'Info'
    )

    $type    = @{ Info = 1; Warning = 2; Error = 3 }[$Severity]
    $now     = Get-Date
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    # CMTrace expects the time zone bias in minutes (UTC = local time + bias)
    $bias    = -[int][System.TimeZoneInfo]::Local.GetUtcOffset($now).TotalMinutes

    $line = '<![LOG[{0}]LOG]!><time="{1}{2:+000;-000;+000}" date="{3}" component="{4}" context="{5}" type="{6}" thread="{7}" file="Deploy.ps1">' -f
        $Message,
        $now.ToString('HH:mm:ss.fff', $culture),
        $bias,
        $now.ToString('MM-dd-yyyy', $culture),
        $DeploymentType,
        [System.Security.Principal.WindowsIdentity]::GetCurrent().Name,
        $type,
        $PID

    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    Write-Verbose -Message $Message
}

##================================================
## MARK: File System Helpers
##================================================

function Test-ReparsePoint {
    [CmdletBinding()]
    [OutputType([System.Boolean])]
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.FileSystemInfo]$Item
    )

    return (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# Recursive delete that never follows junctions or symbolic links: only the link itself is removed.
function Remove-FileSystemItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.FileSystemInfo]$Item
    )

    if (-not (Test-ReparsePoint -Item $Item)) {
        if ($Item -is [System.IO.DirectoryInfo]) {
            foreach ($child in $Item.GetFileSystemInfos()) {
                Remove-FileSystemItem -Item $child
            }
        }
        $readOnly = [int][System.IO.FileAttributes]::ReadOnly
        if (([int]$Item.Attributes -band $readOnly) -ne 0) {
            $Item.Attributes = [System.IO.FileAttributes]([int]$Item.Attributes -bxor $readOnly)
        }
    }
    $Item.Delete()
}

function Remove-Tree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Path
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return
    }

    # A virus scanner or a process that has just ended can hold a file for a moment
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            Remove-FileSystemItem -Item $item
            break
        }
        catch {
            if ($attempt -ge 5) {
                throw
            }
            Write-DeployLog -Message "Could not remove '$Path' (attempt $attempt of 5): $($_.Exception.Message)" -Severity Warning
            Start-Sleep -Seconds 2
            $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
            if ($null -eq $item) {
                break
            }
        }
    }
    Write-DeployLog -Message "Removed '$Path'."
}

function Remove-EmptyDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Path
    )

    if ((Test-Path -LiteralPath $Path -PathType Container) -and (@(Get-ChildItem -LiteralPath $Path -Force).Count -eq 0)) {
        Remove-Item -LiteralPath $Path -Force
        Write-DeployLog -Message "Removed empty folder '$Path'."
    }
}

# Copies the content of a folder and returns nothing. Existing files are overwritten.
function Copy-Tree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Source,

        [Parameter(Mandatory = $true)]
        [System.String]$Destination
    )

    $sourceRoot = (Get-Item -LiteralPath $Source -Force).FullName.TrimEnd('\')

    foreach ($file in @(Get-ChildItem -LiteralPath $sourceRoot -Recurse -File -Force)) {
        if ($file.Name -eq '.gitkeep') { continue }

        $target = Join-Path -Path $Destination -ChildPath $file.FullName.Substring($sourceRoot.Length + 1)
        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Path $target -Parent))
        Copy-Item -LiteralPath $file.FullName -Destination $target -Force
        # Downloaded packages carry the mark of the web, which can block the module assemblies
        Unblock-File -LiteralPath $target
    }

    Write-DeployLog -Message "Copied '$sourceRoot' to '$Destination'."
}

##================================================
## MARK: Data Folder Security
##================================================

function Invoke-Icacls {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String[]]$ArgumentList
    )

    # Windows PowerShell turns redirected stderr of native tools into terminating errors
    $ErrorActionPreference = 'Continue'
    $icacls = Join-Path -Path $env:SystemRoot -ChildPath 'System32\icacls.exe'
    $output = & $icacls @ArgumentList 2>&1

    if ($LASTEXITCODE -ne 0) {
        throw "icacls $($ArgumentList -join ' ') failed with exit code ${LASTEXITCODE}: $($output -join ' ')"
    }
}

function Get-OwnerSid {
    [CmdletBinding()]
    [OutputType([System.String])]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Path
    )

    try {
        return (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    }
    catch {
        # Treated like a foreign owner
        return 'unreadable'
    }
}

# A link or file planted where one of our folders belongs is removed (never its target).
function Remove-PlantedLink {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Path
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $item -and ((Test-ReparsePoint -Item $item) -or -not $item.PSIsContainer)) {
        Write-DeployLog -Message "Removing a link or file found in place of the folder '$Path'." -Severity Warning
        $item.Delete()
    }
}

# Owner Administrators, permissions replaced: SYSTEM and Administrators full control,
# Users read and execute (not with -AdminOnly). Children inherit.
function Protect-Directory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$AdminOnly
    )

    Remove-PlantedLink -Path $Path
    $null = [System.IO.Directory]::CreateDirectory($Path)

    $owner = Get-OwnerSid -Path $Path
    if ($TrustedSids -notcontains $owner) {
        Write-DeployLog -Message "Folder '$Path' has the untrusted owner '$owner' - taking ownership." -Severity Warning
    }

    Invoke-Icacls -ArgumentList @($Path, '/setowner', "*$SidAdministrators", '/L', '/Q')
    # /reset drops all explicit entries, /inheritance:r then removes the inherited ones
    Invoke-Icacls -ArgumentList @($Path, '/reset', '/L', '/Q')
    $grants = @("*${SidSystem}:(OI)(CI)F", "*${SidAdministrators}:(OI)(CI)F")
    if (-not $AdminOnly) {
        $grants += "*${SidUsers}:(OI)(CI)RX"
    }
    Invoke-Icacls -ArgumentList (@($Path, '/inheritance:r', '/grant:r') + $grants + @('/L', '/Q'))

    if ((Test-ReparsePoint -Item (Get-Item -LiteralPath $Path -Force)) -or ($TrustedSids -notcontains (Get-OwnerSid -Path $Path))) {
        throw "Could not secure the folder '$Path'."
    }
}

# Checks everything below an already secured folder, top down.
function Protect-DirectoryContent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.DirectoryInfo]$Directory
    )

    foreach ($child in $Directory.GetFileSystemInfos()) {
        if (Test-ReparsePoint -Item $child) {
            Write-DeployLog -Message "Removing link in the data folder: '$($child.FullName)'." -Severity Warning
            $child.Delete()
            continue
        }

        $owner   = Get-OwnerSid -Path $child.FullName
        $trusted = $TrustedSids -contains $owner

        # Ownership first: from then on the former owner can no longer change the permissions
        if (-not $trusted) {
            Invoke-Icacls -ArgumentList @($child.FullName, '/setowner', "*$SidAdministrators", '/L', '/Q')
        }
        Invoke-Icacls -ArgumentList @($child.FullName, '/reset', '/L', '/Q')

        # A folder has no content of its own: taking it over is enough, its files are judged one by one
        if ($child -is [System.IO.DirectoryInfo]) {
            if (-not $trusted) {
                Write-DeployLog -Message "Took over the folder '$($child.FullName)' from the untrusted owner '$owner'." -Severity Warning
            }
            Protect-DirectoryContent -Directory $child
        }
        elseif (-not $trusted) {
            # Never just adopt such a file: a planted settings.json would become a trusted one
            Protect-Directory -Path $QuarantineDir -AdminOnly
            $target = Join-Path -Path $QuarantineDir -ChildPath ('{0}_{1}' -f [guid]::NewGuid().ToString('N'), $child.Name)
            Write-DeployLog -Message "Untrusted owner '$owner': moving '$($child.FullName)' to '$target'." -Severity Warning
            [System.IO.File]::Move($child.FullName, $target)
            Invoke-Icacls -ArgumentList @($target, '/reset', '/L', '/Q')
        }
    }
}

function Initialize-DataDirectory {
    [CmdletBinding()]
    param()

    Protect-Directory -Path $DataVendorDir
    Protect-Directory -Path $DataDir
    Protect-DirectoryContent -Directory (Get-Item -LiteralPath $DataDir -Force)

    foreach ($name in @('Config', 'Logs', 'Notifications', 'Specifications')) {
        $null = [System.IO.Directory]::CreateDirectory((Join-Path -Path $DataDir -ChildPath $name))
    }
    Write-DeployLog -Message "Data folder '$DataDir' is secured."
}

##================================================
## MARK: WinGet Client Module
##================================================

function Get-InstalledModuleVersions {
    [CmdletBinding()]
    param()

    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
        return
    }

    try {
        $state = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($entry in @($state.ModuleVersions)) {
            $version = $null
            if ([version]::TryParse([string]$entry, [ref]$version)) {
                [string]$entry
            }
        }
    }
    catch {
        Write-DeployLog -Message "Could not read '$StatePath': $($_.Exception.Message)" -Severity Warning
    }
}

# Returns the version if this run installed the module, otherwise nothing.
function Install-WinGetModule {
    [CmdletBinding()]
    param()

    $candidates = @()
    if (Test-Path -LiteralPath $SourceModule -PathType Container) {
        $candidates = @(Get-ChildItem -LiteralPath $SourceModule -Directory | Where-Object {
                $version = $null
                [version]::TryParse($_.Name, [ref]$version) -and
                (Test-Path -LiteralPath (Join-Path -Path $_.FullName -ChildPath "$ModuleName.psd1") -PathType Leaf)
            })
    }
    if ($candidates.Count -eq 0) {
        Write-DeployLog -Message "The package contains no '<version>\$ModuleName.psd1' - module not copied (without it the updater uses winget.exe)." -Severity Warning
        return
    }

    $source = $candidates | Sort-Object -Property { [version]$_.Name } -Descending | Select-Object -First 1
    $target = Join-Path -Path $ModuleTargetRoot -ChildPath $source.Name

    if (Test-Path -LiteralPath (Join-Path -Path $target -ChildPath "$ModuleName.psd1") -PathType Leaf) {
        Write-DeployLog -Message "Module $ModuleName $($source.Name) is already installed."
        return
    }

    # Staging folder: a copy that fails half way must not look like an installed module
    $staging = "$target.staging"
    Remove-Tree -Path $staging
    Remove-Tree -Path $target
    Copy-Tree -Source $source.FullName -Destination $staging
    [System.IO.Directory]::Move($staging, $target)
    Write-DeployLog -Message "Installed module $ModuleName $($source.Name)."

    return $source.Name
}

##================================================
## MARK: Configuration
##================================================

function Install-Configuration {
    [CmdletBinding()]
    param()

    $sourceConfigDir = Join-Path -Path $SourceFiles -ChildPath 'Config'

    # Reference only, always current
    $example = Join-Path -Path $sourceConfigDir -ChildPath 'settings.example.json'
    if (Test-Path -LiteralPath $example -PathType Leaf) {
        Copy-Item -LiteralPath $example -Destination (Join-Path -Path $ConfigDir -ChildPath 'settings.example.json') -Force
    }

    $packageConfig = Join-Path -Path $sourceConfigDir -ChildPath 'settings.json'
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        Write-DeployLog -Message "Keeping the existing configuration '$ConfigPath'."
    }
    elseif (Test-Path -LiteralPath $packageConfig -PathType Leaf) {
        Copy-Item -LiteralPath $packageConfig -Destination $ConfigPath
        Write-DeployLog -Message "Copied the package configuration to '$ConfigPath'."
    }
    elseif (-not (Test-Path -LiteralPath $PolicyRegPath)) {
        # The example is deliberately not used as a default: it would install and update packages
        Write-DeployLog -Message "No settings.json and no policy: every run aborts until one of them exists." -Severity Warning
    }

    $sourceSpecifications = Join-Path -Path $SourceFiles -ChildPath 'Specifications'
    if (Test-Path -LiteralPath $sourceSpecifications -PathType Container) {
        Copy-Tree -Source $sourceSpecifications -Destination (Join-Path -Path $DataDir -ChildPath 'Specifications')
    }
}

##================================================
## MARK: Scheduled Tasks
##================================================

# Same defaults and precedence as Core-Orchestrator.ps1: policy before settings.json.
# The orchestrator re-synchronizes the System triggers on every SYSTEM run.
function Get-SystemTaskSchedule {
    [CmdletBinding()]
    param()

    $time    = '07:00'
    $onLogon = $true
    $delay   = 10

    $layers = @()
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try {
            $layers += Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        catch {
            Write-DeployLog -Message "Could not parse '$ConfigPath' - the orchestrator will abort until it is fixed: $($_.Exception.Message)" -Severity Warning
        }
    }
    if (Test-Path -LiteralPath $PolicyRegPath) {
        $layers += Get-ItemProperty -LiteralPath $PolicyRegPath
    }

    # Later layers win
    foreach ($layer in $layers) {
        if ($null -eq $layer) { continue }

        if ([string]$layer.SystemTaskTime -match '^\s*([01]?\d|2[0-3]):([0-5]\d)\s*$') {
            $time = '{0:D2}:{1:D2}' -f [int]$Matches[1], [int]$Matches[2]
        }

        $text = ([string]$layer.SystemTaskOnLogon).Trim()
        if ($text -in @('true', '1'))  { $onLogon = $true }
        if ($text -in @('false', '0')) { $onLogon = $false }

        $minutes = 0
        if ($null -ne $layer.SystemTaskLogonDelayMinutes -and [int]::TryParse([string]$layer.SystemTaskLogonDelayMinutes, [ref]$minutes)) {
            $delay = [Math]::Max(0, $minutes)
        }
    }

    return [PSCustomObject]@{
        Time         = $time
        OnLogon      = $onLogon
        DelayMinutes = $delay
    }
}

function Register-UpdaterTasks {
    [CmdletBinding()]
    param()

    $powershell   = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $orchestrator = Join-Path -Path $ProgramDir -ChildPath 'Modules\Core-Orchestrator.ps1'
    $psRun        = Join-Path -Path $ProgramDir -ChildPath 'PSRun\PSRun.exe'
    $arguments    = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $orchestrator
    $schedule     = Get-SystemTaskSchedule

    $commonSettings = @{
        AllowStartIfOnBatteries    = $true
        DontStopIfGoingOnBatteries = $true
        StartWhenAvailable         = $true
        RunOnlyIfNetworkAvailable  = $true
    }

    # System task: daily, optionally also at logon
    $startAt  = [datetime]::ParseExact($schedule.Time, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    $triggers = @(New-ScheduledTaskTrigger -Daily -At $startAt)
    if ($schedule.OnLogon) {
        $logonTrigger = New-ScheduledTaskTrigger -AtLogOn
        if ($schedule.DelayMinutes -gt 0) {
            $logonTrigger.Delay = 'PT{0}M' -f $schedule.DelayMinutes
        }
        $triggers += $logonTrigger
    }

    $null = Register-ScheduledTask -TaskName $SystemTaskName -Force `
        -Action (New-ScheduledTaskAction -Execute $powershell -Argument "-WindowStyle Hidden $arguments -OverrideScope System") `
        -Trigger $triggers `
        -Settings (New-ScheduledTaskSettingsSet @commonSettings -ExecutionTimeLimit (New-TimeSpan -Hours 2)) `
        -Principal (New-ScheduledTaskPrincipal -UserId $SidSystem -LogonType ServiceAccount -RunLevel Highest)

    Write-DeployLog -Message "Registered '$SystemTaskName' (daily $($schedule.Time), at logon: $($schedule.OnLogon), delay: $($schedule.DelayMinutes) min)."

    # User task: at logon + 3 minutes, also started by the orchestrator after a SYSTEM run with
    # news. Queue: that start must not be dropped while the logon run is still active.
    # PSRun takes the PowerShell arguments directly: no 'powershell.exe' in front
    if (Test-Path -LiteralPath $psRun -PathType Leaf) {
        $userAction = New-ScheduledTaskAction -Execute $psRun -Argument "$arguments -OverrideScope User"
    }
    else {
        Write-DeployLog -Message "PSRun.exe not found - '$UserTaskName' starts powershell.exe directly (a window may flash)." -Severity Warning
        $userAction = New-ScheduledTaskAction -Execute $powershell -Argument "-WindowStyle Hidden $arguments -OverrideScope User"
    }

    $userTrigger = New-ScheduledTaskTrigger -AtLogOn
    $userTrigger.Delay = 'PT3M'

    $null = Register-ScheduledTask -TaskName $UserTaskName -Force `
        -Action $userAction `
        -Trigger $userTrigger `
        -Settings (New-ScheduledTaskSettingsSet @commonSettings -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances Queue) `
        -Principal (New-ScheduledTaskPrincipal -GroupId $SidUsers -RunLevel Limited)

    Write-DeployLog -Message "Registered '$UserTaskName' (at logon, delay: 3 min)."
}

# Processes of the updater itself: PSRun.exe and the PowerShell host that runs the orchestrator
# from the program folder. Child processes such as winget.exe or installers are not included.
function Get-UpdaterProcess {
    [CmdletBinding()]
    param()

    $prefix = $ProgramDir.TrimEnd('\') + '\'
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    try {
        $candidates = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'PSRun.exe' OR Name = 'powershell.exe'" -ErrorAction Stop)
    }
    catch {
        Write-DeployLog -Message "Could not list the running processes: $($_.Exception.Message)" -Severity Warning
        return
    }

    foreach ($process in $candidates) {
        if ($process.ProcessId -eq $PID) { continue }

        $inProgramDir = (($process.ExecutablePath) -and $process.ExecutablePath.StartsWith($prefix, $comparison)) -or
        (($process.CommandLine) -and $process.CommandLine.IndexOf($prefix, $comparison) -ge 0)
        if ($inProgramDir) {
            $process
        }
    }
}

# Stop-ScheduledTask does not reliably end a run that is already active: the orchestrator kept
# running and held PSRun.exe and the module DLLs open, so Uninstall failed half way. This waits
# a short time and then ends what is left.
function Stop-UpdaterProcesses {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.Int32]$GraceSeconds = 10
    )

    $running = @(Get-UpdaterProcess)
    if ($running.Count -eq 0) {
        return
    }

    $ids = ($running | ForEach-Object { $_.ProcessId }) -join ', '
    Write-DeployLog -Message "Waiting up to $GraceSeconds s for the running updater to end (PID $ids)." -Severity Warning

    $deadline = (Get-Date).AddSeconds($GraceSeconds)
    while ($running.Count -gt 0 -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $running = @(Get-UpdaterProcess)
    }

    foreach ($process in $running) {
        Write-DeployLog -Message "Ending '$($process.Name)' (PID $($process.ProcessId)): it did not stop with the task." -Severity Warning
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }

    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline -and @(Get-UpdaterProcess).Count -gt 0) {
        Start-Sleep -Seconds 1
    }
    if (@(Get-UpdaterProcess).Count -gt 0) {
        Write-DeployLog -Message 'An updater process is still running; files may stay locked.' -Severity Warning
    }
}

function Stop-UpdaterTasks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Unregister
    )

    foreach ($name in @($SystemTaskName, $UserTaskName)) {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if (-not $task) { continue }

        if ($task.State -eq 'Running') {
            Write-DeployLog -Message "Stopping the running task '$name'." -Severity Warning
            Stop-ScheduledTask -InputObject $task
        }
        if ($Unregister) {
            Unregister-ScheduledTask -InputObject $task -Confirm:$false
            Write-DeployLog -Message "Unregistered task '$name'."
        }
    }

    Stop-UpdaterProcesses
}

##================================================
## MARK: Install / Repair
##================================================

# Fails before anything is changed
function Test-PackageContent {
    [CmdletBinding()]
    param()

    foreach ($relative in @('Modules\Core-Orchestrator.ps1', 'Modules\Invoke-WinGetWorker.ps1')) {
        $path = Join-Path -Path $SourceFiles -ChildPath $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Incomplete package: '$path' is missing."
        }
    }

    $packageConfig = Join-Path -Path $SourceFiles -ChildPath 'Config\settings.json'
    if (Test-Path -LiteralPath $packageConfig -PathType Leaf) {
        try {
            # Same requirement as in Core-Orchestrator.ps1
            $json = Get-Content -LiteralPath $packageConfig -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -eq $json -or $json.GetType().Name -ne 'PSCustomObject') {
                throw 'File is empty or does not contain a JSON object.'
            }
        }
        catch {
            throw "The package file '$packageConfig' is not usable: $($_.Exception.Message)"
        }
    }
}

function Install-Updater {
    [CmdletBinding()]
    param()

    Test-PackageContent
    Stop-UpdaterTasks

    # First: nothing is written to the data folder before it is secured
    Initialize-DataDirectory

    Copy-Tree -Source (Join-Path -Path $SourceFiles -ChildPath 'Modules') -Destination (Join-Path -Path $ProgramDir -ChildPath 'Modules')

    $sourcePSRun = Join-Path -Path $SourceFiles -ChildPath 'PSRun'
    if (Test-Path -LiteralPath $sourcePSRun -PathType Container) {
        Copy-Tree -Source $sourcePSRun -Destination (Join-Path -Path $ProgramDir -ChildPath 'PSRun')
    }

    $sourcePolicies = Join-Path -Path $SourceFiles -ChildPath 'PolicyDefinitions'
    if (Test-Path -LiteralPath $sourcePolicies -PathType Container) {
        Copy-Tree -Source $sourcePolicies -Destination $PolicyDefDir
    }

    $moduleVersions = @(Get-InstalledModuleVersions)
    $newVersion = Install-WinGetModule
    if ($newVersion) {
        $moduleVersions += $newVersion
    }
    @{ ModuleVersions = @($moduleVersions | Select-Object -Unique) } |
        ConvertTo-Json |
        Set-Content -LiteralPath $StatePath -Encoding UTF8

    Install-Configuration

    # Users cannot write here anymore, so everything present is ours. The orchestrator only
    # accepts SYSTEM or Administrators as owner of settings.json.
    Invoke-Icacls -ArgumentList @($DataDir, '/setowner', "*$SidAdministrators", '/T', '/L', '/Q')

    Register-UpdaterTasks
}

##================================================
## MARK: Uninstall
##================================================

function Remove-PolicyTemplate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.String]$Name
    )

    $files = @(Join-Path -Path $PolicyDefDir -ChildPath "$Name.admx")
    $files += @(Get-ChildItem -LiteralPath $PolicyDefDir -Directory | ForEach-Object { Join-Path -Path $_.FullName -ChildPath "$Name.adml" })

    foreach ($file in $files) {
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            Remove-Item -LiteralPath $file -Force
            Write-DeployLog -Message "Removed '$file'."
        }
    }
}

function Uninstall-Updater {
    [CmdletBinding()]
    param()

    Stop-UpdaterTasks -Unregister

    # The module goes first, while install-state.json still exists. If a file stays locked, the run
    # fails here and can simply be repeated. Deleting the state first would leave the module behind
    # with nothing that remembers it.
    foreach ($version in @(Get-InstalledModuleVersions)) {
        Remove-Tree -Path (Join-Path -Path $ModuleTargetRoot -ChildPath $version)
    }
    Remove-EmptyDirectory -Path $ModuleTargetRoot

    Remove-PolicyTemplate -Name 'WingetEnterpriseUpdater'
    # The vendor root category may be used by templates of other products
    $otherTemplates = @(Get-ChildItem -LiteralPath $PolicyDefDir -Filter '*.admx' -File |
            Where-Object { $_.Name -ne 'Snowmountainer.admx' } |
            Select-String -SimpleMatch -Pattern 'Snowmountainer.Policies.Root')
    if ($otherTemplates.Count -eq 0) {
        Remove-PolicyTemplate -Name 'Snowmountainer'
    }

    # A failure in one place must not leave the other one behind
    $failures = @()
    try {
        Remove-Tree -Path $ProgramDir
        Remove-EmptyDirectory -Path $ProgramVendorDir
    }
    catch {
        $failures += "program folder: $($_.Exception.Message)"
        Write-DeployLog -Message "Could not remove the program folder: $($_.Exception.Message)" -Severity Error
    }
    try {
        Remove-PlantedLink -Path $DataVendorDir
        Remove-Tree -Path $DataDir
        Remove-Tree -Path $QuarantineDir
        Remove-EmptyDirectory -Path $DataVendorDir
    }
    catch {
        $failures += "data folder: $($_.Exception.Message)"
        Write-DeployLog -Message "Could not remove the data folder: $($_.Exception.Message)" -Severity Error
    }
    if ($failures.Count -gt 0) {
        throw "Uninstall is incomplete ($($failures -join '; ')). Run it again once nothing uses these files."
    }
}

##================================================
## MARK: Main Execution
##================================================

try {
    Initialize-DeployLog
    Write-DeployLog -Message "=== $DeploymentType started (source: $PSScriptRoot) ==="

    if ($DeploymentType -eq 'Uninstall') {
        Uninstall-Updater
    }
    else {
        Install-Updater
    }

    Write-DeployLog -Message "=== $DeploymentType completed ==="
    exit 0
}
catch {
    Write-DeployLog -Message "$DeploymentType failed: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" -Severity Error
    exit 1
}
