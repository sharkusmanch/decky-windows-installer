# decky-windows-installer

A PowerShell installer for [Decky Loader](https://github.com/SteamDeckHomebrew/decky-loader) on Windows. Single script, no compilation, fully auditable, with a working uninstall.

## Disclaimer

**Decky Loader on Windows is unofficial.** The Decky Loader team does not support Windows installations and will not help with issues caused by this installer or any Windows-specific behavior. Use at your own risk.

## Requirements

- Windows 10 or 11
- Steam installed
- PowerShell 5.1+ (built into Windows) or PowerShell 7+
- Python 3.x on PATH (required by Decky plugins themselves, not the installer)
- Administrator privileges **only** if Steam is installed in a location the current user cannot write to (typically `C:\Program Files (x86)\Steam`). The script detects this at runtime and tells you if elevation is needed.

## Install

**Close Steam completely before installing or updating.** Download the installer to the current directory in PowerShell. Inspect the script before running it. To pin the installer itself, replace `main` in the URL with a commit SHA.

```powershell
Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/sharkusmanch/decky-windows-installer/main/Install-DeckyLoader.ps1' -OutFile .\Install-DeckyLoader.ps1
```

Run the installer. The default installs upstream's latest stable release, currently Decky v4.0.0, which works with the current stable Steam client.

```powershell
.\Install-DeckyLoader.ps1
```

Decky v3.x no longer loads on stable Steam since the client update of 2026-12-16 ([decky-loader#1027](https://github.com/SteamDeckHomebrew/decky-loader/issues/1027)). Its frontend throws `Cannot read properties of undefined (reading 'push')` and the Decky tab never appears. Rerun the installer to move to v4. Use `-Prerelease` only to try upstream prereleases ahead of a stable release.

The default follows upstream's latest stable release. `-Prerelease` selects the highest version across stable releases and prereleases, so a stable release wins over its own prereleases. Use `-Version` to pin a specific tag.

The installer downloads both Windows executables from [Decky Loader's releases](https://github.com/SteamDeckHomebrew/decky-loader/releases). It checks each file against the SHA256 digest GitHub recorded for that asset. A missing asset, missing or invalid digest, or hash mismatch stops the install before the current loader is stopped or replaced.

### After install

1. Start Steam normally. No special shortcut or launch flags are needed.
2. Enter Big Picture Mode.
3. Press **Ctrl + 2** (or Steam button + A on a controller) to open the Quick Access Menu (QAM) and select Decky's tab.

## Parameters

Use only one of `-Prerelease`, `-Version` and `-Source`. Omit all three for the latest stable release.

| Parameter | Description |
|---|---|
| `-Prerelease` | Select the highest upstream version, including prereleases such as `v4.0.0-pre2`. |
| `-Version <tag>` | Install an exact upstream release tag, including the leading `v`. |
| `-Source <path>` | Use a local ZIP or folder with `PluginLoader.exe` and `PluginLoader_noconsole.exe` at its root. URLs are unsupported. |
| `-ExpectedSha256 <hash>` | Optionally verify a local ZIP against a known SHA256 before extraction. Only valid with a ZIP supplied via `-Source`. |
| `-NoAutoStart` | Skip creating the Startup shortcut. Leaves any existing shortcut in place. |
| `-NoLaunch` | Skip launching PluginLoader after installation. |
| `-Force` | Bypass the Steam-running check. Digest verification still applies. |
| `-Uninstall` | Remove the installation using its manifest, preserving user data by default. |
| `-PurgeUserData` | Also delete the entire `%USERPROFILE%\homebrew` directory during uninstall. |
| `-WhatIf` | Preview changes without downloading binaries or modifying the installation. Upstream previews still query release metadata. |
| `-Confirm` | Ask for confirmation before applying changes. |

Run `Get-Help .\Install-DeckyLoader.ps1 -Detailed` for the script's built-in help.

## Examples

Pin a specific upstream version, for example on Steam beta.

```powershell
.\Install-DeckyLoader.ps1 -Version v4.0.0-pre2
```

Install from a trusted local ZIP or folder. Supply the correct binaries for the machine's architecture. For a ZIP, optionally add `-ExpectedSha256` with the archive's known hash.

```powershell
.\Install-DeckyLoader.ps1 -Source 'C:\Downloads\PluginLoader-Win.zip'
.\Install-DeckyLoader.ps1 -Source 'C:\Downloads\Decky'
```

Install without creating a Startup shortcut or starting the loader.

```powershell
.\Install-DeckyLoader.ps1 -NoAutoStart -NoLaunch
```

Preview an uninstall, then remove Decky while keeping plugins, themes and settings.

```powershell
.\Install-DeckyLoader.ps1 -Uninstall -WhatIf
.\Install-DeckyLoader.ps1 -Uninstall
```

To also delete **all data in `%USERPROFILE%\homebrew`**, use

```powershell
.\Install-DeckyLoader.ps1 -Uninstall -PurgeUserData
```

## What it does

### Install or update

1. Finds Steam through the registry or the default install path. Checks for running Steam processes and probes write access if it needs to create the CEF debugging flag.
2. Resolves the requested release and selects ARM64 when `$env:PROCESSOR_ARCHITECTURE` is `ARM64`, otherwise x64. For a local source it skips the release lookup.
3. Stages both executables in a temporary directory. Verifies each upstream download. For a local ZIP, checks the optional archive hash, validates the ZIP and checks every entry for path traversal before extracting only the two required files.
4. Stops the existing loader. Creates `homebrew\services` and Steam's `.cef-enable-remote-debugging` flag as needed. Installs the files under the names in the table below.
5. Removes a legacy **Steam (Decky)** desktop shortcut if present. Creates **Decky Loader.lnk** in Startup unless `-NoAutoStart` was specified.
6. Logs file hashes and reports the no-console executable's Authenticode status. Starts the no-console loader unless `-NoLaunch` was specified.

The installer updates a v3 manifest as it works. It records the source, upstream tag and architecture where applicable, file hashes and the changes to reverse on uninstall. The manifest lives outside `homebrew` so Decky's settings migration leaves it alone.

### Uninstall

The installer reads v2 and v3 manifests. It stops PluginLoader, checks recorded paths against allowed roots and removes the installed binaries and recorded shortcuts. It removes the CEF flag only if the installer created it and reverts any recorded legacy Steam autostart patch. It then removes the manifest.

Plugins, settings and themes stay in place unless you specify `-PurgeUserData`. A purge refuses to traverse reparse points such as symlinks or junctions.

## Files written

| Path | Purpose |
|---|---|
| `<SteamInstall>\.cef-enable-remote-debugging` | Allows Decky to attach to Steam's CEF |
| `%USERPROFILE%\homebrew\services\PluginLoader.exe` | Console loader |
| `%USERPROFILE%\homebrew\services\PluginLoader_noconsole.exe` | Loader for normal use and Startup |
| `%LOCALAPPDATA%\decky-installer\install-manifest.json` | Uninstall manifest |
| `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\Decky Loader.lnk` | Autostart shortcut |
| `%LOCALAPPDATA%\decky-installer\install.log` | Persistent log |
| `%TEMP%\decky-installer-<guid>\` | Staging directory removed on success or failure |

## Building Decky for Windows

Upstream publishes Windows executables directly on its [GitHub releases](https://github.com/SteamDeckHomebrew/decky-loader/releases). This repository provides the Windows installer. It no longer builds or republishes Decky. No compilation is required.

| Installed name | x64 upstream asset | ARM64 upstream asset |
|---|---|---|
| `PluginLoader.exe` | `PluginLoader-win.exe` | `PluginLoader-win-arm64.exe` |
| `PluginLoader_noconsole.exe` | `PluginLoader-win-noconsole.exe` | `PluginLoader-win-arm64-noconsole.exe` |

Windows assets are available on `v3.3.0-pre1` and `v3.3.0`. Older releases such as `v3.2.10` lack them. The installer checks the selected release for both required assets and their digests. It never falls back to a different version.

## Steam's `-dev` flag is not required

Earlier versions of this installer created a **Steam (Decky)** desktop shortcut that launched `steam.exe -dev`, and offered a `-PatchSteamAutoStart` switch that appended `-dev` to Steam's `HKCU\...\Run\Steam` autostart command. Both were based on the belief that Decky needs `-dev` to inject its UI.

That is not the case. Verified on 2026-09-11 against Steam's own `ExecCommandLine` log (the process command line is unreliable — Steam re-execs itself and the surviving `steam.exe` shows no arguments either way): with Steam launched as a bare `steam.exe`, Decky injected into `SharedJSContext`, `DeckyPluginLoader` and `DeckyBackend` were both present, all enabled plugins loaded, and the Decky tab rendered in the Quick Access Menu.

Both mechanisms have been removed. Start Steam however you like, including via Steam's own "Launch at startup" setting.

If you previously ran `-PatchSteamAutoStart`, your registry still carries the flag. It is harmless, and `-Uninstall` still reverts it; a normal install will tell you it is there.

## QAM "update available" notification

Decky reports Windows as unsupported and its built-in updater only replaces files on Linux. A QAM notification can appear even though Decky cannot apply the update on Windows.

**Close Steam and rerun the installer to update.** Use `.\Install-DeckyLoader.ps1` for the latest stable release, or add `-Prerelease` to try upstream prereleases. The installer replaces both binaries and restarts the loader while preserving user data. If you pinned a tag with `-Version`, change the tag or omit the pin to move to another release.

## Known issues

- **"Failed to execute script 'build_config'".** This repository's old v4 prerelease ZIPs have a startup bug. On Steam beta, rerun the current installer with `-Prerelease` to replace them with upstream executables.
- **Windows Defender / SmartScreen** may flag `PluginLoader.exe`. The script logs the binary's SHA256 and Authenticode signature status so you can compare against an expected value before launch. You may need to add `homebrew\services` to your antivirus exclusions.
- **"Unsupported Installation!" toast (v3.3.0+).** From v3.3.0 Decky reports every non-Linux install as unsupported and shows this toast when it starts. It is informational: Decky and plugins keep working.
- **Port 1337 conflicts.** Decky listens on port 1337. Other software (notably Razer Synapse) can claim that port and prevent Decky from starting.
- **Plugin compatibility on Windows is limited.** Confirmed working: Audio Loader, CSS Loader, IsThereAnyDeal For Deck, PlayCount, PlayTime, ProtonDB Badges, SteamGridDB, TabMaster, Web Browser. Other plugins may not work or may not display correctly.

## Security notes

- Upstream downloads require matching GitHub SHA256 digests. These checks depend on GitHub and the upstream release account. They do not independently authenticate the publisher or verify the installer script.
- Use only trusted local sources. You can verify a ZIP with a separately obtained SHA256. Local folders have no upstream integrity check.
- Use `-NoLaunch` to inspect the installed files before running them. The installer logs their SHA256 hashes and the no-console executable's Authenticode status.
- ZIP extraction is restricted to the two expected root filenames. Uninstall checks recorded paths before deletion and refuses to purge across reparse points.

## License

[MIT](LICENSE)
