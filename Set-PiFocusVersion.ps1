<#
.SYNOPSIS
  One place to set the PiFocus version for the service, the Electron app and
  the Intune package.

.DESCRIPTION
  version.txt in this folder is the single source of truth. This script writes
  the same version into every file that carries it:

    version.txt                          Intune package + Electron packaging
    detect.ps1 ($TargetVersion)          Intune detection script (prod default)
    WindowService\Version.h              WindowService.exe FileVersion / agentVersion
    HelperService\Version.h              HelperService.exe FileVersion / agentVersion
    package.json                         Electron app
    release\app\package.json             Electron installer
    package-lock.json (root entries)     Electron
    release\app\package-lock.json (root) Electron

  build-native.js (Electron) and Build-Package.ps1 (Intune) refuse to package
  when these disagree. Nothing is committed: review with git diff and commit
  in each of the three repos.

  Without a version it only shows what every file says.

.EXAMPLE
  .\Set-PiFocusVersion.ps1
  Shows the version in every file.

.EXAMPLE
  .\Set-PiFocusVersion.ps1 1.3.1
  Sets 1.3.1 everywhere.
#>
param(
    [Parameter(Position = 0)]
    [string]$Version,

    [string]$SolutionDir = 'C:\PiBusiness5\PiBusiness\PiBusiness_Solution\PiBusiness_Solution',

    [string]$ElectronDir = 'C:\pi-focus-business-electron'
)

$ErrorActionPreference = 'Stop'

if ($Version -and $Version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Version must look like 1.3.0 (three numbers), got '$Version'."
}

function Read-Text([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "File not found: $Path" }
    return [IO.File]::ReadAllText($Path)
}

# Write back with the file's own encoding (BOM or not); line endings are kept
# because only the version values inside the text are replaced.
function Write-Text([string]$Path, [string]$Text) {
    $b = [IO.File]::ReadAllBytes($Path)
    $hasBom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($hasBom)))
}

# Replace every match of $Pattern; fail unless it matched exactly $Expected times,
# so a file whose layout changed is reported instead of silently skipped.
function Set-Match([string]$Text, [string]$Pattern, [string]$Value, [int]$Expected, [string]$Where) {
    $n = [regex]::Matches($Text, $Pattern).Count
    if ($n -ne $Expected) {
        throw "Expected $Expected match(es) of /$Pattern/ in $Where, found $n. File layout changed; update Set-PiFocusVersion.ps1."
    }
    return [regex]::Replace($Text, $Pattern, ('${1}' + $Value + '${2}'))
}

function Get-HeaderVersion([string]$Text, [string]$Prefix) {
    $m = [regex]::Match($Text, "#define\s+PIFOCUS_${Prefix}_VERSION_STRING\s+""([^""]*)""")
    if ($m.Success) { return $m.Groups[1].Value }
    return '(not found)'
}

function Set-HeaderVersion([string]$Text, [string]$Prefix, [string]$V, [string]$Where) {
    $parts = $V.Split('.')
    $t = $Text
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_MAJOR\s+)\d+()" $parts[0] 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_MINOR\s+)\d+()" $parts[1] 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_PATCH\s+)\d+()" $parts[2] 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_BUILD\s+)\d+()" '0' 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_STRING\s+"")[^""]*("")" $V 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_STRING_FULL\s+"")[^""]*("")" "$V.0" 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_STRING_W\s+L"")[^""]*("")" $V 1 $Where
    $t = Set-Match $t "(#define\s+PIFOCUS_${Prefix}_VERSION_STRING_FULL_W\s+L"")[^""]*("")" "$V.0" 1 $Where
    return $t
}

# Top-level "version" of a package.json (two-space indent = top level).
$pkgPattern  = '(?m)(^  "version":\s*")[^"]*(")'
# Root entries of a lockfile v3: the top object and packages[""], each "name" then "version".
# Read with a regex, not ConvertFrom-Json: Windows PowerShell 5.1 rejects the
# empty "" key that every lockfile has.
$lockPattern = '("name":\s*"pi-focus-business-app",\s*\r?\n\s*"version":\s*")[^"]*(")'

function Get-FirstGroup([string]$Text, [string]$Pattern) {
    $m = [regex]::Match($Text, $Pattern)
    if ($m.Success) { return $m.Groups[2].Value }
    return '(not found)'
}
$pkgRead  = '(?m)(^  "version":\s*")([^"]*)"'
$lockRead = '("name":\s*"pi-focus-business-app",\s*\r?\n\s*"version":\s*")([^"]*)"'
# detect.ps1: the one "$TargetVersion = '<v>'" line (Build-Package.ps1 also stamps the staged copy).
$detectPattern = "(?m)(^\`$TargetVersion\s*=\s*')[^']*(')"
$detectRead    = "(?m)(^\`$TargetVersion\s*=\s*')([^']*)'"

$targets = @(
    @{ Name = 'version.txt (Intune + Electron packaging)'; Path = (Join-Path $PSScriptRoot 'version.txt');
       Get = { param($t) $t.Trim() };
       Set = { param($t, $v, $w) $v } },
    @{ Name = 'detect.ps1 (Intune detection)'; Path = (Join-Path $PSScriptRoot 'detect.ps1');
       Get = { param($t) Get-FirstGroup $t $detectRead };
       Set = { param($t, $v, $w) Set-Match $t $detectPattern $v 1 $w } },
    @{ Name = 'WindowService\Version.h'; Path = (Join-Path $SolutionDir 'WindowService\Version.h');
       Get = { param($t) Get-HeaderVersion $t 'WINDOW' };
       Set = { param($t, $v, $w) Set-HeaderVersion $t 'WINDOW' $v $w } },
    @{ Name = 'HelperService\Version.h'; Path = (Join-Path $SolutionDir 'HelperService\Version.h');
       Get = { param($t) Get-HeaderVersion $t 'HELPER' };
       Set = { param($t, $v, $w) Set-HeaderVersion $t 'HELPER' $v $w } },
    @{ Name = 'Electron package.json'; Path = (Join-Path $ElectronDir 'package.json');
       Get = { param($t) Get-FirstGroup $t $pkgRead };
       Set = { param($t, $v, $w) Set-Match $t $pkgPattern $v 1 $w } },
    @{ Name = 'Electron release\app\package.json'; Path = (Join-Path $ElectronDir 'release\app\package.json');
       Get = { param($t) Get-FirstGroup $t $pkgRead };
       Set = { param($t, $v, $w) Set-Match $t $pkgPattern $v 1 $w } },
    @{ Name = 'Electron package-lock.json'; Path = (Join-Path $ElectronDir 'package-lock.json');
       Get = { param($t) Get-FirstGroup $t $lockRead };
       Set = { param($t, $v, $w) Set-Match $t $lockPattern $v 2 $w } },
    @{ Name = 'Electron release\app\package-lock.json'; Path = (Join-Path $ElectronDir 'release\app\package-lock.json');
       Get = { param($t) Get-FirstGroup $t $lockRead };
       Set = { param($t, $v, $w) Set-Match $t $lockPattern $v 2 $w } }
)

function Show-Versions([string]$Title) {
    Write-Host $Title
    $all = @()
    foreach ($x in $targets) {
        $v = & $x.Get (Read-Text $x.Path)
        $all += $v
        Write-Host ("  {0,-42} {1}" -f $x.Name, $v)
    }
    return ,$all
}

$before = Show-Versions 'Current versions:'

if (-not $Version) {
    if (@($before | Sort-Object -Unique).Count -eq 1) {
        Write-Host "All files say $($before[0])."
        exit 0
    }
    Write-Host 'MISMATCH: run .\Set-PiFocusVersion.ps1 <version> to set one version everywhere.'
    exit 1
}

# Compute every new file first, so a layout problem in any file stops the
# script before anything is written.
$pending = @()
foreach ($x in $targets) {
    $old = Read-Text $x.Path
    $new = & $x.Set $old $Version $x.Path
    if ($new -ne $old) { $pending += @{ Path = $x.Path; Text = $new } }
}
foreach ($p in $pending) { Write-Text $p.Path $p.Text }

$after = Show-Versions "After setting ${Version}:"
if (@($after | Where-Object { $_ -ne $Version }).Count -gt 0) {
    throw 'Some files still differ after writing. Check the list above.'
}

Write-Host ''
Write-Host "Done: $($pending.Count) file(s) changed, every file now says $Version."
Write-Host 'Next: review git diff in all three repos, commit, then build and package.'
