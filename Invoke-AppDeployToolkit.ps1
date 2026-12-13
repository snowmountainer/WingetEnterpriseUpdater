<#

.SYNOPSIS
PSAppDeployToolkit - This script performs the installation or uninstallation of an application(s).

.DESCRIPTION
- The script is provided as a template to perform an install, uninstall, or repair of an application(s).
- The script either performs an "Install", "Uninstall", or "Repair" deployment type.
- The install deployment type is broken down into 3 main sections/phases: Pre-Install, Install, and Post-Install.

The script imports the PSAppDeployToolkit module which contains the logic and functions required to install or uninstall an application.

.PARAMETER DeploymentType
The type of deployment to perform.

.PARAMETER DeployMode
Specifies whether the installation should be run in Interactive (shows dialogs), Silent (no dialogs), NonInteractive (dialogs without prompts) mode, or Auto (shows dialogs if a user is logged on, device is not in the OOBE, and there's no running apps to close).

Silent mode is automatically set if it is detected that the process is not user interactive, no users are logged on, the device is in Autopilot mode, or there's specified processes to close that are currently running.

.PARAMETER SuppressRebootPassThru
Suppresses the 3010 return code (requires restart) from being passed back to the parent process (e.g. SCCM) if detected from an installation. If 3010 is passed back to SCCM, a reboot prompt will be triggered.

.PARAMETER TerminalServerMode
Changes to "user install mode" and back to "user execute mode" for installing/uninstalling applications for Remote Desktop Session Hosts/Citrix servers.

.PARAMETER DisableLogging
Disables logging to file for the script.

.EXAMPLE
powershell.exe -File Invoke-AppDeployToolkit.ps1

.EXAMPLE
powershell.exe -File Invoke-AppDeployToolkit.ps1 -DeployMode Silent

.EXAMPLE
powershell.exe -File Invoke-AppDeployToolkit.ps1 -DeploymentType Uninstall

.EXAMPLE
Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent

.INPUTS
None. You cannot pipe objects to this script.

.OUTPUTS
None. This script does not generate any output.

.NOTES
Toolkit Exit Code Ranges:
- 60000 - 68999: Reserved for built-in exit codes in Invoke-AppDeployToolkit.ps1, and Invoke-AppDeployToolkit.exe
- 69000 - 69999: Recommended for user customized exit codes in Invoke-AppDeployToolkit.ps1
- 70000 - 79999: Recommended for user customized exit codes in PSAppDeployToolkit.Extensions module.

.LINK
https://psappdeploytoolkit.com

#>

[CmdletBinding()]
param
(
    # Default is 'Install'.
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Uninstall', 'Repair')]
    [System.String]$DeploymentType,

    # Default is 'Auto'. Don't hard-code this unless required.
    [Parameter(Mandatory = $false)]
    [ValidateSet('Auto', 'Interactive', 'NonInteractive', 'Silent')]
    [System.String]$DeployMode,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$SuppressRebootPassThru,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$TerminalServerMode,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.SwitchParameter]$DisableLogging
)


##================================================
## MARK: Variables
##================================================

# Zero-Config MSI support is provided when "AppName" is null or empty.
# By setting the "AppName" property, Zero-Config MSI will be disabled.
$adtSession = @{
    # App variables.
    AppVendor = 'Snowmountainer'
    AppName = 'Winget Enterprise Updater'
    AppVersion = '1.1.3'
    AppArch = 'x64'			# x86 or x64
    AppLang = 'EN'			# ML, EN, DE, FR, IT
    AppRevision = '01'			# internal Revision
    AppSuccessExitCodes = @(0)
    AppRebootExitCodes = @(1641, 3010)
    AppProcessesToClose = @()  # Example: @('excel', @{ Name = 'winword'; Description = 'Microsoft Word' })
    AppScriptVersion = '1.0.0.0'	# Detection
    AppScriptDate = '2026-12-12'	# Year-Month-Day
    AppScriptAuthor = 'Snowmountainer'
    RequireAdmin = $true

    # Install Titles (Only set here to override defaults set by the toolkit).
    InstallName = ''
    InstallTitle = ''

    # Script variables.
    DeployAppScriptFriendlyName = $MyInvocation.MyCommand.Name
    DeployAppScriptParameters = $PSBoundParameters
    DeployAppScriptVersion = '4.1.8'
    
    # WinGet module variables
    WinGetModuleName    = 'Microsoft.WinGet.Client'
    WinGetModuleVersion = '1.29.380'
}

function Get-DesiredSystemTaskSchedule
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [System.String]$ConfigFilePath,

        [Parameter(Mandatory = $true)]
        [System.String]$PolicyRegistryPath
    )

    $taskTime = '07:30'
    $onLogon = $true
    $logonDelayMinutes = 10

    if (Test-Path -LiteralPath $ConfigFilePath)
    {
        try
        {
            $cfgJson = Get-Content -LiteralPath $ConfigFilePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgJson.SystemTaskTime))
            {
                $parsed = [datetime]::MinValue
                if ([datetime]::TryParseExact(([string]$cfgJson.SystemTaskTime).Trim(), @('HH:mm', 'H:mm'), [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed))
                {
                    $taskTime = $parsed.ToString('HH:mm')
                }
            }
            if ($null -ne $cfgJson.SystemTaskOnLogon)
            {
                $onLogon = [bool]$cfgJson.SystemTaskOnLogon
            }
            if ($null -ne $cfgJson.SystemTaskLogonDelayMinutes)
            {
                $logonDelayMinutes = [Math]::Max(0, [int]$cfgJson.SystemTaskLogonDelayMinutes)
            }
        }
        catch
        {
            Write-ADTLogEntry -Message "Could not parse '$ConfigFilePath' for task schedule – using defaults." -Severity 2
        }
    }

    if (Test-Path -LiteralPath $PolicyRegistryPath)
    {
        $pol = Get-ItemProperty -LiteralPath $PolicyRegistryPath -ErrorAction SilentlyContinue
        if ($null -ne $pol.SystemTaskTime)
        {
            $parsedPol = [datetime]::MinValue
            if ([datetime]::TryParseExact(([string]$pol.SystemTaskTime).Trim(), @('HH:mm', 'H:mm'), [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsedPol))
            {
                $taskTime = $parsedPol.ToString('HH:mm')
            }
        }
        if ($null -ne $pol.SystemTaskOnLogon)
        {
            $onLogon = ([int]$pol.SystemTaskOnLogon -ne 0)
        }
        if ($null -ne $pol.SystemTaskLogonDelayMinutes)
        {
            $logonDelayMinutes = [Math]::Max(0, [int]$pol.SystemTaskLogonDelayMinutes)
        }
    }

    return [PSCustomObject]@{
        TaskTime          = $taskTime
        OnLogon           = $onLogon
        LogonDelayMinutes = $logonDelayMinutes
    }
}

function Register-WingetScheduledTasks
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [System.String]$AppRootDir,

        [Parameter(Mandatory = $true)]
        [System.String]$ConfigFilePath,

        [Parameter(Mandatory = $true)]
        [System.String]$PolicyRegistryPath
    )

    $ModulesDir     = Join-Path -Path $AppRootDir -ChildPath 'Modules'
    $PSRunExe       = Join-Path -Path $AppRootDir -ChildPath 'PSRun\PSRun.exe'
    $OrchestratorPs = Join-Path -Path $ModulesDir -ChildPath 'Core-Orchestrator.ps1'
    $schedule       = Get-DesiredSystemTaskSchedule -ConfigFilePath $ConfigFilePath -PolicyRegistryPath $PolicyRegistryPath

    $parsedTime   = [datetime]::ParseExact($schedule.TaskTime, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    $dailyStartAt = (Get-Date).Date.AddHours($parsedTime.Hour).AddMinutes($parsedTime.Minute)

    # 1. System task (daily at configured time + optional logon trigger with delay + network condition)
    $sysTaskName = 'Snowmountainer-WingetEnterpriseUpdater-System'
    $sysAction   = New-ScheduledTaskAction `
        -Execute 'powershell.exe' `
        -Argument ("-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"{0}`" -OverrideScope System" -f $OrchestratorPs)

    $sysTriggers = @()
    $sysTriggers += (New-ScheduledTaskTrigger -Daily -At $dailyStartAt)
    if ($schedule.OnLogon)
    {
        $sysLogonTrigger = New-ScheduledTaskTrigger -AtLogOn
        if ($schedule.LogonDelayMinutes -gt 0)
        {
            $sysLogonTrigger.Delay = ("PT{0}M" -f $schedule.LogonDelayMinutes)
        }
        $sysTriggers += $sysLogonTrigger
    }

    $sysSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RunOnlyIfNetworkAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    $sysPrincipal = New-ScheduledTaskPrincipal `
        -UserId 'NT AUTHORITY\SYSTEM' `
        -LogonType ServiceAccount `
        -RunLevel Highest

    Register-ScheduledTask `
        -TaskName $sysTaskName `
        -Action $sysAction `
        -Trigger $sysTriggers `
        -Settings $sysSettings `
        -Principal $sysPrincipal `
        -Force | Out-Null

    Write-ADTLogEntry -Message "Registered '$sysTaskName' (DailyAt=$($schedule.TaskTime), OnLogon=$($schedule.OnLogon), LogonDelayMinutes=$($schedule.LogonDelayMinutes))."

    # 2. User task (at logon + 3 min delay, suppressed via PSRun.exe + network condition)
    $userTaskName = 'Snowmountainer-WingetEnterpriseUpdater-User'
    $psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$OrchestratorPs`" -OverrideScope User"

    if (Test-Path -LiteralPath $PSRunExe)
    {
        $userAction = New-ScheduledTaskAction `
            -Execute $PSRunExe `
            -Argument ("powershell.exe {0}" -f $psArgs)
        Write-ADTLogEntry -Message "Registered '$userTaskName' using PSRun suppressor: $PSRunExe"
    }
    else
    {
        $userAction = New-ScheduledTaskAction `
            -Execute 'powershell.exe' `
            -Argument ("-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"{0}`" -OverrideScope User" -f $OrchestratorPs)
        Write-ADTLogEntry -Message "PSRun.exe not found at '$PSRunExe' – registered '$userTaskName' with powershell.exe fallback." -Severity 2
    }

    $userTrigger  = New-ScheduledTaskTrigger -AtLogOn
    $userTrigger.Delay = 'PT3M'
    $userSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RunOnlyIfNetworkAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    $userPrincipal = New-ScheduledTaskPrincipal `
        -GroupId 'S-1-5-32-545' `
        -RunLevel Limited

    Register-ScheduledTask `
        -TaskName $userTaskName `
        -Action $userAction `
        -Trigger $userTrigger `
        -Settings $userSettings `
        -Principal $userPrincipal `
        -Force | Out-Null
}

function Install-ADTDeployment
{
    [CmdletBinding()]
    param
    (
    )
    
    ##================================================
    ## MARK: Pre-Install
    ##================================================
    $adtSession.InstallPhase = "Pre-$($adtSession.DeploymentType)"

    ## Show Welcome Message, close processes if specified, allow up to 3 deferrals, verify there is enough disk space to complete the install, and persist the prompt.
    $saiwParams = @{
        AllowDefer = $true
        DeferTimes = 3
        CheckDiskSpace = $true
        PersistPrompt = $true
    }
    if ($adtSession.AppProcessesToClose.Count -gt 0)
    {
        $saiwParams.Add('CloseProcesses', $adtSession.AppProcessesToClose)
    }
    #Show-ADTInstallationWelcome @saiwParams

    ## Show Progress Message (with the default message).
    Show-ADTInstallationProgress

    ## <Perform Pre-Installation tasks here>
    
    #---------------------------------------
    # Install Microsoft Winget Client Module
    #---------------------------------------
    $targetModuleVersionPath = "$($envProgramFiles)\WindowsPowerShell\Modules\$($adtSession.WinGetModuleName)\$($adtSession.WinGetModuleVersion)"
    $sourceModuleVersionPath = "$($adtSession.DirSupportFiles)\$($adtSession.WinGetModuleName)\$($adtSession.WinGetModuleVersion)"
    
    if (-not (Test-Path -LiteralPath $targetModuleVersionPath))
    {
        if (Test-Path -LiteralPath $sourceModuleVersionPath)
        {
            New-ADTFolder -Path $targetModuleVersionPath
            Copy-ADTFile -Path "$sourceModuleVersionPath\*" -Destination $targetModuleVersionPath -Recurse
            Write-ADTLogEntry -Message "Copied module $($adtSession.WinGetModuleName) $($adtSession.WinGetModuleVersion) to $targetModuleVersionPath."
        }
        else
        {
            Copy-ADTFile -Path "$($adtSession.DirSupportFiles)\$($adtSession.WinGetModuleName)" -Destination "$($envProgramFiles)\WindowsPowerShell\Modules" -Recurse
            Write-ADTLogEntry -Message "Copied module $($adtSession.WinGetModuleName) to AllUsers module path."
        }
    }
    else
    {
        Write-ADTLogEntry -Message "Module already up to date: $($adtSession.WinGetModuleName) $($adtSession.WinGetModuleVersion) (AllUsers)."
    }
    
    # Remove previous inventory keys for detection
    Get-ChildItem -Path HKLM:\Software\RIT -Recurse -Include "*$($adtSession.AppVendor.Replace(" ","*"))*$($adtSession.AppName.Replace(" ","*"))*" -ErrorAction SilentlyContinue | Remove-Item
    
    ##================================================
    ## MARK: Install
    ##================================================
    $adtSession.InstallPhase = $adtSession.DeploymentType

    ## Handle Zero-Config MSI installations.
    if ($adtSession.UseDefaultMsi)
    {
        $ExecuteDefaultMSISplat = @{ Action = $adtSession.DeploymentType; FilePath = $adtSession.DefaultMsiFile }
        if ($adtSession.DefaultMstFile)
        {
            $ExecuteDefaultMSISplat.Add('Transforms', $adtSession.DefaultMstFile)
        }
        Start-ADTMsiProcess @ExecuteDefaultMSISplat
        if ($adtSession.DefaultMspFiles)
        {
            $adtSession.DefaultMspFiles | Start-ADTMsiProcess -Action Patch
        }
    }

    ## <Perform Installation tasks here>
    
    #--------
    # Install
    #--------    
    $appFolderClean = ($adtSession.AppName).Replace(' ', '')
    $appTargetDir   = "$($envProgramFiles)\$($adtSession.AppVendor)\$appFolderClean"
    $dataTargetDir  = "$($envProgramData)\$($adtSession.AppVendor)\$appFolderClean"
    $configFilePath = Join-Path -Path $dataTargetDir -ChildPath 'Config\settings.json'
    $policyRegPath  = "HKLM:\SOFTWARE\Policies\$($adtSession.AppVendor)\$appFolderClean"
    
    Copy-ADTFile -Path "$($adtSession.DirFiles)\Modules" -Destination $appTargetDir -Recurse
    Copy-ADTFile -Path "$($adtSession.DirFiles)\PolicyDefinitions" -Destination "$($envWinDir)" -Recurse
    
    if (Test-Path -LiteralPath "$($adtSession.DirFiles)\PSRun")
    {
        Copy-ADTFile -Path "$($adtSession.DirFiles)\PSRun" -Destination $appTargetDir -Recurse
    }
    
    if (Test-Path -LiteralPath "$($adtSession.DirFiles)\Config")
    {
    	Copy-ADTFile -Path "$($adtSession.DirFiles)\Config" -Destination $dataTargetDir -Recurse
    }
    
    if (Test-Path -LiteralPath "$($adtSession.DirFiles)\Specifications")
    {
    	Copy-ADTFile -Path "$($adtSession.DirFiles)\Specifications" -Destination $dataTargetDir -Recurse
    }
    
    if (-not (Test-Path -Path $dataTargetDir))
    {
        if (Test-Path -LiteralPath "$($adtSession.DirFiles)\Logs")
        {
            Copy-ADTFile -Path "$($adtSession.DirFiles)\Logs" -Destination $dataTargetDir -Recurse
        }
    }
    
    ##================================================
    ## MARK: Post-Install
    ##================================================
    $adtSession.InstallPhase = "Post-$($adtSession.DeploymentType)"

    ## <Perform Post-Installation tasks here>
    
    #--------------------------------
    # Scheduled Tasks (System & User)
    #--------------------------------
    Register-WingetScheduledTasks `
        -AppRootDir $appTargetDir `
        -ConfigFilePath $configFilePath `
        -PolicyRegistryPath $policyRegPath
    
    ## Set inventory keys for discovery
    Set-InventoryKeys
    
    ## Display a message at the end of the install.
    if (!$adtSession.UseDefaultMsi)
    {
        #Show-ADTInstallationPrompt -Message 'You can customize text to appear at the end of an install or remove it completely for unattended installations.' -ButtonRightText 'OK' -Icon Information -NoWait
    }
}

function Uninstall-ADTDeployment
{
    [CmdletBinding()]
    param
    (
    )
    
    ##================================================
    ## MARK: Pre-Uninstall
    ##================================================
    $adtSession.InstallPhase = "Pre-$($adtSession.DeploymentType)"

    ## If there are processes to close, show Welcome Message with a 60 second countdown before automatically closing.
    if ($adtSession.AppProcessesToClose.Count -gt 0)
    {
        #Show-ADTInstallationWelcome -CloseProcesses $adtSession.AppProcessesToClose -CloseProcessesCountdown 60
    }

    ## Show Progress Message (with the default message).
    Show-ADTInstallationProgress

    ## <Perform Pre-Uninstallation tasks here>
    
    #-------------------------------------------
    # Unregister Scheduled Tasks (System & User)
    #-------------------------------------------
    $sysTaskName  = 'Snowmountainer-WingetEnterpriseUpdater-System'
    $userTaskName = 'Snowmountainer-WingetEnterpriseUpdater-User'

    Unregister-ScheduledTask -TaskName $sysTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $userTaskName -Confirm:$false -ErrorAction SilentlyContinue
    
    ##================================================
    ## MARK: Uninstall
    ##================================================
    $adtSession.InstallPhase = $adtSession.DeploymentType

    ## Handle Zero-Config MSI uninstallations.
    if ($adtSession.UseDefaultMsi)
    {
        $ExecuteDefaultMSISplat = @{ Action = $adtSession.DeploymentType; FilePath = $adtSession.DefaultMsiFile }
        if ($adtSession.DefaultMstFile)
        {
            $ExecuteDefaultMSISplat.Add('Transforms', $adtSession.DefaultMstFile)
        }
        Start-ADTMsiProcess @ExecuteDefaultMSISplat
    }

    ## <Perform Uninstallation tasks here>
    
    #----------
    # Uninstall
    #----------
    $appFolderClean = ($adtSession.AppName).Replace(' ', '')
    $appTargetDir   = "$($envProgramFiles)\$($adtSession.AppVendor)\$appFolderClean"
    if (Test-Path -LiteralPath $appTargetDir)
    {
        Remove-Item -LiteralPath $appTargetDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-ADTLogEntry -Message "Removed installation directory '$appTargetDir'."
    }
    
    ##================================================
    ## MARK: Post-Uninstallation
    ##================================================
    $adtSession.InstallPhase = "Post-$($adtSession.DeploymentType)"

    ## <Perform Post-Uninstallation tasks here>
    
    
    ## Remove inventory keys for detection
    Remove-InventoryKeys
}

function Repair-ADTDeployment
{
    [CmdletBinding()]
    param
    (
    )
    
    ##================================================
    ## MARK: Pre-Repair
    ##================================================
    $adtSession.InstallPhase = "Pre-$($adtSession.DeploymentType)"

    ## If there are processes to close, show Welcome Message with a 60 second countdown before automatically closing.
    if ($adtSession.AppProcessesToClose.Count -gt 0)
    {
        #Show-ADTInstallationWelcome -CloseProcesses $adtSession.AppProcessesToClose -CloseProcessesCountdown 60
    }

    ## Show Progress Message (with the default message).
    Show-ADTInstallationProgress

    ## <Perform Pre-Repair tasks here>
    
    
    ##================================================
    ## MARK: Repair
    ##================================================
    $adtSession.InstallPhase = $adtSession.DeploymentType

    ## Handle Zero-Config MSI repairs.
    if ($adtSession.UseDefaultMsi)
    {
        $ExecuteDefaultMSISplat = @{ Action = $adtSession.DeploymentType; FilePath = $adtSession.DefaultMsiFile }
        if ($adtSession.DefaultMstFile)
        {
            $ExecuteDefaultMSISplat.Add('Transforms', $adtSession.DefaultMstFile)
        }
        Start-ADTMsiProcess @ExecuteDefaultMSISplat
    }

    ## <Perform Repair tasks here>

    #-------
    # Repair
    #-------
    $appFolderClean = ($adtSession.AppName).Replace(' ', '')
    $appTargetDir   = "$($envProgramFiles)\$($adtSession.AppVendor)\$appFolderClean"
    $dataTargetDir  = "$($envProgramData)\$($adtSession.AppVendor)\$appFolderClean"
    $configFilePath = Join-Path -Path $dataTargetDir -ChildPath 'Config\settings.json'
    $policyRegPath  = "HKLM:\SOFTWARE\Policies\$($adtSession.AppVendor)\$appFolderClean"

    if (Test-Path -LiteralPath $appTargetDir)
    {
        Register-WingetScheduledTasks `
            -AppRootDir $appTargetDir `
            -ConfigFilePath $configFilePath `
            -PolicyRegistryPath $policyRegPath
    }
    
    ##================================================
    ## MARK: Post-Repair
    ##================================================
    $adtSession.InstallPhase = "Post-$($adtSession.DeploymentType)"

    ## <Perform Post-Repair tasks here>
}


##================================================
## MARK: Initialization
##================================================

# Set strict error handling across entire operation.
$ErrorActionPreference = [System.Management.Automation.ActionPreference]::Stop
$ProgressPreference = [System.Management.Automation.ActionPreference]::SilentlyContinue
Set-StrictMode -Version 1

# Import the module and instantiate a new session.
try
{
    # Import the module locally if available, otherwise try to find it from PSModulePath.
    if (Test-Path -LiteralPath "$PSScriptRoot\PSAppDeployToolkit\PSAppDeployToolkit.psd1" -PathType Leaf)
    {
        Get-ChildItem -LiteralPath "$PSScriptRoot\PSAppDeployToolkit" -Recurse -File | Unblock-File -ErrorAction Ignore
        Import-Module -FullyQualifiedName @{ ModuleName = "$PSScriptRoot\PSAppDeployToolkit\PSAppDeployToolkit.psd1"; Guid = '8c3c366b-8606-4576-9f2d-4051144f7ca2'; ModuleVersion = '4.1.8' } -Force
    }
    else
    {
        Import-Module -FullyQualifiedName @{ ModuleName = 'PSAppDeployToolkit'; Guid = '8c3c366b-8606-4576-9f2d-4051144f7ca2'; ModuleVersion = '4.1.8' } -Force
    }

    # Open a new deployment session, replacing $adtSession with a DeploymentSession.
    $iadtParams = Get-ADTBoundParametersAndDefaultValues -Invocation $MyInvocation
    $adtSession = Remove-ADTHashtableNullOrEmptyValues -Hashtable $adtSession
    $adtSession = Open-ADTSession @adtSession @iadtParams -PassThru
}
catch
{
    $Host.UI.WriteErrorLine((Out-String -InputObject $_ -Width ([System.Int32]::MaxValue)))
    exit 60008
}


##================================================
## MARK: Invocation
##================================================

# Commence the actual deployment operation.
try
{
    # Import any found extensions before proceeding with the deployment.
    Get-ChildItem -LiteralPath $PSScriptRoot -Directory | & {
        process
        {
            if ($_.Name -match 'PSAppDeployToolkit\..+$')
            {
                Get-ChildItem -LiteralPath $_.FullName -Recurse -File | Unblock-File -ErrorAction Ignore
                Import-Module -Name $_.FullName -Force
            }
        }
    }
    
    # Invoke the deployment and close out the session.
    & "$($adtSession.DeploymentType)-ADTDeployment"
    Close-ADTSession
}
catch
{
    # An unhandled error has been caught.
    $mainErrorMessage = "An unhandled error within [$($MyInvocation.MyCommand.Name)] has occurred.`n$(Resolve-ADTErrorRecord -ErrorRecord $_)"
    Write-ADTLogEntry -Message $mainErrorMessage -Severity 3
    
    ## Error details hidden from the user by default. Show a simple dialog with full stack trace:
    # Show-ADTDialogBox -Text $mainErrorMessage -Icon Stop -NoWait
    
    ## Or, a themed dialog with basic error message:
    # Show-ADTInstallationPrompt -Message "$($adtSession.DeploymentType) failed at line $($_.InvocationInfo.ScriptLineNumber), char $($_.InvocationInfo.OffsetInLine):`n$($_.InvocationInfo.Line.Trim())`n`nMessage:`n$($_.Exception.Message)" -ButtonRightText OK -Icon Error -NoWait
    
    Close-ADTSession -ExitCode 60001
}

