# Winget Enterprise Updater

Enterprise-grade Windows Package Manager (`winget`) automation and configuration orchestrator written in PowerShell 5.1. Designed for managed Windows 10 and Windows 11 endpoints operating under both `NT AUTHORITY\SYSTEM` and standard user contexts, with full Group Policy (ADMX/ADML) and Intune registry policy precedence.

## Key Features

- **Dual-Backend WinGet Execution:** Uses the `Microsoft.WinGet.Client` PowerShell module when available and automatically falls back to `winget.exe` CLI when running under `NT AUTHORITY\SYSTEM` or when WinRT out-of-process COM activation is restricted.
- **Two-Phase Orchestration:**
    - **Phase 1 (`RequiredPackages`):** Enforces baseline applications, optional missing-package installations (`InstallIfMissing`), per-package scopes (`System` / `User`), silent installer overrides (`InstallerOverride`), and declarative `PostTasks`.
    - **Phase 2 (`UpdateMode`):** Updates installed packages using `AllExceptBlacklist`, `WhitelistOnly`, or `Disabled` mode while respecting `ProcessMap` and `TargetScope`.
- **Declarative Post-Deployment Tasks (`PostTasks`):**
    - `RemoveDesktopShortcuts`: Removes matching `.lnk` shortcuts from the Public or User Desktop.
    - `CopyFile` \& `CopyDirectory`: Deploys license files, configuration templates, or roaming user profile assets (`%APPDATA%`) with `Overwrite` protection and root-path safeguards.
    - `DeleteFile` \& `DeleteDirectory`: Removes obsolete files or recursively cleans up directories with built-in protection against root and profile directories.
    - `SetRegistryValue`: Creates or updates `HKLM` and `HKCU` values (`String`, `ExpandString`, `DWord`, `QWord`, `MultiString`).
- **User Roaming Profile Support:** When a machine-scoped application is already present (`AlreadyUpToDate`) and `InstallIfMissing` is `false`, `User`-context runs execute `PostTasks` to seed user-specific settings into `%APPDATA%`.
- **Process-Aware Deferrals \& User Notifications:** Skips updates when mapped application processes are running, queues `SYSTEM` run events (`pending-system.json`), and displays native Windows Toast notifications in user sessions.
- **Scheduled Task Synchronization \& Cooldown:** Automatically aligns the `SYSTEM` scheduled task's daily and logon triggers with policy settings and enforces a configurable execution cooldown.
- **Full GPO Support (`de-DE`** **\&** **`en-US`):** Includes ADMX/ADML templates covering all general settings, package lists, and `PostTasks`.

## Repository Structure

```
WingetEnterpriseUpdater/
├── .gitignore
├── Invoke-AppDeployToolkit.ps1
├── LICENSE
├── README.md
├── Assets/
│   ├── Snowmountainer-WingetEnterpriseUpdater-Logo-512x512.png
│   └── Snowmountainer-WingetEnterpriseUpdater-Logo.svg
├── Files/
│   ├── Config/
│   │   ├── settings.example.json
│   │   └── settings.json
│   ├── Logs/
│   │   └── .gitkeep
│   ├── Modules/
│   │   ├── Core-Orchestrator.ps1
│   │   └── Invoke-WinGetWorker.ps1
│   ├── PolicyDefinitions/
│   │   ├── Snowmountainer.admx
│   │   ├── WingetEnterpriseUpdater.admx
│   │   ├── de-DE/
│   │   │   ├── Snowmountainer.adml
│   │   │   └── WingetEnterpriseUpdater.adml
│   │   └── en-US/
│   │       ├── Snowmountainer.adml
│   │       └── WingetEnterpriseUpdater.adml
│   ├── PSRun/
│   │   ├── .gitkeep
│   │   └── PSRun.exe
│   └── Specifications/
│       └── .gitkeep
└── SupportFiles/
    ├── Icon.png
    └── Microsoft.WinGet.Client/
        └── .gitkeep


```

## Runtime Locations

To keep `C:\Program Files` strictly read-only at runtime, all logs, locks, state files, and configurations are stored under `%ProgramData%` and `%LocalAppData%`:

| **Purpose** | **Path** |
| --- | --- |
| Program Modules | `C:\Program Files\Snowmountainer\WingetEnterpriseUpdater\Modules\` |
| Local Configuration | `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Config\settings.json` |
| System Logs \& State | `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Logs\` |
| User Logs \& State | `%LocalAppData%\Snowmountainer\WingetEnterpriseUpdater\Logs\` |
| Registry Policies | `HKLM\SOFTWARE\Policies\Snowmountainer\WingetEnterpriseUpdater` |

## Configuration \& Policy Precedence

1. **Registry Policies (`HKLM\SOFTWARE\Policies\Snowmountainer\WingetEnterpriseUpdater`)** — highest priority (managed via GPO or MDM/Intune).
2. **Local JSON Configuration (`%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Config\settings.json`)** — baseline configuration.
3. **Built-in Script Defaults** — fallback values if neither policy nor JSON specifies a setting.

### Quick Start

1. Copy `Modules\Core-Orchestrator.ps1` and `Modules\Invoke-WinGetWorker.ps1` to `C:\Program Files\Snowmountainer\WingetEnterpriseUpdater\Modules\`.
2. Copy `Config\settings.example.json` to `%ProgramData%\Snowmountainer\WingetEnterpriseUpdater\Config\settings.json` and customize it for your environment.
3. *(Optional)* Copy the files from `PolicyDefinitions\` into your Active Directory Central Store (`\\<domain>\SYSVOL\<domain>\Policies\PolicyDefinitions`) or `C:\Windows\PolicyDefinitions`.
4. Run manually to verify:\
   \# System context run\
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\\Program Files\\Snowmountainer\\WingetEnterpriseUpdater\\Modules\\Core-Orchestrator.ps1"\
   \
   \# User context run (e.g., via User Logon Scheduled Task)\
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\\Program Files\\Snowmountainer\\WingetEnterpriseUpdater\\Modules\\Core-Orchestrator.ps1" -OverrideScope User

## PostTasks Reference

### `RemoveDesktopShortcuts`

Removes matching `.lnk` files from `%Public%\Desktop` (`System`) or the user's Desktop (`User`).

```
{
  "Type": "RemoveDesktopShortcuts",
  "NamePattern": "*7-Zip*"
}
```

### `CopyFile` \& `CopyDirectory`

Copies a file or recursively copies a directory with environment variable expansion and optional overwrite control (`Overwrite` defaults to `true`).

```
{
  "Type": "CopyFile",
  "SourcePath": "%ProgramData%\\Snowmountainer\\WingetEnterpriseUpdater\\Specifications\\Vendor.ExampleApp\\Roaming\\ExampleApp\\config.toml",
  "DestinationPath": "%APPDATA%\\ExampleApp\\config.toml",
  "Overwrite": false
}
```

### `DeleteFile` \& `DeleteDirectory`

Deletes a target file or recursively deletes a target directory. Protected root and profile directories (`C:\`, `%SystemRoot%`, `%ProgramFiles%`, `%ProgramData%`, `%AppData%`, `%LocalAppData%`, `%UserProfile%`) are blocked automatically.

```
{
  "Type": "DeleteDirectory",
  "Path": "%APPDATA%\\ExampleApp\\LegacyCache"
}
```

### `SetRegistryValue`

Creates or updates registry values under `HKLM` (requires elevation) or `HKCU`. Supported `ValueType` options: `String`, `ExpandString`, `DWord`, `QWord`, `MultiString`.

```
{
  "Type": "SetRegistryValue",
  "Hive": "HKLM",
  "KeyPath": "SOFTWARE\\Vendor\\ExampleApp",
  "ValueName": "AllowedModules",
  "Value": ["Core", "Reporting"],
  "ValueType": "MultiString"
}
```

## GPO Policy Format for `PostTasks`

When configuring `PostTasks` via Group Policy under `Computer Configuration > Administrative Templates > Snowmountainer > Winget Enterprise Updater > PostTasks`:

- **Value Name:** `<PackageId>` (or `<PackageId>#1`, `<PackageId>#2` when defining multiple tasks of the same type for one package).
- **Value Data:**
    - `CopyFile` / `CopyDirectory`: `SourcePath|DestinationPath|Overwrite`
    - `DeleteFile` / `DeleteDirectory`: `TargetPath`
    - `SetRegistryValue`: `Hive|KeyPath|ValueName|Value|ValueType` (for `MultiString`, separate items with `|`, e.g. `HKLM|SOFTWARE\Vendor\App|Modules|Item1|Item2|MultiString`)

## Requirements

- Windows 10 (1809+) or Windows 11
- Windows PowerShell 5.1
- App Installer / `winget.exe` (and optionally the `Microsoft.WinGet.Client` PowerShell module)

## License

See [LICENSE](https://www.google.com/search?q=LICENSE) for details.
