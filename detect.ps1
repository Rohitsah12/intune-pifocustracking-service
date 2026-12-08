# PiFocus Agent - Intune Detection Script (PROD defaults)
# ===========================================================================
# Exit 0 => Intune considers the app INSTALLED (correct version present).
# Exit 1 (or any output when checking custom) => Intune considers it MISSING.
#
# INTENTIONALLY MINIMAL:
#   - No parameters. No env-awareness. No dot-sourcing. No fallback logic.
#     Intune runs detection scripts STANDALONE from a temp folder that has
#     no sibling files -- any external dependency (env.txt, Env-Config.ps1)
#     silently fails and the script mis-reports.
#   - No service-state check. Whether the service is Running/Stopped at
#     the moment of detection is a RUNTIME state, not an INSTALL state.
#     If we check "-Status Running" and the service happens to be stopped
#     when Intune polls (crash-loop, admin manually stopped, boot-time
#     race), Intune concludes "not installed" and triggers a redeploy --
#     which is worse than the transient stopped state.
#   - Just: does the versioned executable + version file exist, does the
#     version match, and is the service REGISTERED against that executable?
#     If yes => installed. Everything else is out of scope for the DETECTION
#     script (use the DIAGNOSIS script for runtime health).
#   - Registered is an install state, not a runtime state: a deleted service
#     (sc delete, a cleaner, a failed upgrade) leaves the files and
#     version.txt behind, and without this check Intune kept reporting
#     "installed" and never put the service back.
#
# The three values below are the PROD defaults. Build-Package.ps1 rewrites
# them in the staged copy from Env-Config.ps1 ($TargetVersion from
# version.txt), so a stage package checks the stage install dir and service.
# Upload the STAGED copy (_package_<version>_<env>\detect.ps1) as the Intune
# detection script. Set-PiFocusVersion.ps1 keeps $TargetVersion here equal to
# version.txt, so this file is also correct for prod.
# ===========================================================================

$TargetVersion = '1.4.3'
$InstallDir    = 'C:\Program Files\PiFocus\Agent'
$ServiceName   = 'PiFocusWindowService'
$ServiceExe    = Join-Path $InstallDir 'WindowService.exe'
$VersionFile   = Join-Path $InstallDir 'version.txt'

# --- 1. Executable present? ------------------------------------------------
if (-not (Test-Path -LiteralPath $ServiceExe)) {
    Write-Host "NOT INSTALLED: $ServiceExe missing"
    exit 1
}

# --- 2. version.txt present? -----------------------------------------------
if (-not (Test-Path -LiteralPath $VersionFile)) {
    Write-Host "NOT INSTALLED: $VersionFile missing"
    exit 1
}

# --- 3. version matches target? --------------------------------------------
# Read the file, strip any BOM / CR / LF / whitespace on either end. We do
# NOT trust Get-Content -Raw's TrimEnd -- version.txt sometimes ends with
# CRLF and sometimes just LF depending on which build machine wrote it.
$raw = [System.IO.File]::ReadAllText($VersionFile)
$installedVersion = $raw.Trim([char[]]@("`r","`n"," ","`t",[char]0xFEFF))

if ($installedVersion -ne $TargetVersion) {
    Write-Host "NOT INSTALLED: version.txt='$installedVersion' does not match target '$TargetVersion'"
    exit 1
}

# --- 4. service registered, and registered against OUR executable? ---------
# Read the SCM registry key, not `sc qc` / Get-Service output: sc.exe output
# is localized, and the ImagePath is the only thing that tells us the
# registration points at this install (not at another installer's copy).
$svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
$imagePath = $null
try {
    $imagePath = (Get-ItemProperty -LiteralPath $svcKey -Name ImagePath -ErrorAction Stop).ImagePath
} catch {
    Write-Host "NOT INSTALLED: service '$ServiceName' is not registered"
    exit 1
}
if (-not $imagePath -or
    $imagePath.IndexOf($ServiceExe, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
    Write-Host "NOT INSTALLED: service '$ServiceName' is registered against '$imagePath', not '$ServiceExe'"
    exit 1
}

# --- 5. INSTALLED (Intune expects any STDOUT for a positive detection) -----
Write-Host "INSTALLED: PiFocus Agent version $installedVersion"
exit 0
