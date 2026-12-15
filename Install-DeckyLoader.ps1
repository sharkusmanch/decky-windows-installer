#Requires -Version 5.1

<#
.SYNOPSIS
    Install or uninstall Decky Loader on Windows.

.DESCRIPTION
    Downloads Decky Loader's official Windows executables from the latest
    stable upstream release. Selects ARM64 on ARM64 and x64 otherwise.
    Both executables must match their GitHub SHA256 digests. Rerun to update.
    Use Decky v3.x on stable Steam and a v4 prerelease on Steam beta.

    Windows installations are unofficial. Close Steam before installing.
    Elevation is needed only if the Steam directory requires it.

    Logs and the uninstall manifest are stored in %LOCALAPPDATA%\decky-installer.
    Temporary staging files are removed after installation or failure.

.PARAMETER Uninstall
    Reverse a previous installation using the manifest.

.PARAMETER Prerelease
    Include prereleases when selecting the highest upstream version.
    A stable release wins over its own prereleases.

.PARAMETER Version
    Install an exact upstream release tag, such as v4.0.0-pre2.
    Cannot be combined with -Prerelease or -Source.

.PARAMETER Source
    Use a local zip or directory containing PluginLoader.exe and
    PluginLoader_noconsole.exe at the root. No upstream verification is
    performed. Cannot be combined with -Prerelease or -Version.

.PARAMETER ExpectedSha256
    Check a local zip's SHA256 before extraction. Only valid with a zip
    supplied via -Source.

.PARAMETER NoAutoStart
    Skip the Startup folder shortcut.

.PARAMETER NoLaunch
    Don't start PluginLoader at the end of installation.

.PARAMETER PurgeUserData
    On uninstall, also delete %USERPROFILE%\homebrew (plugins, settings,
    themes). Default uninstall preserves user data. Refuses to recurse
    across reparse points (junctions / symlinks).

.PARAMETER Force
    Skip the "Steam is running" guard.

.EXAMPLE
    .\Install-DeckyLoader.ps1
    Install the latest stable upstream release.

.EXAMPLE
    .\Install-DeckyLoader.ps1 -Prerelease
    Install the newest version, including prereleases.

.EXAMPLE
    .\Install-DeckyLoader.ps1 -Version v4.0.0-pre2
    Install a specific upstream release.

.EXAMPLE
    .\Install-DeckyLoader.ps1 -Source 'C:\Downloads\PluginLoader Win.zip'
    Install from a local zip.

.EXAMPLE
    .\Install-DeckyLoader.ps1 -Uninstall -WhatIf
    Preview an uninstall.

.EXAMPLE
    .\Install-DeckyLoader.ps1 -Uninstall -PurgeUserData
    Reverse the install and delete the entire homebrew directory.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact='Medium', DefaultParameterSetName='Latest')]
param(
    [Parameter(ParameterSetName='Uninstall')]
    [switch]$Uninstall,
    [Parameter(ParameterSetName='Local')]
    [ValidateNotNullOrEmpty()]
    [string]$Source,
    [Parameter(ParameterSetName='Latest')]
    [switch]$Prerelease,
    [Parameter(ParameterSetName='Pinned')]
    [ValidateNotNullOrEmpty()]
    [string]$Version,
    [Parameter(ParameterSetName='Local')]
    [ValidateNotNullOrEmpty()]
    [string]$ExpectedSha256,
    [switch]$NoAutoStart,
    [switch]$NoLaunch,
    [Parameter(ParameterSetName='Uninstall')]
    [switch]$PurgeUserData,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ReleasesApi = 'https://api.github.com/repos/SteamDeckHomebrew/decky-loader/releases'
$LoaderNames = 'PluginLoader.exe', 'PluginLoader_noconsole.exe'

# --- paths
$HomebrewDir   = Join-Path $env:USERPROFILE 'homebrew'
$ServicesDir   = Join-Path $HomebrewDir 'services'
$LogDir        = Join-Path $env:LOCALAPPDATA 'decky-installer'
$LogPath       = Join-Path $LogDir 'install.log'
# Manifest lives outside homebrew\ because Decky's settings.py migrates
# dotfiles in homebrew\ into homebrew\settings\ on startup, which collides
# with our manifest and crashes Decky.
$ManifestPath  = Join-Path $LogDir 'install-manifest.json'
$DesktopPath   = [Environment]::GetFolderPath('Desktop')
$StartupPath   = [Environment]::GetFolderPath('Startup')
$ShortcutDecky = Join-Path $DesktopPath 'Steam (Decky).lnk'
$ShortcutAuto  = Join-Path $StartupPath 'Decky Loader.lnk'

if (-not $WhatIfPreference -and -not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

# --- helpers

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','DEBUG')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'o'
    $line = "[$ts] [$Level] $Message"
    switch ($Level) {
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'DEBUG' { Write-Verbose $line }
        default { Write-Host $line }
    }
    if (-not $WhatIfPreference) { Add-Content -LiteralPath $LogPath -Value $line }
}

function Test-Administrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-WriteAccess {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return $false }
    $probe = Join-Path $Path ".decky-installer-write-test-$([guid]::NewGuid().Guid)"
    try {
        [IO.File]::WriteAllText($probe, '')
        Remove-Item $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Test-PathUnderRoot {
    param([string]$Candidate, [string[]]$Roots)
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    try { $abs = [IO.Path]::GetFullPath($Candidate) } catch { return $false }
    $sep = [IO.Path]::DirectorySeparatorChar
    foreach ($root in $Roots) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        try { $absRoot = [IO.Path]::GetFullPath($root) } catch { continue }
        $absRootTrimmed = $absRoot.TrimEnd($sep)
        if (-not $absRoot.EndsWith($sep)) { $absRoot += $sep }
        if ($abs.StartsWith($absRoot, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ([string]::Equals($abs, $absRootTrimmed, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-ExpectedSha256Format {
    param([Parameter(Mandatory)][string]$Value)
    $v = $Value.Trim() -replace '^0x',''
    if ($v -notmatch '^[0-9A-Fa-f]{64}$') {
        throw "ExpectedSha256 is not a valid 64-character hex string."
    }
    return $v.ToUpper()
}

function Get-SteamPath {
    foreach ($p in @(
        'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam',
        'HKLM:\SOFTWARE\Valve\Steam',
        'HKCU:\SOFTWARE\Valve\Steam'
    )) {
        $v = (Get-ItemProperty -Path $p -Name 'InstallPath' -ErrorAction SilentlyContinue).InstallPath
        if ($v -and (Test-Path $v)) { return $v }
    }
    $default = Join-Path ${env:ProgramFiles(x86)} 'Steam'
    if (Test-Path $default) { return $default }
    throw 'Could not find Steam installation. Is Steam installed?'
}

function Test-SteamRunning {
    foreach ($name in 'steam','steamwebhelper','steamservice') {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

function Stop-PluginLoader {
    foreach ($name in 'PluginLoader','PluginLoader_noconsole') {
        Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Log "Stopping $($_.ProcessName) (pid $($_.Id))"
            try { $_ | Stop-Process -Force -ErrorAction Stop }
            catch { Write-Log "Could not stop $($_.ProcessName): $($_.Exception.Message)" 'WARN' }
        }
    }
}

function New-Shortcut {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$TargetPath,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [string]$Description
    )
    $ws = New-Object -ComObject WScript.Shell
    try {
        $sc = $ws.CreateShortcut($Path)
        $sc.TargetPath = $TargetPath
        if ($Arguments)        { $sc.Arguments = $Arguments }
        if ($WorkingDirectory) { $sc.WorkingDirectory = $WorkingDirectory }
        if ($Description)      { $sc.Description = $Description }
        $sc.Save()
    } finally {
        [Runtime.InteropServices.Marshal]::ReleaseComObject($ws) | Out-Null
    }
}

function Test-ZipFile {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $bytes = [byte[]]::new(4)
        $fs = [IO.File]::OpenRead($Path)
        try { $null = $fs.Read($bytes, 0, 4) } finally { $fs.Dispose() }
        if (-not ($bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B -and $bytes[2] -eq 0x03 -and $bytes[3] -eq 0x04)) {
            return $false
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $z = [IO.Compression.ZipFile]::OpenRead($Path)
        try { return ($z.Entries.Count -gt 0) } finally { $z.Dispose() }
    } catch {
        return $false
    }
}

function Expand-ZipSafe {
    # Zip-Slip-checked extraction. Validates each entry's resolved path is
    # under $Destination before extracting, so a malicious archive cannot
    # write outside the target directory via ..\ entries.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($entry in $z.Entries) {
            $candidate = [IO.Path]::Combine($Destination, $entry.FullName)
            if ([IO.Path]::IsPathRooted($entry.FullName) -or
                -not (Test-PathUnderRoot -Candidate $candidate -Roots @($Destination))) {
                throw "Refusing to extract: zip entry '$($entry.FullName)' would escape $Destination"
            }
        }
        # Only write the two expected names, never paths taken from the archive.
        foreach ($name in $LoaderNames) {
            $entries = @($z.Entries | Where-Object { $_.FullName -eq $name })
            if ($entries.Count -ne 1) { throw "Expected exactly one $name at the zip root." }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], (Join-Path $Destination $name))
        }
    } finally {
        $z.Dispose()
    }
}

function Save-Manifest {
    param([Parameter(Mandatory)][object]$Manifest)
    if ($WhatIfPreference) {
        Write-Log "WhatIf: would write manifest to $ManifestPath" 'DEBUG'
        return
    }
    $json = $Manifest | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($ManifestPath, $json, [Text.UTF8Encoding]::new($false))
}

function Read-Manifest {
    if (-not (Test-Path $ManifestPath)) { return $null }
    try {
        return Get-Content $ManifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        Write-Log "Manifest at $ManifestPath is unreadable: $($_.Exception.Message)" 'WARN'
        return $null
    }
}

function Show-BinaryProvenance {
    param([Parameter(Mandatory)][string]$Path)
    $hash = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
    Write-Log "  $((Split-Path -Leaf $Path)) SHA256: $hash"
    try {
        $sig = Get-AuthenticodeSignature -FilePath $Path
        Write-Log "  Signature: $($sig.Status)"
        if ($sig.SignerCertificate) {
            Write-Log "  Signer:    $($sig.SignerCertificate.Subject)"
        } else {
            Write-Log '  Signer:    <unsigned>' 'WARN'
        }
    } catch {
        Write-Log "  Could not read Authenticode: $($_.Exception.Message)" 'WARN'
    }
}

function Resolve-DeckyRelease {
    param([string]$Version, [switch]$Prerelease)
    $request = @{
        UseBasicParsing = $true
        UserAgent = 'decky-installer-ps/3.0'
        Headers = @{ Accept = 'application/vnd.github+json' }
    }
    if ($Version) {
        $tag = [uri]::EscapeDataString($Version)
        Write-Log "Looking up upstream release $Version"
        try {
            $release = Invoke-RestMethod -Uri "$ReleasesApi/tags/$tag" @request
        } catch {
            if ($_.Exception.Response.StatusCode -eq 404) {
                throw "No upstream Decky release found for tag '$Version'."
            }
            throw
        }
        if ($release.draft -or $release.tag_name -cne $Version) {
            throw "No published upstream Decky release found for tag '$Version'."
        }
        return $release
    }
    if (-not $Prerelease) {
        Write-Log 'Looking up the latest stable upstream release'
        return Invoke-RestMethod -Uri "$ReleasesApi/latest" @request
    }

    Write-Log 'Looking up the newest upstream version (including prereleases)'
    $best = $null
    $bestKey = $null
    $page = 1
    do {
        $releases = Invoke-RestMethod -Uri "$($ReleasesApi)?per_page=100&page=$page" @request
        foreach ($r in $releases) {
            if ($r.draft -or $r.tag_name -notmatch '^v(\d+)\.(\d+)\.(\d+)(?:-pre(\d+))?$') { continue }
            # Sort numerically, with a stable version after all its own prereleases.
            $pre = if ($Matches[4]) { [int]$Matches[4] } else { [int]::MaxValue }
            $key = [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], $pre)
            if ($key -gt $bestKey) {
                $best = $r
                $bestKey = $key
            }
        }
        $page++
    } while ($releases.Count -eq 100)
    if (-not $best) { throw 'No published upstream Decky versions found.' }
    return $best
}

function Get-DeckyAssetMap {
    param([object]$Release, [string]$Architecture)
    $prefix = if ($Architecture -eq 'arm64') { 'PluginLoader-win-arm64' } else { 'PluginLoader-win' }
    $names = @{
        'PluginLoader.exe'           = "$prefix.exe"
        'PluginLoader_noconsole.exe' = "$prefix-noconsole.exe"
    }
    $assets = @{}
    foreach ($name in $LoaderNames) {
        $remoteName = $names[$name]
        $matching = @($Release.assets | Where-Object { $_.name -ceq $remoteName })
        if ($matching.Count -ne 1 -or -not $matching[0].browser_download_url) {
            throw "Decky $($Release.tag_name) lacks the Windows $Architecture asset '$remoteName'. Choose a release with Windows executables (v3.3.0 or newer recommended)."
        }
        $asset = $matching[0]
        if ($asset.digest -isnot [string] -or $asset.digest -notmatch '^sha256:([a-fA-F0-9]{64})\z') {
            throw "Missing or invalid SHA256 digest for $remoteName on $($Release.tag_name)."
        }
        $assets[$name] = [pscustomobject]@{
            Url = $asset.browser_download_url
            Sha256 = $Matches[1].ToUpperInvariant()
        }
    }
    return $assets
}

function Get-VerifiedFileHash {
    param([string]$Path, [string]$Expected)
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    Write-Log "  $(Split-Path -Leaf $Path) SHA256: $hash"
    if ($Expected -and $hash -ne $Expected) {
        throw "SHA256 mismatch for $(Split-Path -Leaf $Path). Expected $Expected, got $hash."
    }
    return $hash
}

function Get-SteamAutoStartCommand {
    # Returns the current value of HKCU\...\Run\Steam, or $null if absent.
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    return (Get-ItemProperty -Path $key -Name 'Steam' -ErrorAction SilentlyContinue).Steam
}

function Set-SteamAutoStartCommand {
    param([Parameter(Mandatory)][string]$Value)
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    Set-ItemProperty -Path $key -Name 'Steam' -Value $Value
}

function Test-SteamAutoStartHasDev {
    param([string]$Command)
    if (-not $Command) { return $false }
    return [bool]($Command -match '(^|\s)-dev(\s|$)')
}

function Remove-DirectorySafe {
    # Removes $Path recursively but refuses to traverse reparse points
    # (junctions / symlinks), which could redirect deletion outside the
    # intended subtree.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return }
    $root = Get-Item -Path $Path -Force
    if (($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to remove reparse point at $Path"
    }
    Get-ChildItem -Path $Path -Recurse -Force -ErrorAction Stop | ForEach-Object {
        if (($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to recurse: reparse point detected at $($_.FullName)"
        }
    }
    Remove-Item -Path $Path -Recurse -Force
}

# --- main flows

function Invoke-Install {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Source,
        [switch]$Prerelease,
        [string]$Version,
        [string]$ExpectedSha256,
        [switch]$NoAutoStart,
        [switch]$NoLaunch,
        [switch]$Force
    )
    Write-Log '== Decky Loader install =='

    $sourcePath = $null
    $isZip = $false
    $expected = $null
    if ($Source) {
        if ($Source -match '^[a-z][a-z0-9+.-]*://' -or -not (Test-Path -LiteralPath $Source)) {
            throw '-Source must be an existing local zip file or directory.'
        }
        $item = Get-Item -LiteralPath $Source -Force
        if ($item.PSProvider.Name -ne 'FileSystem' -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '-Source must be a regular zip file or directory, not a reparse point.'
        }
        $sourcePath = $item.FullName
        $isZip = -not $item.PSIsContainer
    }
    if ($ExpectedSha256) {
        if (-not $isZip) { throw '-ExpectedSha256 requires a local zip with -Source.' }
        $expected = Test-ExpectedSha256Format -Value $ExpectedSha256
    }

    $steamPath = Get-SteamPath
    Write-Log "Steam path: $steamPath"
    $steamExe = Join-Path $steamPath 'steam.exe'
    if (-not (Test-Path $steamExe)) { throw "steam.exe not found at $steamExe" }

    if ((Test-SteamRunning) -and -not $Force) {
        throw 'Steam (or a helper like steamwebhelper) is running. Close Steam first, or re-run with -Force.'
    }

    $cefFlag = Join-Path $steamPath '.cef-enable-remote-debugging'
    $cefAlreadyExists = Test-Path $cefFlag
    if (-not $WhatIfPreference -and -not $cefAlreadyExists -and -not (Test-WriteAccess -Path $steamPath)) {
        $hint = if (Test-Administrator) {
            "Even as Administrator. Check folder permissions on $steamPath."
        } else {
            'Re-run from an elevated PowerShell (right-click PowerShell -> Run as Administrator).'
        }
        throw "Cannot write to Steam install dir. $hint"
    }

    $assets = $null
    $tag = $null
    $architecture = $null
    if ($sourcePath) {
        $origin = $sourcePath
        Write-Log "Using local source: $sourcePath"
    } else {
        $release = Resolve-DeckyRelease -Version $Version -Prerelease:$Prerelease
        $tag = $release.tag_name
        $architecture = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
        $assets = Get-DeckyAssetMap -Release $release -Architecture $architecture
        $origin = $release.html_url
        Write-Log "Selected Decky $tag for Windows $architecture"
    }

    $pluginLoaderNoConsole = Join-Path $ServicesDir 'PluginLoader_noconsole.exe'
    if (-not $PSCmdlet.ShouldProcess($ServicesDir, "Stop PluginLoader and install both executables from $origin")) {
        if ($WhatIfPreference) {
            if (-not $cefAlreadyExists) { Write-Log "Would create $cefFlag" }
            if (-not $NoAutoStart) { Write-Log "Would create $ShortcutAuto" }
            Write-Log "Would write $ManifestPath"
            if (-not $NoLaunch) { Write-Log "Would launch $pluginLoaderNoConsole" }
        }
        return
    }

    # Never use the existing installation to satisfy a missing source file.
    $stage = Join-Path $env:TEMP "decky-installer-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $stage | Out-Null
    try {
        $zipHash = $null
        if ($isZip) {
            $zipHash = Get-VerifiedFileHash -Path $sourcePath -Expected $expected
            if (-not (Test-ZipFile -Path $sourcePath)) { throw "Not a valid zip file: $sourcePath" }
            Expand-ZipSafe -Path $sourcePath -Destination $stage
        }

        $hashes = [ordered]@{}
        foreach ($name in $LoaderNames) {
            $path = Join-Path $stage $name
            $digest = $null
            if ($assets) {
                $asset = $assets[$name]
                $digest = $asset.Sha256
                Write-Log "Downloading $($asset.Url)"
                $ProgressPreference = 'SilentlyContinue'
                Invoke-WebRequest -Uri $asset.Url -OutFile $path -UseBasicParsing `
                    -UserAgent 'decky-installer-ps/3.0' -MaximumRedirection 5
            } elseif (-not $isZip) {
                $file = Join-Path $sourcePath $name
                if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing $name in $sourcePath" }
                if ((Get-Item -LiteralPath $file -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw "Refusing to copy a reparse point at $file"
                }
                Copy-Item -LiteralPath $file -Destination $path
            }
            $hashes[$name] = Get-VerifiedFileHash -Path $path -Expected $digest
        }

        $targets = foreach ($name in $LoaderNames) { Join-Path $ServicesDir $name }
        foreach ($target in (@($HomebrewDir, $ServicesDir) + $targets)) {
            if (-not (Test-Path -LiteralPath $target)) { continue }
            if ((Get-Item -LiteralPath $target -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing to install through a reparse point at $target"
            }
        }
        Stop-PluginLoader

        # Preserve createdCefFile across re-installs: if a previous manifest
        # recorded that we created the CEF flag, retain that fact even if
        # this re-run sees the file already present.
        $existing = Read-Manifest
        $createdCef = -not $cefAlreadyExists
        if ($existing -and $existing.PSObject.Properties.Name -contains 'createdCefFile' -and $existing.createdCefFile) {
            $createdCef = $true
        }

        # Steam's -dev flag is not required: Decky injects into SharedJSContext
        # and its QAM tab renders in a Steam launched with no arguments
        # (verified against Steam's own ExecCommandLine log). The installer no
        # longer adds -dev anywhere. patchedSteamAutoStart is still carried
        # forward so that installs predating this change can still have their
        # registry patch reverted by -Uninstall.
        $existingPatchedAutoStart = $false
        if ($existing -and ($existing.PSObject.Properties.Name -contains 'patchedSteamAutoStart')) {
            $existingPatchedAutoStart = [bool]$existing.patchedSteamAutoStart
        }

        $manifest = [ordered]@{
            version                 = 3
            installedAt             = (Get-Date).ToString('o')
            source                  = $origin
            tag                     = $tag
            architecture            = $architecture
            sha256                  = $zipHash
            binarySha256            = $hashes
            steamPath               = $steamPath
            servicesDir             = $ServicesDir
            deckyShortcut           = $null
            autoStartShortcut       = $null
            cefDebugFile            = $cefFlag
            createdCefFile          = $createdCef
            patchedSteamAutoStart   = $existingPatchedAutoStart
        }

        if ($existing) {
            $manifest.autoStartShortcut = $existing.autoStartShortcut
            $manifest.deckyShortcut = $existing.deckyShortcut
        }

        foreach ($d in $HomebrewDir, $ServicesDir) {
            if (-not (Test-Path $d)) {
                Write-Log "Creating $d"
                New-Item -ItemType Directory -Path $d -Force | Out-Null
            }
        }

        # Write the manifest early and after every step so a partial install
        # leaves an accurate record for -Uninstall to clean up.
        Save-Manifest -Manifest $manifest

        if (-not $cefAlreadyExists) {
            Write-Log "Creating $cefFlag"
            New-Item -ItemType File -Path $cefFlag -Force | Out-Null
        } else {
            Write-Log "$cefFlag already exists"
        }
        Save-Manifest -Manifest $manifest

        Write-Log "Installing PluginLoader executables in $ServicesDir"
        foreach ($name in $LoaderNames) {
            [IO.File]::Copy((Join-Path $stage $name), (Join-Path $ServicesDir $name), $true)
        }

        # The "Steam (Decky)" desktop shortcut existed only to pass -dev, which
        # is not required. Remove one left behind by an earlier install. The
        # manifest field stays in the schema so -Uninstall still cleans up
        # installs that predate this change.
        if ($existing -and ($existing.PSObject.Properties.Name -contains 'deckyShortcut') -and $existing.deckyShortcut) {
            $staleShortcut = $existing.deckyShortcut
            if (-not (Test-PathUnderRoot -Candidate $staleShortcut -Roots @($DesktopPath))) {
                $manifest.deckyShortcut = $null
                Write-Log "Refusing to remove deckyShortcut = $staleShortcut (outside Desktop)" 'WARN'
            } elseif (Test-Path -LiteralPath $staleShortcut) {
                if ($PSCmdlet.ShouldProcess($staleShortcut, 'Remove obsolete Steam (Decky) shortcut')) {
                    Write-Log "Removing obsolete $staleShortcut (-dev is not required)"
                    Remove-Item -LiteralPath $staleShortcut -Force -ErrorAction SilentlyContinue
                    if (-not (Test-Path -LiteralPath $staleShortcut)) { $manifest.deckyShortcut = $null }
                }
            }
        }
        Save-Manifest -Manifest $manifest

        if (-not $NoAutoStart) {
            Write-Log "Creating $ShortcutAuto"
            New-Shortcut -Path $ShortcutAuto -TargetPath $pluginLoaderNoConsole `
                -WorkingDirectory $ServicesDir `
                -Description 'Decky Loader Autostart'
            $manifest.autoStartShortcut = $ShortcutAuto
            Save-Manifest -Manifest $manifest
        } else {
            Write-Log 'Skipping Startup folder shortcut (-NoAutoStart)'
        }

        if ($existingPatchedAutoStart) {
            $current = Get-SteamAutoStartCommand
            if ($current -and (Test-SteamAutoStartHasDev -Command $current)) {
                Write-Log "Steam autostart still carries the -dev flag added by an earlier install: $current"
                Write-Log "-dev is not required. Run -Uninstall to revert it, or edit HKCU\...\Run\Steam yourself."
            }
        }

        Write-Log 'PluginLoader binary provenance:'
        Show-BinaryProvenance -Path $pluginLoaderNoConsole

        if (-not $NoLaunch) {
            if ($PSCmdlet.ShouldProcess($pluginLoaderNoConsole, 'Launch PluginLoader')) {
                Write-Log "Launching $pluginLoaderNoConsole"
                Start-Process -FilePath $pluginLoaderNoConsole -WorkingDirectory $ServicesDir
            }
        } else {
            Write-Log 'Not launching PluginLoader (-NoLaunch). Run it manually from homebrew\services\.'
        }

        Write-Log '== Install complete =='
        Write-Host ''
        Write-Host 'Next steps:' -ForegroundColor Cyan
        Write-Host '  1. Start Steam normally - no special shortcut or flags needed.'
        Write-Host '  2. In Big Picture Mode: Ctrl+2 (or Steam button + A on a controller) to open the QAM.'
        Write-Host ''
        Write-Host 'Note: Windows Defender / SmartScreen may flag PluginLoader.exe.' -ForegroundColor Yellow
        Write-Host '      You may need to add an exclusion for homebrew\services.' -ForegroundColor Yellow
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -Confirm:$false
    }
}

function Invoke-Uninstall {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    Write-Log '== Decky Loader uninstall =='

    $manifest = Read-Manifest
    if (-not $manifest) {
        Write-Log "No manifest at $ManifestPath. Best-effort removal of known artifacts." 'WARN'
        $steamPathFallback = $null
        try { $steamPathFallback = Get-SteamPath } catch { }
        $manifest = [pscustomobject]@{
            version           = 2
            steamPath         = $steamPathFallback
            servicesDir       = $ServicesDir
            deckyShortcut     = $ShortcutDecky
            autoStartShortcut = $ShortcutAuto
            cefDebugFile      = $null
            createdCefFile    = $false
        }
    }

    if ($PSCmdlet.ShouldProcess('PluginLoader', 'Stop loader processes')) { Stop-PluginLoader }

    # Allowed roots restrict what -Uninstall can ever delete. The manifest
    # lives in a user-writable location; without this gate, a maliciously
    # crafted manifest could direct deletion of arbitrary files when the
    # script runs elevated.
    $allowedRoots = @($DesktopPath, $StartupPath, $HomebrewDir)
    if ($manifest.steamPath) { $allowedRoots += $manifest.steamPath }

    foreach ($prop in 'deckyShortcut','autoStartShortcut') {
        $p = $manifest.$prop
        if (-not $p) { continue }
        if (-not (Test-PathUnderRoot -Candidate $p -Roots $allowedRoots)) {
            Write-Log "Refusing to remove $prop = $p (outside allowed roots)" 'WARN'
            continue
        }
        if (Test-Path $p) {
            if ($PSCmdlet.ShouldProcess($p, "Remove $prop")) {
                Write-Log "Removing $p"
                Remove-Item $p -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($manifest.createdCefFile -and $manifest.cefDebugFile) {
        $cef = $manifest.cefDebugFile
        if (-not (Test-PathUnderRoot -Candidate $cef -Roots $allowedRoots)) {
            Write-Log "Refusing to remove cefDebugFile = $cef (outside allowed roots)" 'WARN'
        } elseif (Test-Path $cef) {
            if ($PSCmdlet.ShouldProcess($cef, 'Remove CEF debug flag')) {
                Write-Log "Removing $cef"
                Remove-Item $cef -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Revert the Steam autostart -dev patch only if we recorded that we
    # added it. The registry path is hardcoded (not read from manifest)
    # so a tampered manifest can't redirect this to a different key.
    $patchedAutoStart = ($manifest.PSObject.Properties.Name -contains 'patchedSteamAutoStart') -and [bool]$manifest.patchedSteamAutoStart
    if ($patchedAutoStart) {
        $current = Get-SteamAutoStartCommand
        if ($current -and (Test-SteamAutoStartHasDev -Command $current)) {
            $new = ($current -replace '(^|\s)-dev(?=\s|$)', '').Trim() -replace '\s{2,}', ' '
            if ($PSCmdlet.ShouldProcess('HKCU\...\Run\Steam', 'Remove -dev from Steam autostart')) {
                Write-Log "Unpatching Steam autostart: '$current' -> '$new'"
                Set-SteamAutoStartCommand -Value $new
            }
        }
    }

    if ($PurgeUserData) {
        if (Test-Path $HomebrewDir) {
            if ($PSCmdlet.ShouldProcess($HomebrewDir, 'Purge homebrew directory (including user data)')) {
                Write-Log "Purging $HomebrewDir (user data included)" 'WARN'
                Remove-DirectorySafe -Path $HomebrewDir
            }
        }
    } else {
        $svc = $manifest.servicesDir
        if ($svc -and (Test-PathUnderRoot -Candidate $svc -Roots $allowedRoots) -and (Test-Path $svc)) {
            Write-Log "Removing PluginLoader binaries from $svc (plugin data preserved)"
            foreach ($exe in $LoaderNames) {
                $f = Join-Path $svc $exe
                if (Test-Path $f) {
                    if ($PSCmdlet.ShouldProcess($f, 'Remove')) {
                        Remove-Item $f -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }
    }

    # Manifest lives outside homebrew\, so it is removed regardless of
    # whether -PurgeUserData was specified.
    if (Test-Path $ManifestPath) {
        if ($PSCmdlet.ShouldProcess($ManifestPath, 'Remove manifest')) {
            Remove-Item $ManifestPath -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Log '== Uninstall complete =='
}

# --- main
try {
    if ($PurgeUserData -and -not $Uninstall) { throw '-PurgeUserData requires -Uninstall.' }
    if ($Uninstall) {
        Invoke-Uninstall
    } else {
        Invoke-Install -Source $Source -Prerelease:$Prerelease -Version $Version -ExpectedSha256 $ExpectedSha256 `
            -NoAutoStart:$NoAutoStart -NoLaunch:$NoLaunch -Force:$Force
    }
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    exit 1
}
