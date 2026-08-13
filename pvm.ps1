<#
.SYNOPSIS
    pvm - PHP version manager for Windows. No admin required.

.DESCRIPTION
    Downloads official PHP builds from php.net, verifies them, and switches
    between versions by repointing a directory junction.

    Because PATH points at the junction (never at a version folder), switching
    versions takes effect immediately in every open shell - no PATH rewrite,
    no shell restart, no admin.

.EXAMPLE
    pvm setup
    pvm install 8.4.24
    pvm install 7.4.33 -Flavor ts
    pvm use 8.4.24
    pvm list
    pvm available 8.3
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('setup', 'install', 'use', 'list', 'available', 'uninstall', 'which', 'doctor')]
    [string]$Command = 'list',

    [Parameter(Position = 1)]
    [string]$Version,

    [ValidateSet('nts', 'ts')]
    [string]$Flavor = 'nts',

    [ValidateSet('x64', 'x86')]
    [string]$Arch = 'x64',

    # Write to machine-wide PATH instead of the user's. Requires an elevated shell.
    [switch]$System
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Override with $env:PVM_ROOT if you want PHP somewhere else.
# Must be read here: inside a function $PSBoundParameters describes that
# function's own arguments, so the script's binding is no longer visible.
$FlavorExplicit = $PSBoundParameters.ContainsKey('Flavor')

$Root = if ($env:PVM_ROOT) { $env:PVM_ROOT } else { 'C:\php' }
$VersionsDir = Join-Path $Root 'versions'
$CurrentLink = Join-Path $Root 'current'
$HashStore = Join-Path $Root 'hashes.json'

# Settings shared by every version. Kept out of the per-version php.ini because
# that file is regenerated on install and is version-specific by nature.
$SharedConf = Join-Path $Root 'conf.d'

$ReleasesIndex = 'https://windows.php.net/downloads/releases/'
$ArchivesIndex = 'https://downloads.php.net/~windows/releases/archives/'
$Sha256Sums = 'https://windows.php.net/downloads/releases/sha256sum.txt'

# Enabled after install when the matching DLL is present in ext\.
$DefaultExtensions = @(
    'curl', 'fileinfo', 'gd', 'intl', 'mbstring', 'exif', 'openssl',
    'pdo_mysql', 'pdo_sqlite', 'mysqli', 'sqlite3', 'sodium', 'zip'
)

function Write-Step { param($m) Write-Host "==> $m" -ForegroundColor Cyan }

# php.exe may write startup warnings to stderr. Under $ErrorActionPreference='Stop'
# PowerShell 5.1 turns native stderr into a terminating NativeCommandError, so the
# preference has to be relaxed just for this call.
function Show-PhpVersion {
    param($Exe)
    if (-not (Test-Path $Exe)) { return }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # Collect fully before slicing: piping straight into `Select-Object -First 1`
        # tears down the pipeline while php.exe is still writing, which kills the
        # process and leaves $LASTEXITCODE at -1.
        $out = & $Exe -v
        if ($out) { Write-Host ($out | Select-Object -First 1) }
    } catch {
    } finally {
        $ErrorActionPreference = $prev
        $global:LASTEXITCODE = 0
    }
}
function Write-Ok { param($m) Write-Host "    $m" -ForegroundColor Green }
function Write-Warn2 { param($m) Write-Host "    $m" -ForegroundColor Yellow }

function Get-Index {
    param([string]$Url)
    $sc = [Net.ServicePointManager]::SecurityProtocol
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try {
        return (Invoke-WebRequest -Uri $Url -UseBasicParsing).Content
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $sc
    }
}

# Turn a partial version into a regex. PHP versions always have three components,
# so "8" -> 8.x.x, "8.4" -> 8.4.x, "8.4.24" -> exact.
function Get-VersionPattern {
    param([string]$Spec)
    $parts = $Spec.Split('.')
    if ($parts.Count -ge 3) { return [regex]::Escape($Spec) }
    return [regex]::Escape($Spec) + ('\.\d+' * (3 - $parts.Count))
}

# Build the filename regex, capturing the version. TS builds carry no flavour
# segment; "php-<ver>-Win32-" cannot match an NTS file because those have "-nts-"
# where "-Win32-" is expected, so the two patterns stay disjoint.
function Get-FilePattern {
    param($Spec, $Flav, $Architecture)
    $v = Get-VersionPattern $Spec
    if ($Flav -eq 'nts') {
        return "php-($v)-nts-Win32-[A-Za-z0-9]+-$Architecture\.zip"
    }
    return "php-($v)-Win32-[A-Za-z0-9]+-$Architecture\.zip"
}

# Look in /releases/ first (current patch, hash-verifiable), then /archives/.
# Within whichever index answers first, take the highest patch that matches.
function Resolve-Download {
    param($Spec, $Flav, $Architecture)

    $pattern = Get-FilePattern $Spec $Flav $Architecture

    foreach ($src in @(
            @{ Name = 'releases'; Index = $ReleasesIndex },
            @{ Name = 'archives'; Index = $ArchivesIndex })) {

        $matched = [regex]::Matches((Get-Index $src.Index), $pattern)
        if ($matched.Count -eq 0) { continue }

        $best = $matched |
            Sort-Object { [version]$_.Groups[1].Value } |
            Select-Object -Last 1

        return [pscustomobject]@{
            Version  = $best.Groups[1].Value
            FileName = $best.Value
            Url      = $src.Index + $best.Value
            Source   = $src.Name
        }
    }
    return $null
}

# Same prefix matching, but against what is already unpacked on disk.
function Resolve-LocalVersion {
    param([string]$Spec, [string]$Flav)

    if (-not (Test-Path $VersionsDir)) { return $null }
    $suffix = if ($Flav -eq 'nts') { '' } else { '-ts' }
    $pattern = '^(' + (Get-VersionPattern $Spec) + ')' + [regex]::Escape($suffix) + '$'

    # Sort on the name itself, not $Matches - $Matches is clobbered by the time
    # Sort-Object's scriptblock runs and would hold the last comparison's groups.
    $hit = Get-ChildItem $VersionsDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $pattern } |
        Sort-Object { [version]($_.Name -replace '-ts$', '') } |
        Select-Object -Last 1

    if ($hit) { return $hit.Name }
    return $null
}

# Which flavours of a series are installed - used to make "not found" actionable.
function Get-InstalledSeries {
    param([string]$Spec)
    if (-not (Test-Path $VersionsDir)) { return @() }
    $pattern = '^' + (Get-VersionPattern $Spec) + '(-ts)?$'
    return @(Get-ChildItem $VersionsDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match $pattern } |
            Sort-Object { [version]($_.Name -replace '-ts$', '') } |
            Select-Object -ExpandProperty Name)
}

function Get-OfficialHash {
    param($FileName)
    try {
        $sums = Get-Index $Sha256Sums
    } catch {
        return $null
    }
    $line = ($sums -split "`n") | Where-Object { $_ -match ([regex]::Escape($FileName) + '\s*$') } | Select-Object -First 1
    if ($line -and $line -match '^([a-fA-F0-9]{64})') { return $Matches[1].ToLower() }
    return $null
}

function Get-PinnedHash {
    param($FileName)
    if (-not (Test-Path $HashStore)) { return $null }
    $store = Get-Content $HashStore -Raw | ConvertFrom-Json
    if ($store.PSObject.Properties.Name -contains $FileName) { return $store.$FileName }
    return $null
}

function Set-PinnedHash {
    param($FileName, $Hash)
    $store = @{}
    if (Test-Path $HashStore) {
        (Get-Content $HashStore -Raw | ConvertFrom-Json).PSObject.Properties |
            ForEach-Object { $store[$_.Name] = $_.Value }
    }
    $store[$FileName] = $Hash
    $store | ConvertTo-Json | Set-Content $HashStore -Encoding ASCII
}

function Get-Slug {
    param($Ver, $Flav)
    if ($Flav -eq 'nts') { return $Ver } else { return "$Ver-ts" }
}

# Resolve the junction target. Note [System.IO.Directory]::ResolveLinkTarget is
# .NET 6+ / PowerShell 7 only - DirectoryInfo.Target is the 5.1-compatible route.
function Get-ActiveTarget {
    if (-not (Test-Path $CurrentLink)) { return $null }
    $t = (Get-Item $CurrentLink -Force).Target
    if (-not $t) { return $null }
    return ([string]($t | Select-Object -First 1)).TrimEnd('\')
}

function Get-ActiveSlug {
    $t = Get-ActiveTarget
    if (-not $t) { return $null }
    return Split-Path -Leaf $t
}

function Initialize-PhpIni {
    param($Dir)

    $src = Join-Path $Dir 'php.ini-production'
    if (-not (Test-Path $src)) { $src = Join-Path $Dir 'php.ini-dist' }
    if (-not (Test-Path $src)) { Write-Warn2 'no php.ini template found; skipped'; return }

    $ini = Get-Content $src

    # Default extension_dir is C:\php\ext, which breaks for a versioned layout.
    $ini = $ini -replace '^;?\s*extension_dir\s*=\s*"ext"', 'extension_dir = "ext"'

    $extDir = Join-Path $Dir 'ext'
    $enabled = @()
    foreach ($ext in $DefaultExtensions) {
        if (Test-Path (Join-Path $extDir "php_$ext.dll")) {
            # Must be ";extension=" with no gap. The template's syntax-example block
            # contains lines like ";   extension=mysqli" that are documentation, not
            # directives - uncommenting those loads the extension twice.
            $ini = $ini -replace "^;extension\s*=\s*$ext\s*$", "extension=$ext"
            $enabled += $ext
        }
    }

    Set-Content -Path (Join-Path $Dir 'php.ini') -Value $ini -Encoding ASCII
    Write-Ok "php.ini created; enabled: $($enabled -join ', ')"

    # Per-version overrides. Parsed after the shared conf.d, so this wins.
    New-Item -ItemType Directory -Force -Path (Join-Path $Dir 'conf.d') | Out-Null
}

$SharedConfTemplate = @'
; Shared by every PHP version pvm manages. Parsed after each version's own
; php.ini, so anything set here wins over it.
;
; SAFE here - directives that exist in every version you use:
;   memory_limit = 512M
;   date.timezone = Asia/Ho_Chi_Minh
;   upload_max_filesize = 64M
;   post_max_size = 64M
;   max_execution_time = 120
;
; NOT safe here:
;
;   extension=...   the per-version php.ini already enables these, and enabling
;                   twice emits "Module already loaded". Which extensions exist
;                   also differs between versions.
;   extension_dir   must point at each version's own ext\ directory.
;   directives removed in a later PHP, e.g. track_errors: valid in 7.4 but a
;                   FATAL startup error on PHP 8 - php.exe refuses to run at all.
;
; For anything version-specific use versions\<version>\conf.d\ instead; that
; directory is parsed last and overrides this file.
'@

function Invoke-Setup {
    New-Item -ItemType Directory -Force -Path $VersionsDir | Out-Null
    New-Item -ItemType Directory -Force -Path $SharedConf | Out-Null

    # Backfill for versions installed before per-version conf.d existed.
    $backfilled = 0
    foreach ($d in @(Get-ChildItem $VersionsDir -Directory -ErrorAction SilentlyContinue)) {
        $vc = Join-Path $d.FullName 'conf.d'
        if (-not (Test-Path $vc)) { New-Item -ItemType Directory -Force -Path $vc | Out-Null; $backfilled++ }
    }
    if ($backfilled -gt 0) { Write-Ok "created conf.d for $backfilled existing version(s)" }

    $starter = Join-Path $SharedConf '00-shared.ini'
    if (-not (Test-Path $starter)) {
        Set-Content -Path $starter -Value $SharedConfTemplate -Encoding ASCII
        Write-Ok "shared config seeded: $starter"
    } else {
        Write-Ok "shared config kept: $starter"
    }

    $target = if ($System) { 'Machine' } else { 'User' }
    if ($System -and -not (Test-Admin)) {
        throw 'PATH scope Machine requires an elevated PowerShell. Re-run as administrator, or drop -System.'
    }

    # A .cmd shim so `pvm ...` works from cmd, PowerShell and any IDE terminal
    # without an execution-policy dance.
    $shim = Join-Path $Root 'pvm.cmd'
    @(
        '@echo off'
        'powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0pvm.ps1" %*'
    ) | Set-Content -Path $shim -Encoding ASCII
    Write-Ok "shim written: $shim"

    $path = [Environment]::GetEnvironmentVariable('Path', $target)
    if ($null -eq $path) { $path = '' }
    $entries = @($path -split ';' | Where-Object { $_ -ne '' })

    # $Root for the pvm shim; $CurrentLink for php.exe itself. These go at the
    # FRONT: a version manager has to outrank any other php.exe already on PATH
    # (scoop shims, Herd, XAMPP, WAMP), otherwise `pvm use` appears to do nothing.
    # Drop any existing copy first so re-running setup repairs a bad ordering.
    $ours = @($Root, $CurrentLink)
    $rest = @($entries | Where-Object { $ours -notcontains $_ })
    $new = $ours + $rest

    if (($entries -join ';') -eq ($new -join ';')) {
        Write-Ok "$target PATH already correct"
    } else {
        [Environment]::SetEnvironmentVariable('Path', ($new -join ';'), $target)
        Write-Ok "$target PATH now leads with: $($ours -join ' ; ')"
    }

    $shadow = @($rest | Where-Object { Test-Path (Join-Path $_ 'php.exe') })
    if ($shadow.Count -gt 0) {
        Write-Warn2 "other php.exe found on PATH (now outranked): $($shadow -join ', ')"
    }

    # Order matters: PHP parses these left to right and the last value of a
    # directive wins, so the active version's own conf.d overrides the shared one.
    # The second path resolves through the junction, so it follows `pvm use`.
    $scan = "$SharedConf;$(Join-Path $CurrentLink 'conf.d')"
    $prevScan = [Environment]::GetEnvironmentVariable('PHP_INI_SCAN_DIR', $target)

    if ($prevScan -eq $scan) {
        Write-Ok 'PHP_INI_SCAN_DIR already correct'
    } else {
        # Other PHP installers claim this variable too - scoop's php manifests set
        # it via env_set. Leaving theirs in place would make pvm's PHP read another
        # installation's config, so it is replaced, but never silently.
        if ($prevScan) {
            Write-Warn2 "PHP_INI_SCAN_DIR was set by something else, replacing it:"
            Write-Warn2 "  old: $prevScan"
        }
        [Environment]::SetEnvironmentVariable('PHP_INI_SCAN_DIR', $scan, $target)
        Write-Ok "PHP_INI_SCAN_DIR = $scan"
        Write-Warn2 'this env var applies to every php.exe on the machine, not just pvm''s'
    }

    Write-Host ''
    Write-Warn2 'open a new shell for PATH to take effect (one time only)'
    Write-Host "Root: $Root"
    Write-Host 'Next: pvm install 8.4.24'
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Install {
    if (-not $Version) { throw 'Usage: pvm.ps1 install <version>  e.g. 8.4.24' }

    Write-Step "Resolving PHP $Version ($Flavor, $Arch)"
    $dl = Resolve-Download $Version $Flavor $Arch
    if (-not $dl) {
        throw "PHP $Version ($Flavor/$Arch) not found in /releases/ or /archives/. Try: pvm available $Version"
    }
    # $Version may have been a prefix like "8.4"; from here on use what resolved.
    $Version = $dl.Version
    Write-Ok "$($dl.FileName)  [$($dl.Source)]"

    $slug = Get-Slug $Version $Flavor
    $dest = Join-Path $VersionsDir $slug
    if (Test-Path $dest) {
        Write-Warn2 "$slug already installed at $dest"
        return
    }

    $tmp = Join-Path $env:TEMP $dl.FileName
    Write-Step 'Downloading'
    $prev = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is ~20x slower with the progress bar
    try {
        Invoke-WebRequest -Uri $dl.Url -OutFile $tmp -UseBasicParsing
    } finally {
        $ProgressPreference = $prev
    }
    Write-Ok "$([math]::Round((Get-Item $tmp).Length / 1MB, 1)) MB"

    Write-Step 'Verifying'
    $actual = (Get-FileHash $tmp -Algorithm SHA256).Hash.ToLower()
    $expected = Get-OfficialHash $dl.FileName
    $origin = 'php.net sha256sum.txt'
    if (-not $expected) {
        $expected = Get-PinnedHash $dl.FileName
        $origin = 'locally pinned'
    }

    if ($expected) {
        if ($actual -ne $expected) {
            Remove-Item $tmp -Force
            throw "SHA256 MISMATCH ($origin). expected $expected, got $actual. Download discarded."
        }
        Write-Ok "sha256 ok ($origin)"
    } else {
        # Archived builds have no published checksum file. Pin on first sight so
        # any later re-download of the same file is verified against this one.
        Set-PinnedHash $dl.FileName $actual
        Write-Warn2 "no published checksum (archived build); pinned $actual"
    }

    Write-Step 'Extracting'
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($tmp, $dest)
    Remove-Item $tmp -Force
    Write-Ok $dest

    Write-Step 'Configuring'
    Initialize-PhpIni $dest

    if (-not (Test-Path $CurrentLink)) {
        Write-Host ''
        Write-Step "No active version; activating $slug"
        $script:Version = $Version
        Invoke-Use
    } else {
        Write-Host ''
        Write-Host "Activate with: pvm use $Version$(if ($Flavor -eq 'ts') { ' -Flavor ts' })"
    }
}

function Invoke-Use {
    if (-not $Version) { throw 'Usage: pvm.ps1 use <version>' }

    $slug = Resolve-LocalVersion $Version $Flavor

    # If the flavour was not stated explicitly, do not fail just because the
    # series happens to be installed as the other one.
    if (-not $slug -and -not $FlavorExplicit) {
        $slug = Resolve-LocalVersion $Version 'ts'
    }

    if (-not $slug) {
        # @() at the call site: a one-element return is unwrapped to a bare string
        # and a zero-element one to $null, both of which lack .Count under StrictMode.
        $series = @(Get-InstalledSeries $Version)
        if ($series.Count -gt 0) {
            throw "No $Flavor build matching $Version. Installed: $($series -join ', ')"
        }
        throw "Nothing matching $Version installed. Run: pvm install $Version"
    }

    $dest = Join-Path $VersionsDir $slug

    if (Test-Path $CurrentLink) {
        $item = Get-Item $CurrentLink -Force
        if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "$CurrentLink exists but is a real directory, not a junction. Move it aside first."
        }
        # Deletes the junction only; the target directory is untouched.
        [System.IO.Directory]::Delete($CurrentLink)
    }

    New-Item -ItemType Junction -Path $CurrentLink -Target $dest | Out-Null
    Write-Ok "current -> $slug"

    Show-PhpVersion (Join-Path $CurrentLink 'php.exe')
}

function Invoke-List {
    if (-not (Test-Path $VersionsDir)) {
        Write-Warn2 "nothing installed. Run: pvm setup"
        return
    }

    $active = Get-ActiveSlug

    $installed = Get-ChildItem $VersionsDir -Directory -ErrorAction SilentlyContinue |
        Sort-Object { [version]($_.Name -replace '-ts$', '') }
    if (-not $installed) { Write-Warn2 'no versions installed'; return }

    foreach ($d in $installed) {
        $mark = if ($d.Name -eq $active) { '*' } else { ' ' }
        $color = if ($d.Name -eq $active) { 'Green' } else { 'Gray' }
        Write-Host ("  $mark {0}" -f $d.Name) -ForegroundColor $color
    }
}

function Invoke-Available {
    $spec = if ($Version) { $Version } else { '' }
    $pat = if ($spec) {
        Get-FilePattern $spec $Flavor $Arch
    } elseif ($Flavor -eq 'nts') {
        "php-(\d+\.\d+\.\d+)-nts-Win32-[A-Za-z0-9]+-$Arch\.zip"
    } else {
        "php-(\d+\.\d+\.\d+)-Win32-[A-Za-z0-9]+-$Arch\.zip"
    }

    Write-Step "Searching $Flavor/$Arch builds"
    $found = @{}
    foreach ($src in @(@{ N = 'releases'; U = $ReleasesIndex }, @{ N = 'archives'; U = $ArchivesIndex })) {
        foreach ($m in [regex]::Matches((Get-Index $src.U), $pat)) {
            # releases is scanned first and wins; a version there is the current patch
            $v = $m.Groups[1].Value
            if (-not $found.ContainsKey($v)) { $found[$v] = $src.N }
        }
    }
    if ($found.Count -eq 0) { Write-Warn2 'none found'; return }

    $found.Keys |
        Sort-Object { [version]$_ } |
        ForEach-Object { Write-Host ("  {0,-12} {1}" -f $_, $found[$_]) }
}

function Invoke-Uninstall {
    if (-not $Version) { throw 'Usage: pvm.ps1 uninstall <version>' }
    $slug = Resolve-LocalVersion $Version $Flavor
    if (-not $slug) { throw "Nothing matching $Version ($Flavor) is installed" }
    $dest = Join-Path $VersionsDir $slug

    if ((Get-ActiveTarget) -eq $dest.TrimEnd('\')) {
        throw "$slug is the active version. Switch away first: pvm use <other>"
    }

    Remove-Item $dest -Recurse -Force
    Write-Ok "removed $slug"
}

# Explains "I ran `pvm use` but `php -v` did not change". Two causes dominate:
# another php.exe earlier on PATH (a scoop/Herd/XAMPP shim), or a console opened
# before setup ran and therefore carrying a PATH without the junction at all.
function Invoke-Doctor {
    $target = Get-ActiveTarget
    Write-Step 'Active version'
    if ($target) {
        Write-Host "  $CurrentLink -> $target"
        Show-PhpVersion (Join-Path $CurrentLink 'php.exe')
    } else {
        Write-Warn2 'no junction; run: pvm use <version>'
    }

    Write-Step 'PATH of THIS console'
    $sessionEntries = @($env:Path -split ';' | Where-Object { $_ -ne '' })
    if ($sessionEntries -contains $CurrentLink) {
        Write-Ok "$CurrentLink present"
    } else {
        Write-Warn2 "$CurrentLink MISSING from this console's PATH"
        Write-Warn2 'this console started before setup - open a new one'
    }

    Write-Step 'Persisted PATH'
    foreach ($scope in @('User', 'Machine')) {
        $v = [Environment]::GetEnvironmentVariable('Path', $scope)
        $has = $v -and (@($v -split ';') -contains $CurrentLink)
        if ($has) { Write-Ok "$scope : present" } else { Write-Host "    $scope : absent" -ForegroundColor DarkGray }
    }

    Write-Step 'Config'
    $expected = "$SharedConf;$(Join-Path $CurrentLink 'conf.d')"
    $scanSession = $env:PHP_INI_SCAN_DIR
    $scanStored = [Environment]::GetEnvironmentVariable('PHP_INI_SCAN_DIR', 'User')

    if (-not $scanSession) {
        Write-Warn2 'PHP_INI_SCAN_DIR not set in this console - shared conf.d ignored'
        Write-Warn2 'run: pvm setup'
    } elseif ($scanSession -ne $expected) {
        # A console started before setup keeps whatever the variable was then.
        # The stored value being right while this one is wrong means exactly that.
        Write-Host "    PHP_INI_SCAN_DIR = $scanSession" -ForegroundColor Red
        Write-Warn2 "expected         = $expected"
        if ($scanStored -eq $expected) {
            Write-Warn2 'stored value is correct - THIS CONSOLE is stale, open a new one'
        } else {
            Write-Warn2 'stored value is wrong too - run: pvm setup'
        }
    } else {
        Write-Ok "PHP_INI_SCAN_DIR = $scanSession"
    }

    if (Test-Path $SharedConf) {
        $files = @(Get-ChildItem $SharedConf -Filter '*.ini' -ErrorAction SilentlyContinue)
        Write-Host "    shared conf.d  : $($files.Count) .ini file(s) in $SharedConf"
    } else {
        Write-Warn2 "shared conf.d missing: $SharedConf - run: pvm setup"
    }

    if ($target) {
        # Ask php itself what it actually parsed, rather than inferring it.
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $ini = & (Join-Path $CurrentLink 'php.exe') --ini
            foreach ($line in $ini) {
                if ($line -match 'Loaded Configuration File|Scan this dir|additional \.ini files') {
                    Write-Host "    $($line.Trim())"
                } elseif ($line -match '^\s+\S+\.ini,?\s*$') {
                    Write-Host "      $($line.Trim())" -ForegroundColor DarkGray
                }
            }
        } catch {
        } finally {
            $ErrorActionPreference = $prev
            $global:LASTEXITCODE = 0
        }
    }

    Write-Step 'Every php.exe reachable, in resolution order'
    $all = @(Get-Command php -All -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) {
        Write-Warn2 'no php on PATH at all'
        return
    }

    $i = 0
    $shadowed = $false
    foreach ($c in $all) {
        $i++
        $src = $c.Source
        $isOurs = $src -and $src.StartsWith($CurrentLink, [StringComparison]::OrdinalIgnoreCase)
        $tag = if ($i -eq 1) { 'WINNER ' } else { '       ' }
        $color = if ($i -eq 1 -and $isOurs) { 'Green' } elseif ($i -eq 1) { 'Red' } else { 'DarkGray' }
        Write-Host "  $tag$src" -ForegroundColor $color
        if ($i -eq 1 -and -not $isOurs) { $shadowed = $true }
    }

    if ($shadowed) {
        Write-Host ''
        Write-Warn2 'Another php.exe wins. pvm switched correctly, but PATH resolves that one first.'
        Write-Warn2 "Fix: remove its directory from PATH, or move $CurrentLink ahead of it."
    }
}

function Invoke-Which {
    $t = Get-ActiveTarget
    if (-not $t) { Write-Warn2 'no active version'; return }
    Write-Host "  $CurrentLink -> $t"
    Show-PhpVersion (Join-Path $CurrentLink 'php.exe')
}

switch ($Command) {
    'doctor' { Invoke-Doctor }
    'setup' { Invoke-Setup }
    'install' { Invoke-Install }
    'use' { Invoke-Use }
    'list' { Invoke-List }
    'available' { Invoke-Available }
    'uninstall' { Invoke-Uninstall }
    'which' { Invoke-Which }
}

