<p align="center">
  <img src="Assets/Snowmountainer-WingetEnterpriseUpdater-Logo-512x512.png" alt="Winget Enterprise Updater logo" width="160">
</p>

# Winget Enterprise Updater

Keeps applications on managed Windows endpoints up to date with the Windows Package Manager (`winget`). Written in PowerShell 5.1 for Windows 10 and Windows 11 clients. It runs unattended as `NT AUTHORITY\SYSTEM` (machine-wide packages) and in the context of each logged-on user (per-user packages). It is configured with a JSON file, Group Policy (ADMX/ADML) or any other tool that writes the policy registry values; policies take precedence.

## Key Features

- **Two backends:** Uses the `Microsoft.WinGet.Client` PowerShell module when it is installed and falls back to `winget.exe` when the module is missing or cannot be used, which is typical under `SYSTEM`.
- **Two phases per run:**
    - **Phase 1 - `RequiredPackages`:** Installs or updates baseline applications, optionally only when already present (`InstallIfMissing`), with a scope per package (`System` / `User`), an installer override and declarative `PostTasks`.
    - **Phase 2 - `UpdateMode`:** Updates all other installed packages (`AllExceptBlacklist`) or only listed ones (`WhitelistOnly`).
- **Process-aware deferral:** A package whose application is running (`ProcessMap`) is not touched and is retried by the next run.
- **Declarative PostTasks:** Remove desktop shortcuts, copy and delete files and folders, set registry values - repeated on every run so that changes by the application or by users are corrected.
- **User notifications:** Toast notifications in the user session for installed, updated and deferred packages, including events of the `SYSTEM` run.
- **Scheduled task synchronization and cooldown:** The `SYSTEM` task triggers follow the configuration, and a cooldown prevents duplicate runs.
- **Safe by default:** Fails closed on unusable configuration, accepts only a `settings.json` owned by `SYSTEM` or Administrators, runs a single instance per context and never writes under `C:\Program Files` at runtime.
- **Group Policy:** ADMX/ADML templates (`en-US`, `de-DE`) cover all settings, package lists and PostTasks.

## How It Works

| Task | Account | Starts | Handles |
| --- | --- | --- | --- |
| `Snowmountainer-WingetEnterpriseUpdater-System` | `SYSTEM` | Daily at `SystemTaskTime`, optionally at logon (after a delay) | Machine-wide packages, `RequiredPackages` with `Scope = System`, Phase 2 |
| `Snowmountainer-WingetEnterpriseUpdater-User` | Members of `Users` | At logon + 3 minutes, and after a `SYSTEM` run that produced notifications | Per-user packages, `RequiredPackages` with `Scope = User`, toast notifications |

Both tasks run `Core-Orchestrator.ps1`, which loads `Invoke-WinGetWorker.ps1`. A run does the following, in this order:

1. Takes the instance lock. If another instance of the same context is running, the new one exits with code `0`.
2. Reads the configuration (policy over `settings.json` over defaults). `SYSTEM` runs also synchronize the triggers of their task.
3. Stops here if `UpdateMode` is `Disabled`, or if a `SYSTEM` run starts inside the cooldown.
4. Phase 1, then Phase 2, then queues or shows notifications and cleans up old logs.

Only the `winget` source is used. Packages from the Microsoft Store source are out of scope, because they cannot be updated from the `SYSTEM` account.

Phase 2 follows the scope of the run: the `SYSTEM` run only updates packages that are installed machine-wide, the user run only those installed for the user. A package that winget lists as upgradable but that is not installed in the scope of the current run (framework packages such as `Microsoft.VCLibs.Desktop.14` or `Microsoft.WindowsAppRuntime.*`, for example) is skipped and logged, not counted as a failure.

## Requirements

- Windows 10 (1809+) or Windows 11
- Windows PowerShell 5.1
- App Installer (`winget.exe`); the `Microsoft.WinGet.Client` module is optional
- Administrator rights to install

## Installation

`Deploy.ps1` installs, repairs and removes the solution. Run it from the repository folder (or from a package built from it):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Deploy.ps1 -DeploymentType Install
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Deploy.ps1 -DeploymentType Repair
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Deploy.ps1 -DeploymentType Uninstall
```

`Install` is the default. The script needs an elevated session, restarts itself as a 64-bit process when started from a 32-bit host, and exits with `0` on success or `1` on failure. It works as an install command for MECM/SCCM, Intune and similar tools.

### What Install and Repair do

`Install` and `Repair` are identical and can be repeated at any time.

1. Checks the package (both module scripts present, `Files\Config\settings.json`, if supplied, is a JSON object) and stops running tasks. An update that is still running is given 10 seconds to end and is then terminated (only `PSRun.exe` and the PowerShell host of the orchestrator, not `winget.exe` or installers).
2. Secures `%ProgramData%\Snowmountainer` (see [Security](#security)).
3. Copies `Modules` and `PSRun` to `%ProgramFiles%\Snowmountainer\WingetEnterpriseUpdater`.
4. Copies the ADMX/ADML files to `%SystemRoot%\PolicyDefinitions`.
5. Copies the `Microsoft.WinGet.Client` module for all users, but only if the package contains `SupportFiles\Microsoft.WinGet.Client\<version>\Microsoft.WinGet.Client.psd1` and that version is not installed yet. Without the module the updater uses `winget.exe`.
6. Writes `settings.example.json` to the configuration folder (always) and a supplied `settings.json` **only if none exists**. An existing configuration is never overwritten. The files in `Files\Specifications` are copied as well.
7. Registers both scheduled tasks. Time, logon trigger and delay are taken from the policy or from `settings.json`; the defaults are `07:00`, enabled, 10 minutes. The `SYSTEM` run keeps the triggers in sync afterwards.

If there is neither a `settings.json` nor a policy, the install succeeds with a warning and every run aborts until one of them exists. The example file is deliberately not used as a default, because it would install and update packages.

### What Uninstall does

Removes both tasks, the program folder, the ADMX/ADML files, the data folder under `%ProgramData%` (configuration, machine logs and state) and the module version that this script installed. It leaves the policy registry values and the per-user data under `%LocalAppData%`.

A running update is ended first (see above). If a file stays locked, Uninstall exits with 1 and can be repeated. The module is removed first for exactly that reason: the record of what this script installed is deleted last.

### Optional package content

| Path in the package | Purpose |
| --- | --- |
| `Files\Config\settings.json` | Initial configuration, copied only if none exists. Not part of the repository (it is in `.gitignore`). |
| `Files\Specifications\` | Source files for `CopyFile` / `CopyDirectory` PostTasks. |
| `SupportFiles\Microsoft.WinGet.Client\<version>\` | The module, for example saved with `Save-Module -Name Microsoft.WinGet.Client -Path .\SupportFiles`. |

### Logging and detection

`Deploy.ps1` writes a CMTrace-format log to `%SystemRoot%\Logs\Software\WingetEnterpriseUpdater_Deploy.log` (rotated at 5 MB) and **no detection keys**. Use a file rule for detection, for example `%ProgramFiles%\Snowmountainer\WingetEnterpriseUpdater\Modules\Core-Orchestrator.ps1`.

## Configuration

Configuration sources, highest priority first:

1. **Registry policy** `HKLM\SOFTWARE\Policies\Snowmountainer\WingetEnterpriseUpdater` (Group Policy, or any tool that writes these values)
2. **`settings.json`** at `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Config\settings.json`
3. **Built-in defaults** (table below)

`settings.example.json` shows every setting. A minimal `settings.json`:

```json
{
  "UpdateMode": "AllExceptBlacklist",
  "Blacklist": ["Microsoft.Office"],
  "RequiredPackages": [
    {
      "Id": "7zip.7zip",
      "Scope": "System",
      "InstallIfMissing": true,
      "PostTasks": [
        { "Type": "RemoveDesktopShortcuts", "NamePattern": "*7-Zip*" }
      ]
    }
  ]
}
```

A run aborts with exit code `1` if there is no configuration at all (neither `settings.json` nor policy key), if `settings.json` is not a valid JSON object, if it is not owned by `SYSTEM` or Administrators, or if `UpdateMode` is invalid.

### Settings

Policy value names are identical to the setting names. Booleans accept `true`, `false`, `1` and `0`; anything else is logged and replaced by the default.

| Setting | Default | Description |
| --- | --- | --- |
| `UpdateMode` | `AllExceptBlacklist` | `AllExceptBlacklist`: update everything except the blacklist. `WhitelistOnly`: update only the whitelist. `Disabled`: **stops the whole run** (`RequiredPackages`, updates and PostTasks); only the trigger synchronization and the log cleanup still happen. |
| `SkipIfProcessRunning` | `true` | Defer a package while one of its `ProcessMap` processes is running. |
| `LogRetentionDays` | `30` | Delete `.log` files older than this many days (`0` in `settings.json` disables the cleanup; policy range 1-365). |
| `SystemTaskTime` | `07:00` | Daily start of the `SYSTEM` task (`HH:mm`, 24 hours). |
| `SystemTaskOnLogon` | `true` | Also start the `SYSTEM` task at logon. |
| `SystemTaskLogonDelayMinutes` | `10` | Delay after logon before that start. |
| `SystemTaskCooldownMinutes` | `120` | A `SYSTEM` run that starts less than this many minutes after the previous completed one exits at once (`0` disables the cooldown). |
| `EnableUserNotifications` | `true` | Show toast notifications in the user session. |
| `NotifyOnDeferredProcesses` | `true` | Include packages deferred because of running processes in the toast. |
| `Whitelist` | empty | Package IDs updated in `WhitelistOnly` mode. |
| `Blacklist` | empty | Package IDs that are never installed or updated, including required packages. |
| `RequiredPackages` | empty | Baseline packages, see below. |
| `InstallerOverrides` | empty | Package ID to installer arguments, used for installs and updates (for example `"Vendor.App": "ALLUSERS=1"`). |
| `ProcessMap` | empty | Package ID to process names without `.exe`. |

`TargetScope` is no longer supported; it is ignored and logged as a warning.

### Required packages

| Field | Default | Description |
| --- | --- | --- |
| `Id` | - | WinGet package ID. A plain string instead of an object means `Scope = System` with defaults. |
| `Scope` | `System` | `System`: handled by the `SYSTEM` task. `User`: handled by the user task. |
| `InstallIfMissing` | `true` | If `false`, a missing package is not installed, and the PostTasks only run for a package that is already present. |
| `InstallerOverride` | none | Installer arguments for this package. Falls back to `InstallerOverrides`. |
| `PostTasks` | none | List of [PostTasks](#posttasks-reference). |

PostTasks run on every run for a package that is installed, updated or already up to date. The same ID can appear once per scope, for example to install a package machine-wide and seed per-user settings (see `settings.example.json`).

### Group Policy

`Deploy.ps1` copies the templates to `%SystemRoot%\PolicyDefinitions`. For an Active Directory Central Store copy the contents of `Files\PolicyDefinitions` to `\\<domain>\SYSVOL\<domain>\Policies\PolicyDefinitions`. The settings are under *Computer Configuration > Administrative Templates > Snowmountainer > Winget Enterprise Updater*.

How policy values combine with `settings.json`:

| Policy | Effect |
| --- | --- |
| Single values | Replace the value from `settings.json`. |
| `Whitelist`, `Blacklist` | Replace the list from `settings.json` when the policy key exists. |
| `InstallerOverrides`, `ProcessMap` | Merged by package ID; the policy wins. `ProcessMap` data is a comma- or semicolon-separated list. |
| `RequiredPackages` | Replace the whole list from `settings.json` as soon as the policy has at least one entry. Value name: package ID. Value data: `Scope\|InstallIfMissing\|InstallerOverride\|ShortcutPattern`, every part optional. A shortcut pattern creates a `RemoveDesktopShortcuts` PostTask. |
| `PostTasks` | Added to the PostTasks of the matching required package. |

Format of the `PostTasks` policy lists: the value name is `<PackageId>` (or `<PackageId>#1`, `<PackageId>#2` for several tasks of the same type), the value data is:

- `CopyFile` / `CopyDirectory`: `SourcePath|DestinationPath|Overwrite`
- `DeleteFile` / `DeleteDirectory`: the path to delete
- `SetRegistryValue`: `Hive|KeyPath|ValueName|Value|ValueType`; for `MultiString` separate the items with `|`, for example `HKLM|SOFTWARE\Vendor\App|Modules|Item1|Item2|MultiString`

## PostTasks Reference

Paths may contain environment variables (`%ProgramData%` or `$env:ProgramData`). Failures of one PostTask are logged and do not stop the others.

### `RemoveDesktopShortcuts`

Removes matching `.lnk` files from the Public Desktop (`System` run) or from the Desktop of the user (`User` run). The pattern is a wildcard and is matched against the file name with and without extension.

```json
{
  "Type": "RemoveDesktopShortcuts",
  "NamePattern": "*7-Zip*"
}
```

### `CopyFile` and `CopyDirectory`

Copies a file, or a folder recursively. `Overwrite` defaults to `true`; with `false` existing files are kept (`CopyDirectory` then copies only what is missing). `CopyDirectory` refuses a drive root, the Windows folder, Program Files and ProgramData themselves as destination.

```json
{
  "Type": "CopyFile",
  "SourcePath": "%ProgramData%\\Snowmountainer\\WingetEnterpriseUpdater\\Specifications\\Vendor.ExampleApp\\Roaming\\ExampleApp\\config.toml",
  "DestinationPath": "%APPDATA%\\ExampleApp\\config.toml",
  "Overwrite": false
}
```

### `DeleteFile` and `DeleteDirectory`

Deletes a file, or a folder recursively. The target must be an absolute drive or UNC path at least two levels below the drive or share root, and the following are refused (and logged as errors):

- wildcards and 8.3 short names
- the protected locations themselves and every folder above them: the Windows folder, Program Files, ProgramData, the Public folder, `C:\Users`, the profile folder, AppData, LocalAppData and Temp. Everything inside the Windows folder is refused as well. Folders below the others, such as `%APPDATA%\ExampleApp`, are allowed.
- junctions and symbolic links, as the target, inside the target or in its parent folders

```json
{
  "Type": "DeleteDirectory",
  "Path": "%APPDATA%\\ExampleApp\\LegacyCache"
}
```

### `SetRegistryValue`

Creates or updates a value under `HKLM` or `HKCU` (64-bit view). `HKLM` requires an elevated run, so it works in the `SYSTEM` task only. `HKCU` is the hive of the account that runs the task: the logged-on user in the user task, the `SYSTEM` profile in the `SYSTEM` task. `ValueType` is `String` (default), `ExpandString`, `DWord`, `QWord` or `MultiString`.

```json
{
  "Type": "SetRegistryValue",
  "Hive": "HKLM",
  "KeyPath": "SOFTWARE\\Vendor\\ExampleApp",
  "ValueName": "AllowedModules",
  "Value": ["Core", "Reporting"],
  "ValueType": "MultiString"
}
```

## Operation Notes

- **Exit code:** `0` if no package failed, `1` if at least one package failed (also when others succeeded) or the run was aborted. Task Scheduler shows it as *Last Run Result*. Packages that are only deferred do not count as failures.
- **Instance lock:** Each context takes an exclusive lock on `orchestrator.lock`. A second start in the same context logs a warning and exits with `0`. The operating system releases the lock when the process ends, so there are no stale locks.
- **Cooldown:** Applies to the `SYSTEM` account only, so that the daily trigger, the logon trigger and manual starts do not run back to back.
- **Restarts:** If an installer requests a restart, it is logged as a warning. The updater itself never restarts the computer.
- **winget timeouts:** A `winget.exe` call is terminated, including its child processes, after 5 minutes (queries) or 30 minutes (installs and updates).
- **Notifications:** A `SYSTEM` run with something to report writes `Notifications\pending-system.json` and starts the user task, so that logged-on users see the toast without waiting for the next logon. Every user sees a queued notification once. If nothing was installed, updated or deferred, no toast is shown.

### Manual runs

```powershell
# System run, as the scheduled task does it
Start-ScheduledTask -TaskName 'Snowmountainer-WingetEnterpriseUpdater-System'

# User run
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\Snowmountainer\WingetEnterpriseUpdater\Modules\Core-Orchestrator.ps1" -OverrideScope User
```

Without `-OverrideScope`, only the `SYSTEM` account runs in system scope. Every other account, including an administrator, runs in user scope.

## Security

- `Deploy.ps1` takes ownership of `%ProgramData%\Snowmountainer` for Administrators and sets the permissions to: `SYSTEM` and Administrators full control, `Users` read and execute. Standard users cannot change what `SYSTEM` reads.
- Files in that folder that are owned by anybody else are moved to `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater.quarantine` (Administrators only) and are never adopted. Folders are taken over and their content is checked the same way. Links are removed.
- The orchestrator additionally refuses a `settings.json` whose owner is not `SYSTEM` or Administrators.
- **Everything under the data folder is readable by every local user**, because the user task needs the configuration, the notification queue and the `Specifications` files. Do not put secrets in there that users must not see.
- The scripts that the tasks start live under `%ProgramFiles%` and are protected by its default permissions.
- Keep license keys and similar files out of the repository. `.gitignore` already excludes `settings.json`, `*Key.txt`, `*.lic`, `*.pfx` and `*.p12`.

## Runtime Locations

| Purpose | Path |
| --- | --- |
| Program files | `%ProgramFiles%\Snowmountainer\WingetEnterpriseUpdater\` (`Modules\`, `PSRun\`) |
| Configuration | `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Config\settings.json` |
| Specifications | `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Specifications\` |
| System logs, lock and state | `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\` (`Logs\`, `orchestrator.lock`, `last-system-run.json`, `Notifications\`) |
| User logs, lock and state | `%LocalAppData%\Snowmountainer\WingetEnterpriseUpdater\` (`Logs\`, `orchestrator.lock`, `notification-state.json`) |
| Registry policy | `HKLM\SOFTWARE\Policies\Snowmountainer\WingetEnterpriseUpdater` |
| Installer log | `%SystemRoot%\Logs\Software\WingetEnterpriseUpdater_Deploy.log` |

The updater writes one log file per day and context, named `Core-Orchestrator_<yyyyMMdd>.log`.

## Repository Structure

```
WingetEnterpriseUpdater/
├── Deploy.ps1                    Installer: Install, Uninstall, Repair
├── Assets/                       Logo
├── Files/
│   ├── Config/                   settings.example.json
│   ├── Modules/                  Core-Orchestrator.ps1, Invoke-WinGetWorker.ps1
│   ├── PolicyDefinitions/        ADMX and ADML (en-US, de-DE)
│   ├── PSRun/                    PSRun.exe
│   └── Specifications/           Files for CopyFile / CopyDirectory PostTasks
├── SupportFiles/
│   └── Microsoft.WinGet.Client/  Optional: the module in a <version> subfolder
├── LICENSE
└── README.md
```

## PSRun

`Files\PSRun\PSRun.exe` is a build of [PSRun](https://github.com/snowmountainer/PSRun), a small launcher that runs a `.ps1` file in a hidden PowerShell process and returns its exit code. The user task starts the orchestrator through it, so that no console window flashes at logon. Only `-File` is supported. If `PSRun.exe` is missing, the task starts `powershell.exe -WindowStyle Hidden` instead, and a window may flash briefly.

## License

Released under the [MIT License](LICENSE).
