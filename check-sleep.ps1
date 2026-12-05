#Requires -Version 5.1
<#
  check-sleep.ps1 - Did this PC really sleep / go to standby between two times?

  Reads Windows' own power events (System event log), lock/unlock events
  (Security log, Administrator only) and the PiFocus agent's debug logs.
  Read-only: changes nothing. Prints only times, power events and their
  reasons: no user names, no serial numbers, no app or website data.

  Run on the employee's PC, best in an Administrator PowerShell:
    powershell -ExecutionPolicy Bypass -File .\check-sleep.ps1 -Date 2026-12-04 -From 10:37 -To 11:35
  Whole day (every sleep, standby and awake period of that day, with totals):
    powershell -ExecutionPolicy Bypass -File .\check-sleep.ps1 -Date 2026-12-04
  Times are in this PC's own clock (IST on Indian PCs), 24-hour. The report is
  also saved next to the script as PiFocus-sleep-check-<date>-<from|fullday>.txt.

  How to read it
    Windows writes these events itself; the PiFocus agent cannot write them.
    - Modern Standby (Kernel-Power 506 -> 507) or Sleep/hibernate
      (Power-Troubleshooter 1): the PC really was asleep. The reason says why:
      Lid (lid closed), Idle Timeout (no keyboard/mouse input until the screen
      timed out), Power Button, Sleep/Hibernate (Start menu or policy), ...
    - No sleep in the window: Windows was awake the whole time. If PiFocus shows
      Sleep/Standby there, send this report to the PiFocus team: the agent also
      marks Sleep/Standby when its own loop skipped 30 s or more.
    - PiFocus "Inactive" is Sleep/Standby OR "Windows Locked": see the lock section.
    - "System log cleared" or "log starts after ...": the history is incomplete.
#>
param(
    [string]$Date = (Get-Date -Format 'yyyy-MM-dd'),
    [string]$From = '',   # empty: from 00:00
    [string]$To = '',     # empty: to the end of the day (or now, for today)
    [int]$MarginMinutes = 30,
    [string]$OutFile = ''
)

$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
$fmt = 'yyyy-MM-dd HH:mm:ss'
$report = New-Object System.Collections.Generic.List[string]
function Out-Line([string]$s = '') { $report.Add($s); Write-Host $s }

function ConvertTo-Local($t) {
    if ($t -is [datetime]) {
        if ($t.Kind -eq [DateTimeKind]::Utc) { return $t.ToLocalTime() }
        return $t
    }
    return [datetime]::Parse([string]$t, $inv, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
}

function Get-Reason($ev, [string]$label = 'Reason') {
    $m = [regex]::Match([string]$ev.Message, "(?m)$label\s*:\s*(.+?)\s*$")
    if ($m.Success) { return $m.Groups[1].Value.Trim().TrimEnd('.') }
    return '?'
}

function Get-Minutes([datetime]$a, [datetime]$b) { return [math]::Round(($b - $a).TotalMinutes, 1) }

$now = Get-Date
$fullDay = (-not $From) -and (-not $To)
$fileTag = if ($fullDay) { 'fullday' } else { $From -replace ':', '' }
if (-not $From) { $From = '00:00' }
$winStart = [datetime]::ParseExact("$Date $From", 'yyyy-MM-dd H:mm', $inv)
if ($To) {
    $winEnd = [datetime]::ParseExact("$Date $To", 'yyyy-MM-dd H:mm', $inv)
    if ($winEnd -le $winStart) { $winEnd = $winEnd.AddDays(1) }
}
else { $winEnd = $winStart.Date.AddDays(1) }
if ($winEnd -gt $now) { $winEnd = $now }
if ($winEnd -le $winStart) { Write-Host 'That time has not come yet on this PC.'; exit 1 }
$scanStart = $winStart.AddHours(-24)
$scanEnd = $winEnd.AddHours(24)
if ($scanEnd -gt $now) { $scanEnd = $now }
$lo = $winStart.AddMinutes(-$MarginMinutes)
$hi = $winEnd.AddMinutes($MarginMinutes)
$windowMin = Get-Minutes $winStart $winEnd

Out-Line "PiFocus sleep check   run: $($now.ToString($fmt))   time zone: $([TimeZoneInfo]::Local.Id)"
Out-Line "Window: $($winStart.ToString($fmt)) -> $($winEnd.ToString($fmt))  ($windowMin min)"
Out-Line ''

# ── Windows power events ─────────────────────────────────────────────────────
$want = @{
    'Microsoft-Windows-Kernel-Power'         = @(41, 42, 107, 109, 506, 507)
    'Microsoft-Windows-Power-Troubleshooter' = @(1)
    'Microsoft-Windows-Kernel-General'       = @(1, 12, 13)
    'EventLog'                               = @(6005, 6006, 6008)
}
$events = @()
try {
    $events = @(Get-WinEvent -FilterHashtable @{
            LogName = 'System'; ProviderName = [string[]]$want.Keys
            Id = @(1, 12, 13, 41, 42, 107, 109, 506, 507, 6005, 6006, 6008)
            StartTime = $scanStart; EndTime = $scanEnd
        } -ErrorAction Stop | Where-Object { $want[$_.ProviderName] -contains $_.Id } | Sort-Object RecordId)
    # Log order, not time: a standby exit and the next enter often share one timestamp.
}
catch {
    if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') {
        Out-Line "Could not read the System event log: $($_.Exception.Message)"
    }
}

$intervals = New-Object System.Collections.Generic.List[object]
function Add-Interval($kind, [datetime]$start, [datetime]$end, [string]$why) {
    $intervals.Add([pscustomobject]@{ Kind = $kind; Start = $start; End = $end; Why = $why })
}

# Modern Standby (laptops with S0 low power): 506 enter -> 507 exit.
$open = $null
foreach ($e in ($events | Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and ($_.Id -eq 506 -or $_.Id -eq 507) })) {
    if ($e.Id -eq 506) { if (-not $open) { $open = $e }; continue }
    if ($open) {
        Add-Interval 'Modern Standby' $open.TimeCreated $e.TimeCreated ("in: " + (Get-Reason $open) + ", out: " + (Get-Reason $e))
    }
    elseif ($e.TimeCreated -ge $lo -and $e.TimeCreated -le $hi) {
        # Not counted: without its start we cannot say how long it lasted.
        Out-Line ("   note: standby exit at {0} ({1}) has no logged start in the 24 h before; not counted" -f $e.TimeCreated.ToString($fmt), (Get-Reason $e))
    }
    $open = $null
}
if ($open) { Add-Interval 'Modern Standby' $open.TimeCreated $scanEnd ("in: " + (Get-Reason $open) + ", no exit logged yet") }

# Sleep / hibernate (S3/S4): one event at wake that holds both times.
foreach ($e in ($events | Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Power-Troubleshooter' })) {
    try {
        $sl = ConvertTo-Local $e.Properties[0].Value
        $wk = ConvertTo-Local $e.Properties[1].Value
    }
    catch { continue }
    $why = 'wake source: ' + (Get-Reason $e 'Wake Source')
    $k42 = $events | Where-Object {
        $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 42 -and
        [math]::Abs(($_.TimeCreated - $sl).TotalMinutes) -le 5
    } | Select-Object -First 1
    if ($k42) { $why = 'in: ' + (Get-Reason $k42) + ', ' + $why }
    Add-Interval 'Sleep/hibernate' $sl $wk $why
}

# Shut down (13) -> started (12).
$off = $null
foreach ($e in ($events | Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Kernel-General' -and ($_.Id -eq 12 -or $_.Id -eq 13) })) {
    if ($e.Id -eq 13) { $off = $e; continue }
    if ($off) { Add-Interval 'Shut down' $off.TimeCreated $e.TimeCreated 'Windows was off' }
    $off = $null
}

$hits = @($intervals | Where-Object { $_.End -gt $winStart -and $_.Start -lt $winEnd -and $_.End -gt $_.Start } | Sort-Object Start)

# Asleep periods clipped to the window and merged; awake = the rest.
$asleep = New-Object System.Collections.Generic.List[object]
foreach ($iv in $hits) {
    $s = $iv.Start; if ($s -lt $winStart) { $s = $winStart }
    $e = $iv.End; if ($e -gt $winEnd) { $e = $winEnd }
    $last = if ($asleep.Count -gt 0) { $asleep[$asleep.Count - 1] } else { $null }
    # Within 30 s counts as one period (standby exit + re-enter, a wake blip).
    if ($last -and $s -le $last.End.AddSeconds(30)) { if ($e -gt $last.End) { $last.End = $e } }
    else { $asleep.Add([pscustomobject]@{ Start = $s; End = $e }) }
}
$awake = New-Object System.Collections.Generic.List[object]
$cursor = $winStart
foreach ($a in $asleep) {
    if ($a.Start -gt $cursor) { $awake.Add([pscustomobject]@{ Start = $cursor; End = $a.Start }) }
    $cursor = $a.End
}
if ($cursor -lt $winEnd) { $awake.Add([pscustomobject]@{ Start = $cursor; End = $winEnd }) }
$covered = 0.0
foreach ($a in $asleep) { $covered += ($a.End - $a.Start).TotalMinutes }
$covered = [math]::Round($covered, 1)

function Format-Duration([double]$min) {
    $m = [int][math]::Round($min)
    if ($m -lt 1) { return '<1 min' }
    if ($m -lt 60) { return "$m min" }
    return ("{0} h {1:00} min" -f [math]::Floor($m / 60), ($m % 60))
}

Out-Line '== Windows: sleep / standby / off that touches the window'
if ($hits.Count -eq 0) { Out-Line '   none' }
foreach ($iv in $hits) {
    Out-Line ("   {0,-16} {1} -> {2}  ({3} min)  {4}" -f $iv.Kind, $iv.Start.ToString($fmt), $iv.End.ToString($fmt), (Get-Minutes $iv.Start $iv.End), $iv.Why)
}

$crash = @($events | Where-Object {
        (($_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 41) -or ($_.ProviderName -eq 'EventLog' -and $_.Id -eq 6008)) -and
        $_.TimeCreated -ge $lo -and $_.TimeCreated -le $hi.AddHours(12)
    })
foreach ($e in $crash) { Out-Line ("   Unexpected shutdown / power loss reported at {0} (event {1})" -f $e.TimeCreated.ToString($fmt), $e.Id) }

$clock = @($events | Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Kernel-General' -and $_.Id -eq 1 -and $_.TimeCreated -ge $lo -and $_.TimeCreated -le $hi })
foreach ($e in $clock) {
    try {
        $delta = ((ConvertTo-Local $e.Properties[0].Value) - (ConvertTo-Local $e.Properties[1].Value)).TotalSeconds
        if ([math]::Abs($delta) -lt 30) { continue }
        $t = $e.TimeCreated
        $afterWake = @($intervals | Where-Object { [math]::Abs(($t - $_.End).TotalMinutes) -le 2 }).Count -gt 0
        $note = if ($afterWake) { ' (normal: clock catching up right after a wake)' } else { ' (not after a wake: PiFocus may count this jump as Sleep/Standby)' }
        Out-Line ("   Clock changed by {0} min at {1}{2}" -f [math]::Round($delta / 60, 1), $t.ToString($fmt), $note)
    }
    catch { }
}
Out-Line ''

# ── Lock / unlock (Security log, Administrator only) ────────────────────────
Out-Line '== Windows: lock / unlock in the window (+/- margin)'
try {
    $sec = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = @(4800, 4801, 4624); StartTime = $lo; EndTime = $hi } -ErrorAction Stop |
        Where-Object {
            # 4624: only a person's interactive sign-in / unlock (2, 7, 11), not system accounts.
            $_.Id -ne 4624 -or
            (@('2', '7', '11') -contains [string]$_.Properties[8].Value -and [string]$_.Properties[4].Value -like 'S-1-5-21-*')
        } | Sort-Object RecordId)
    if ($sec.Count -eq 0) { Out-Line '   none' }
    foreach ($e in $sec) {
        $what = switch ($e.Id) { 4800 { 'locked' } 4801 { 'unlocked' } default { 'signed in / unlocked' } }
        Out-Line ("   {0}  {1}" -f $e.TimeCreated.ToString($fmt), $what)
    }
    Out-Line '   (Locks show only when "Audit Other Logon/Logoff Events" is on; sign-ins / unlocks always.)'
}
catch {
    if ($_.FullyQualifiedErrorId -match 'NoMatchingEventsFound') { Out-Line '   none' }
    else { Out-Line '   not readable (run as Administrator to see locks/unlocks)' }
}
Out-Line ''

# ── PiFocus agent debug logs ────────────────────────────────────────────────
Out-Line '== PiFocus agent logs (window +/- margin)'
$interesting = 'power.transition|lock.reconcile|watchdog.suspend'
$found = $false
foreach ($envDir in 'ProgramMonitor', 'ProgramMonitorStage') {
    $dir = Join-Path $env:ProgramData "$envDir\debugLogs"
    if (-not (Test-Path $dir)) { continue }
    $helperTs = New-Object System.Collections.Generic.List[datetime]
    $files = Get-ChildItem $dir -Filter '*.json' | Where-Object {
        $_.Name -match '^(\d{4}-\d{2}-\d{2})-(HelperService|WindowService)\.json$' -and
        [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd', $inv) -ge $lo.Date.AddDays(-1) -and
        [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd', $inv) -le $hi.Date.AddDays(1)
    }
    foreach ($f in $files) {
        $svc = if ($f.Name -like '*HelperService*') { 'Helper' } else { 'Service' }
        foreach ($line in [System.IO.File]::ReadLines($f.FullName)) {
            $mt = [regex]::Match($line, '"ts":"([^"]+)"')
            if (-not $mt.Success) { continue }
            try { $ts = ConvertTo-Local $mt.Groups[1].Value } catch { continue }
            if ($ts -lt $lo -or $ts -gt $hi) { continue }
            if ($svc -eq 'Helper') { $helperTs.Add($ts) }
            $mc = [regex]::Match($line, '"category":"([^"]+)"')
            if (-not $mc.Success -or $mc.Groups[1].Value -notmatch "^($interesting)$") { continue }
            $kind = ''
            try { $j = $line | ConvertFrom-Json; if ($j.data -and $j.data.kind) { $kind = " ($($j.data.kind))" }; $msg = [string]$j.message } catch { $msg = '' }
            Out-Line ("   {0}  {1,-7} {2}{3}  {4}" -f $ts.ToString($fmt), $svc, $mc.Groups[1].Value, $kind, $msg)
            $found = $true
        }
    }
    $sorted = @($helperTs | Sort-Object)
    $inWin = @($sorted | Where-Object { $_ -ge $winStart -and $_ -le $winEnd }).Count
    $gapMin = 0; $gapA = $null; $gapB = $null
    $prev = $lo
    foreach ($t in ($sorted + @($hi))) {
        $g = ($t - $prev).TotalMinutes
        if ($g -gt $gapMin) { $gapMin = $g; $gapA = $prev; $gapB = $t }
        $prev = $t
    }
    Out-Line ("   [$envDir] HelperService wrote {0} log lines inside the window; longest silence {1} min ({2} -> {3})" -f $inWin, [math]::Round($gapMin, 1), $gapA.ToString($fmt), $gapB.ToString($fmt))
    $found = $true
}
if (-not $found) { Out-Line '   no PiFocus agent logs found on this PC' }
Out-Line ''

# ── Is the history complete? ────────────────────────────────────────────────
Out-Line '== Event log history'
try {
    $oldest = Get-WinEvent -LogName System -MaxEvents 1 -Oldest -ErrorAction Stop
    Out-Line ("   System log starts at {0}" -f $oldest.TimeCreated.ToString($fmt))
    if ($oldest.TimeCreated -gt $winStart) { Out-Line '   WARNING: the log starts after the window: its events are gone.' }
}
catch { Out-Line '   could not read the oldest System event' }
try {
    $cleared = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 104; StartTime = $winStart.AddDays(-1) } -ErrorAction Stop)
    foreach ($e in $cleared) { Out-Line ("   WARNING: a Windows log was cleared at {0}" -f $e.TimeCreated.ToString($fmt)) }
}
catch { }
Out-Line ''

# ── Verdict ─────────────────────────────────────────────────────────────────
Out-Line '== Timeline (Windows)'
$timeline = @($asleep | ForEach-Object { [pscustomobject]@{ Start = $_.Start; End = $_.End; What = 'ASLEEP / standby / off' } }) +
            @($awake | ForEach-Object { [pscustomobject]@{ Start = $_.Start; End = $_.End; What = 'awake' } })
foreach ($t in ($timeline | Sort-Object Start)) {
    if (($t.End - $t.Start).TotalSeconds -lt 30) { continue }
    Out-Line ("   {0} -> {1}  {2,-23} {3}" -f $t.Start.ToString('HH:mm:ss'), $t.End.ToString('HH:mm:ss'), $t.What, (Format-Duration (Get-Minutes $t.Start $t.End)))
}
Out-Line ("   Total: asleep / standby / off {0}, awake {1}, of {2}" -f (Format-Duration $covered), (Format-Duration ($windowMin - $covered)), (Format-Duration $windowMin))
Out-Line '   (awake = Windows was on; it does not say whether someone was using it: see the lock section)'
Out-Line ''

Out-Line '== Verdict'
if ($fullDay) {
    Out-Line "   Whole day: asleep / standby / off for $(Format-Duration $covered), awake for $(Format-Duration ($windowMin - $covered)) (timeline above)."
    Out-Line '   Compare a PiFocus Sleep/Standby period with the timeline: inside an ASLEEP period = real sleep;'
    Out-Line '   inside an awake period = send this report to the PiFocus team.'
}
elseif ($covered -ge 0.8 * $windowMin) {
    Out-Line "   YES: Windows recorded this PC asleep / in standby / off for $covered of $windowMin min of the window."
}
elseif ($covered -gt 0) {
    Out-Line "   PARTLY: asleep / standby / off for $covered of $windowMin min; awake for the rest (see the times above)."
}
else {
    Out-Line "   NO: Windows recorded no sleep, standby or shutdown in the window: the PC was awake."
    Out-Line '   If PiFocus shows Sleep/Standby here, send this report to the PiFocus team. If PiFocus shows'
    Out-Line '   "Windows Locked" / Inactive, check the lock section above.'
}

if (-not $OutFile) {
    $dirOut = $PSScriptRoot; if (-not $dirOut) { $dirOut = (Get-Location).Path }
    $OutFile = Join-Path $dirOut ("PiFocus-sleep-check-{0}-{1}.txt" -f $Date, $fileTag)
}
try { $report | Set-Content -Path $OutFile -Encoding UTF8; Write-Host "`nSaved: $OutFile" }
catch { Write-Host "`nCould not save the report: $($_.Exception.Message)" }
