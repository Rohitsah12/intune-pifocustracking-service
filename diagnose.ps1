<#
==============================================================================
 PiFocus Agent - diagnose.ps1   (one file, no parameters needed)
==============================================================================
 Finds out, in ONE run, why a device does not send PiFocus activity data.

 It does not look for known incidents one by one. It:
   1. COLLECTS everything about the agent: files (versions, hashes, signatures,
      DLL imports), the Windows service, processes, registry, the named pipe,
      EVERY Windows event log entry that mentions PiFocus, the agent's own logs,
      the install / Intune / desktop-app logs, crash reports, security policies
      (App Control, AppLocker, Smart App Control, antivirus, firewall), the
      network path to the backend, and the backend's own answer for this device.
   2. CHECKS the data path step by step:
        1 installed  2 allowed to run  3 service running  4 service working
        5 helper running for the signed-in user  6 device key  7 tracking on
        8 activity captured  9 network to the backend  10 uploads accepted
   3. EXPLAINS the first broken step: what is wrong, why (every Windows,
      network and HTTP error code is decoded by Windows itself), since when,
      what changed on the device just before, and how to fix it. Every other
      problem it found is listed after that, each with its reason.

 Run as administrator (Intune can run it as SYSTEM):
     powershell -ExecutionPolicy Bypass -File .\diagnose.ps1
 Covers prod and stage installs (both, when both are present).

 Writes C:\pifocus\PiFocusDiag.logs (the report) and PiFocusDiag.zip (the
 evidence it read, with activity contents and keys removed), and uploads the
 report to the PiFocus backend. It changes nothing else on the device: it
 only reads, and it test-loads the PiFocus files without running them.
==============================================================================
#>
param(
    [int]$Days = 14,        # how far back to read event logs and agent logs
    [switch]$NoUpload,      # do not upload the report to the backend
    [switch]$NoZip          # do not write PiFocusDiag.zip
)

# A 32-bit PowerShell (Intune runs scripts 32-bit unless told otherwise) sees the
# 32-bit registry and cannot test-load 64-bit files: run again in the 64-bit one.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64') {
    $ps64 = Join-Path $env:WINDIR 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $ps64) {
        $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Days', $Days)
        if ($NoUpload) { $relaunch += '-NoUpload' }
        if ($NoZip)    { $relaunch += '-NoZip' }
        & $ps64 @relaunch
        exit $LASTEXITCODE
    }
}

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$script:T0       = Get-Date
if ($Days -lt 1) { $Days = 1 }
$script:Since    = $script:T0.AddDays(-$Days)
$script:LangMode = [string]$ExecutionContext.SessionState.LanguageMode
$script:ScriptVersion = '2.0 (2026-12-10)'

#==============================================================================
# Environments (mirror of Env.h / Env-Config.ps1 / env.ts)
#==============================================================================
$script:Envs = @(
    @{ Name = 'prod'; Service = 'PiFocusWindowService'; Display = 'PiFocus Window Service'
       InstallDir = 'C:\Program Files\PiFocus\Agent'; DataDir = 'C:\ProgramData\PiFocus'; MonDir = 'C:\ProgramData\ProgramMonitor'
       Hklm = 'SOFTWARE\PiFocus'; Hkcu = 'Software\PiFocus'; Pipe = 'PiFocusIPC'
       PauseEvent = 'Global\PiFocusPauseEvent'; ModeEvent = 'Global\PiFocusModeChanged'; HelperMutex = 'Global\PiFocusHelperSingleton'
       ApiHost = 'api.penpencil.co'; WsHost = 'pi-os-backend.penpencil.co'
       AppDirName = 'pi-focus-business-app'; AppExe = 'piFocus Business.exe' },
    @{ Name = 'stage'; Service = 'PiFocusWindowServiceStage'; Display = 'PiFocus Window Service (Staging)'
       InstallDir = 'C:\Program Files\PiFocus\AgentStage'; DataDir = 'C:\ProgramData\PiFocusStage'; MonDir = 'C:\ProgramData\ProgramMonitorStage'
       Hklm = 'SOFTWARE\PiFocusStage'; Hkcu = 'Software\PiFocusStage'; Pipe = 'PiFocusIPCStage'
       PauseEvent = 'Global\PiFocusPauseEventStage'; ModeEvent = 'Global\PiFocusModeChangedStage'; HelperMutex = 'Global\PiFocusHelperSingletonStage'
       ApiHost = 'stage-api.penpencil.co'; WsHost = 'pi-os-backend-stage.penpencil.co'
       AppDirName = 'pi-focus-business-app-stage'; AppExe = 'piFocus Business Staging.exe' }
)
$script:ApiPrefix   = '/pi-os-backend/v1/pi-focus-business'
$script:TokenEntropy = 'PiFocus.DeviceApiKey.v1'     # DeviceToken.cpp / DeviceTokenManager.cpp
# Anything that names a PiFocus file, folder, service or app.
$script:OurRx   = '(?i)pifocus|windowservice\.exe|helperservice\.exe|pi-focus-business|programmonitor'
$script:StageRx = '(?i)pifocus\w*stage|agentstage|programmonitorstage|\(staging\)|pi-focus-business-app-stage|business staging'
# Where the report is uploaded (kept on STAGE on purpose; the network checks
# below test the host each installed agent really uses).
$script:DiagUploadHost = 'stage-api.penpencil.co'

#==============================================================================
# Output and small helpers
#==============================================================================
# Everything below must also run in Constrained Language Mode (devices with an
# App Control / WDAC policy run unsigned scripts that way): no [pscustomobject],
# no New-Object of .NET types, no [math]/[Convert]/[IO.File]/[Environment] calls.
# Records are hashtables, lists are plain arrays.
function New-List { return ,@() }
$script:Lines   = New-List
$script:Gaps    = New-List     # checks that could not run, and why
$script:Timing  = New-List
$script:Items   = New-List     # every problem signal, grouped
$script:ItemIdx = @{}
$script:Changes = New-List     # what changed on the device, with times
$Dev = @{}                       # device facts

function Out-Rep { param([string]$Text = '', [string]$Color = 'Gray')
    if ($script:Colors -notcontains $Color) { $Color = 'Gray' }
    Write-Host $Text -ForegroundColor $Color
    $script:Lines += $Text
}
function Out-Head { param([string]$Title)
    Out-Rep ''
    Out-Rep ('=' * 100) 'DarkCyan'
    Out-Rep ('  ' + $Title) 'Cyan'
    Out-Rep ('=' * 100) 'DarkCyan'
}
function Out-Sub { param([string]$Title) Out-Rep ''; Out-Rep ('  -- ' + $Title + ' --') 'DarkCyan' }
function Out-KV  { param([string]$K, $V, [string]$Color = 'Gray') Out-Rep (('    {0,-30} {1}' -f $K, $V)) $Color }

function Step { param([string]$StepName, [scriptblock]$StepBody)
    $t = Get-Date
    Write-Host ('  ... ' + $StepName) -ForegroundColor DarkGray
    try { & $StepBody } catch { $script:Gaps += ('{0}: {1}' -f $StepName, $_.Exception.Message) }
    $script:Timing += ('{0,-52} {1,6:N1} s' -f $StepName, ((Get-Date) - $t).TotalSeconds)
}
function Add-Gap { param([string]$Text) $script:Gaps += $Text }

# Small helpers that avoid .NET static calls (refused in Constrained Language).
$script:Colors = 'Black','DarkBlue','DarkGreen','DarkCyan','DarkRed','DarkMagenta','DarkYellow','Gray','DarkGray','Blue','Green','Cyan','Red','Magenta','Yellow','White'
function Round1 { param($N) if ($null -eq $N) { return $null } return [double]('{0:F1}' -f [double]$N) }
function Abs1   { param($N) $n = [double]$N; if ($n -lt 0) { return -$n } return $n }
function Min2   { param($A, $B) if ($A -lt $B) { return $A } return $B }
function ConvertFrom-Hex { param([string]$Hex)   # '80070005' -> 2147942405 (unsigned)
    $v = [long]('0x' + $Hex)
    if ($v -lt 0) { $v += 4294967296 }
    return $v
}
function Read-Lines { param([string]$Path)
    # the comma keeps the lazy reader whole, so big logs stream instead of piling up
    try { return ,([System.IO.File]::ReadLines($Path)) } catch {}
    return ,@(Get-Content -LiteralPath $Path -ErrorAction Stop)
}
function Read-Text { param([string]$Path, [switch]$Unicode)
    if ($Unicode) {
        try { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::Unicode) } catch {}
        return (Get-Content -LiteralPath $Path -Raw -Encoding Unicode -ErrorAction Stop)
    }
    try { return [System.IO.File]::ReadAllText($Path) } catch {}
    return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop)
}

function Fmt-Time { param($T) if ($T -is [datetime]) { return $T.ToString('yyyy-MM-dd HH:mm') } return '-' }
function Fmt-Age  { param($T)
    if (-not ($T -is [datetime])) { return 'never' }
    $s = ($script:T0 - $T).TotalSeconds
    if ($s -lt 0) { $s = 0 }
    if ($s -lt 120)   { return ('{0:N0} s ago' -f $s) }
    if ($s -lt 7200)  { return ('{0:N0} min ago' -f ($s / 60)) }
    if ($s -lt 172800){ return ('{0:N1} h ago' -f ($s / 3600)) }
    return ('{0:N1} days ago' -f ($s / 86400))
}
function Short { param([string]$S, [int]$Max = 220)
    if (-not $S) { return '' }
    $S = ($S -replace '\s+', ' ').Trim()
    if ($S.Length -gt $Max) { return $S.Substring(0, $Max) + '...' }
    return $S
}
# Never print keys or tokens: mask anything that looks like one.
function Hide-Secrets { param([string]$S)
    if (-not $S) { return $S }
    $S = $S -replace '(?i)("?(?:xx-device-token|device-?token|deviceapikey|apikey|api_key|authorization|bearer|access_?token|refresh_?token|id_?token|secret|password)"?\s*[:=]\s*"?)([^\s",;}]{4,})', '$1<hidden>'
    $S = $S -replace 'eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}', '<jwt-hidden>'
    # device keys are "<id>.<secret>": two long parts with digits in both
    $S = $S -replace '\b(?=[A-Za-z_-]*\d)[A-Za-z0-9_-]{20,}\.(?=[A-Za-z_-]*\d)[A-Za-z0-9_-]{32,}\b', '<key-hidden>'
    return $S
}
# Collapse numbers, ids and hex so the same message groups together.
function Get-Template { param([string]$S)
    if (-not $S) { return '' }
    $t = $S -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<id>'
    $t = $t -replace '0x[0-9a-fA-F]+', '<hex>'
    $t = $t -replace '\b[0-9a-fA-F]{16,}\b', '<id>'
    $t = $t -replace '\d+', '#'
    $t = ($t -replace '\s+', ' ').Trim()
    if ($t.Length -gt 180) { $t = $t.Substring(0, 180) }
    return $t
}
function Get-Latest { param($Times)
    $x = @(@($Times) | Where-Object { $_ -is [datetime] } | Sort-Object)
    if ($x.Count -gt 0) { return $x[-1] }
    return $null
}
function To-Date { param($V)
    if ($null -eq $V) { return $null }
    if ($V -is [datetime]) { return $V }
    try { return [datetime]$V } catch { return $null }
}

#==============================================================================
# Native helper (Windows APIs). Not available in Constrained Language Mode:
# then the script falls back to cmdlets and says what it could not check.
#==============================================================================
$script:Native = $false
$NativeCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;
using System.Threading;

public static class PFDiag
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FreeLibrary(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern int FormatMessageW(uint flags, IntPtr source, uint id, uint lang, StringBuilder buf, int size, IntPtr args);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenEventW(uint access, bool inherit, string name);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenMutexW(uint access, bool inherit, string name);
    [DllImport("kernel32.dll")]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("wtsapi32.dll", SetLastError = true)]
    static extern bool WTSQueryUserToken(uint session, out IntPtr token);
    [DllImport("wtsapi32.dll", SetLastError = true)]
    static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr info, out int count);
    [DllImport("wtsapi32.dll", SetLastError = true)]
    static extern bool WTSQuerySessionInformationW(IntPtr server, uint session, int cls, out IntPtr buf, out uint bytes);
    [DllImport("wtsapi32.dll")]
    static extern void WTSFreeMemory(IntPtr p);
    [DllImport("user32.dll")]
    static extern bool GetLastInputInfo(ref LASTINPUTINFO lii);

    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [StructLayout(LayoutKind.Sequential)]
    struct WTS_SESSION_INFO { public uint SessionId; public IntPtr WinStationName; public int State; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX; public int dwY; public int dwXSize; public int dwYSize; public int dwXCountChars;
        public int dwYCountChars; public int dwFillAttribute; public int dwFlags; public short wShowWindow;
        public short cbReserved2; public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags,
                                      IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);

    // Text Windows has for an error code (Win32, NTSTATUS via ntdll.dll, WinHTTP via winhttp.dll).
    public static string Message(uint code, string module)
    {
        uint flags = 0x1000 | 0x200;
        IntPtr h = IntPtr.Zero;
        if (!String.IsNullOrEmpty(module)) {
            h = LoadLibraryExW(module, IntPtr.Zero, 0x2 | 0x800);
            if (h != IntPtr.Zero) flags |= 0x800;
        }
        StringBuilder sb = new StringBuilder(4096);
        int n = FormatMessageW(flags, h, code, 0, sb, sb.Capacity, IntPtr.Zero);
        if (h != IntPtr.Zero) FreeLibrary(h);
        if (n <= 0) return null;
        return sb.ToString().Replace("\r", " ").Replace("\n", " ").Trim();
    }

    // Can Windows start this exe here? The process is created SUSPENDED and
    // killed at once: none of its code runs. App Control, AppLocker, Smart App
    // Control and antivirus decide at this point. 0 = allowed, else Win32 error.
    public static int ProbeExe(string path)
    {
        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        PROCESS_INFORMATION pi;
        StringBuilder cmd = new StringBuilder("\"" + path + "\" --pifocus-diagnose-probe");
        bool ok = CreateProcessW(path, cmd, IntPtr.Zero, IntPtr.Zero, false, 0x4 | 0x08000000, IntPtr.Zero,
                                 Path.GetDirectoryName(path), ref si, out pi);
        if (!ok) return Marshal.GetLastWin32Error();
        TerminateProcess(pi.hProcess, 0);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        return 0;
    }

    // Can Windows map this DLL as code? DONT_RESOLVE_DLL_REFERENCES: DllMain does not run.
    public static int ProbeDll(string path)
    {
        IntPtr h = LoadLibraryExW(path, IntPtr.Zero, 0x1);
        if (h == IntPtr.Zero) return Marshal.GetLastWin32Error();
        FreeLibrary(h);
        return 0;
    }

    // PE header: machine, static imports, delay-loaded imports.
    public static string[] PeInfo(string path)
    {
        byte[] b = File.ReadAllBytes(path);
        if (b.Length < 0x40 || b[0] != 'M' || b[1] != 'Z') return new string[] { "not a program file", "", "" };
        int pe = BitConverter.ToInt32(b, 0x3C);
        if (pe <= 0 || pe + 24 > b.Length || BitConverter.ToUInt32(b, pe) != 0x4550) return new string[] { "not a program file", "", "" };
        ushort machine = BitConverter.ToUInt16(b, pe + 4);
        int nsec = BitConverter.ToUInt16(b, pe + 6);
        int optSize = BitConverter.ToUInt16(b, pe + 20);
        int opt = pe + 24;
        ushort magic = BitConverter.ToUInt16(b, opt);
        int dd = opt + (magic == 0x20B ? 112 : 96);
        int sec = opt + optSize;
        string m = machine == 0x8664 ? "x64" : machine == 0x14C ? "x86" : machine == 0xAA64 ? "ARM64" : ("0x" + machine.ToString("X4"));
        List<string> imp = new List<string>();
        List<string> dly = new List<string>();
        uint impRva = BitConverter.ToUInt32(b, dd + 8);
        int off = RvaToOff(b, sec, nsec, impRva);
        if (impRva != 0 && off > 0) {
            for (int i = 0; i < 4096; i++) {
                int d = off + i * 20;
                if (d + 20 > b.Length) break;
                uint nameRva = BitConverter.ToUInt32(b, d + 12);
                if (nameRva == 0) break;
                string n = ReadStr(b, RvaToOff(b, sec, nsec, nameRva));
                if (n != null) imp.Add(n);
            }
        }
        uint dRva = BitConverter.ToUInt32(b, dd + 13 * 8);
        off = RvaToOff(b, sec, nsec, dRva);
        if (dRva != 0 && off > 0) {
            for (int i = 0; i < 4096; i++) {
                int d = off + i * 32;
                if (d + 32 > b.Length) break;
                uint nameRva = BitConverter.ToUInt32(b, d + 4);
                if (nameRva == 0) break;
                string n = ReadStr(b, RvaToOff(b, sec, nsec, nameRva));
                if (n != null) dly.Add(n);
            }
        }
        return new string[] { m, String.Join("|", imp.ToArray()), String.Join("|", dly.ToArray()) };
    }
    static int RvaToOff(byte[] b, int sec, int nsec, uint rva)
    {
        for (int i = 0; i < nsec; i++) {
            int s = sec + i * 40;
            if (s + 40 > b.Length) break;
            uint vs = BitConverter.ToUInt32(b, s + 8), va = BitConverter.ToUInt32(b, s + 12);
            uint rs = BitConverter.ToUInt32(b, s + 16), raw = BitConverter.ToUInt32(b, s + 20);
            uint size = Math.Max(vs, rs);
            if (rva >= va && rva < va + size) return (int)(rva - va + raw);
        }
        return -1;
    }
    static string ReadStr(byte[] b, int off)
    {
        if (off <= 0 || off >= b.Length) return null;
        int e = off;
        while (e < b.Length && b[e] != 0 && e - off < 260) e++;
        return Encoding.ASCII.GetString(b, off, e - off);
    }

    // Signed-in sessions: "id|user|domain|state|lock".
    public static string[] Sessions()
    {
        string[] st = { "Active", "Connected", "ConnectQuery", "Shadow", "Disconnected", "Idle", "Listen", "Reset", "Down", "Init" };
        List<string> o = new List<string>();
        IntPtr p; int c;
        if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out p, out c)) return o.ToArray();
        int sz = Marshal.SizeOf(typeof(WTS_SESSION_INFO));
        for (int i = 0; i < c; i++) {
            WTS_SESSION_INFO si = (WTS_SESSION_INFO)Marshal.PtrToStructure(new IntPtr(p.ToInt64() + i * sz), typeof(WTS_SESSION_INFO));
            if (si.SessionId == 0 || si.SessionId >= 65536) continue;
            string u = "", dom = "", lk = "unknown";
            IntPtr b; uint n;
            if (WTSQuerySessionInformationW(IntPtr.Zero, si.SessionId, 5, out b, out n) && b != IntPtr.Zero) { u = Marshal.PtrToStringUni(b); WTSFreeMemory(b); }
            if (WTSQuerySessionInformationW(IntPtr.Zero, si.SessionId, 7, out b, out n) && b != IntPtr.Zero) { dom = Marshal.PtrToStringUni(b); WTSFreeMemory(b); }
            // WTSSessionInfoEx: SessionFlags at offset 16 (0 = locked, 1 = unlocked).
            if (WTSQuerySessionInformationW(IntPtr.Zero, si.SessionId, 25, out b, out n) && b != IntPtr.Zero) {
                int f = Marshal.ReadInt32(b, 16); WTSFreeMemory(b);
                lk = f == 0 ? "locked" : f == 1 ? "unlocked" : "unknown";
            }
            string s = (si.State >= 0 && si.State < st.Length) ? st[si.State] : si.State.ToString();
            o.Add(si.SessionId + "|" + u + "|" + dom + "|" + s + "|" + lk);
        }
        WTSFreeMemory(p);
        return o.ToArray();
    }

    // Milliseconds since the last keyboard/mouse input in THIS process's session.
    public static long IdleMs()
    {
        LASTINPUTINFO l = new LASTINPUTINFO();
        l.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref l)) return -1;
        return (long)unchecked((uint)Environment.TickCount - l.dwTime);
    }

    // 1 = signaled, 0 = not signaled, negative = -(Win32 error) when it cannot be opened.
    public static int EventState(string name)
    {
        IntPtr h = OpenEventW(0x00100000, false, name);
        if (h == IntPtr.Zero) return -Marshal.GetLastWin32Error();
        uint w = WaitForSingleObject(h, 0);
        CloseHandle(h);
        return w == 0 ? 1 : 0;
    }
    // 1 = exists, negative = -(Win32 error). Never waits on (takes) the mutex.
    public static int MutexExists(string name)
    {
        IntPtr h = OpenMutexW(0x00100000, false, name);
        if (h == IntPtr.Zero) return -Marshal.GetLastWin32Error();
        CloseHandle(h);
        return 1;
    }

    // One request to the service's named pipe: uint32 LE length + JSON, sent as two writes.
    public static string Pipe(string name, string json, int timeoutMs)
    {
        try {
            using (NamedPipeClientStream p = new NamedPipeClientStream(".", name, PipeDirection.InOut)) {
                p.Connect(timeoutMs);
                byte[] body = Encoding.UTF8.GetBytes(json);
                p.Write(BitConverter.GetBytes((uint)body.Length), 0, 4); p.Flush();
                p.Write(body, 0, body.Length); p.Flush();
                byte[] hdr = ReadExact(p, 4, timeoutMs);
                int len = (int)BitConverter.ToUInt32(hdr, 0);
                if (len <= 0 || len > 1048576) return "ERR|implausible reply length " + len;
                return "OK|" + Encoding.UTF8.GetString(ReadExact(p, len, timeoutMs));
            }
        } catch (Exception e) { return "ERR|" + e.GetType().Name + ": " + e.Message; }
    }
    static byte[] ReadExact(Stream s, int n, int timeoutMs)
    {
        byte[] buf = new byte[n]; int got = 0;
        while (got < n) {
            IAsyncResult ar = s.BeginRead(buf, got, n - got, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(timeoutMs)) throw new TimeoutException("no reply within " + timeoutMs + " ms");
            int r = s.EndRead(ar);
            if (r <= 0) throw new IOException("pipe closed after " + got + " of " + n + " bytes");
            got += r;
        }
        return buf;
    }

    // Decrypt the device key (DPAPI, user scope) as the signed-in user: directly when
    // this script runs as that user, by impersonation when it runs as SYSTEM.
    public static string Unprotect(byte[] blob, string entropy, out string how)
    {
        byte[] ent = Encoding.ASCII.GetBytes(entropy);
        how = "";
        try {
            byte[] p = ProtectedData.Unprotect(blob, ent, DataProtectionScope.CurrentUser);
            how = "as the user running this script";
            return Encoding.UTF8.GetString(p);
        } catch (Exception e1) { how = "not as this account (" + e1.Message.Trim() + ")"; }
        uint s = WTSGetActiveConsoleSessionId();
        IntPtr tok;
        if (s == 0xFFFFFFFF || !WTSQueryUserToken(s, out tok)) {
            how += "; no access to the signed-in user's keys (Win32 " + Marshal.GetLastWin32Error() + "; only SYSTEM or that user can read them)";
            return null;
        }
        try {
            using (WindowsImpersonationContext ctx = WindowsIdentity.Impersonate(tok)) {
                byte[] p = ProtectedData.Unprotect(blob, ent, DataProtectionScope.CurrentUser);
                how = "as the signed-in user (impersonated)";
                return Encoding.UTF8.GetString(p);
            }
        } catch (Exception e2) { how += "; impersonated: " + e2.Message.Trim(); return null; }
        finally { CloseHandle(tok); }
    }

    // TCP + TLS: [ok, connectMs, protocol, subject, issuer, notAfter, chain, error, ip]
    public static string[] Tls(string host, int port, int timeoutMs)
    {
        string[] r = new string[9];
        r[0] = "0";
        Stopwatch sw = Stopwatch.StartNew();
        try {
            using (TcpClient c = new TcpClient()) {
                IAsyncResult ar = c.BeginConnect(host, port, null, null);
                if (!ar.AsyncWaitHandle.WaitOne(timeoutMs)) { r[7] = "TCP connect timed out after " + timeoutMs + " ms"; return r; }
                c.EndConnect(ar);
                r[1] = sw.ElapsedMilliseconds.ToString();
                r[8] = ((IPEndPoint)c.Client.RemoteEndPoint).Address.ToString();
                X509Certificate2 got = null; string chainInfo = "";
                RemoteCertificateValidationCallback cb = delegate(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) {
                    if (cert != null) got = new X509Certificate2(cert);
                    StringBuilder sb = new StringBuilder(errors.ToString());
                    if (chain != null) foreach (X509ChainStatus cs in chain.ChainStatus) sb.Append("; " + cs.Status + " " + cs.StatusInformation.Trim());
                    chainInfo = sb.ToString();
                    return true;
                };
                using (SslStream ssl = new SslStream(c.GetStream(), false, cb)) {
                    ssl.ReadTimeout = timeoutMs; ssl.WriteTimeout = timeoutMs;
                    ssl.AuthenticateAsClient(host, null, SslProtocols.Tls12, false);
                    r[2] = ssl.SslProtocol.ToString();
                    if (got != null) { r[3] = got.Subject; r[4] = got.Issuer; r[5] = got.NotAfter.ToString("yyyy-MM-dd"); }
                    r[6] = chainInfo;
                    r[0] = "1";
                }
            }
        } catch (Exception e) {
            StringBuilder sb = new StringBuilder();
            Exception x = e;
            while (x != null) {
                if (sb.Length > 0) sb.Append(" -> ");
                SocketException se = x as SocketException;
                sb.Append(se != null ? ("socket error " + se.ErrorCode + ": " + se.Message) : x.Message);
                x = x.InnerException;
            }
            r[7] = sb.ToString();
        }
        return r;
    }

    // HTTPS GET: [status, statusText or error, body (first 4 KB), ms, Date header]
    public static string[] Http(string url, string token, string proxy, int timeoutMs)
    {
        Stopwatch sw = Stopwatch.StartNew();
        try {
            ServicePointManager.SecurityProtocol = ServicePointManager.SecurityProtocol | SecurityProtocolType.Tls12;
            HttpWebRequest q = (HttpWebRequest)WebRequest.Create(url);
            q.Method = "GET"; q.Timeout = timeoutMs; q.ReadWriteTimeout = timeoutMs; q.AllowAutoRedirect = false;
            q.UserAgent = "PiFocus-diagnose";
            if (proxy == null || proxy == "" || proxy == "direct") q.Proxy = null;
            else if (proxy == "system") q.Proxy = WebRequest.GetSystemWebProxy();
            else q.Proxy = new WebProxy(proxy);
            if (!String.IsNullOrEmpty(token)) q.Headers.Add("xx-device-token", token);
            HttpWebResponse resp = null;
            try { resp = (HttpWebResponse)q.GetResponse(); }
            catch (WebException we) {
                resp = we.Response as HttpWebResponse;
                if (resp == null) return new string[] { "0", we.Status.ToString() + ": " + Flat(we), "", sw.ElapsedMilliseconds.ToString(), "" };
            }
            using (resp) {
                string body = "";
                using (StreamReader rd = new StreamReader(resp.GetResponseStream())) { body = rd.ReadToEnd(); }
                if (body.Length > 4096) body = body.Substring(0, 4096);
                return new string[] { ((int)resp.StatusCode).ToString(), resp.StatusDescription, body,
                                      sw.ElapsedMilliseconds.ToString(), resp.Headers["Date"] ?? "" };
            }
        } catch (Exception e) { return new string[] { "0", Flat(e), "", sw.ElapsedMilliseconds.ToString(), "" }; }
    }
    static string Flat(Exception e)
    {
        StringBuilder sb = new StringBuilder();
        while (e != null) { if (sb.Length > 0) sb.Append(" -> "); sb.Append(e.Message); e = e.InnerException; }
        return sb.ToString();
    }
}
'@
if ($script:LangMode -eq 'FullLanguage') {
    try {
        if (-not ('PFDiag' -as [type])) { Add-Type -TypeDefinition $NativeCode -ReferencedAssemblies 'System.Security' -ErrorAction Stop }
        $script:Native = $true
    } catch { Add-Gap ('Windows API helper could not be compiled: ' + $_.Exception.Message) }
} else {
    Add-Gap ('PowerShell runs in ' + $script:LangMode + ' (usually an App Control policy that does not trust this script). Checks that need Windows APIs were skipped: file load test, DLL imports, named pipe, device-key check with the backend, TLS details.')
}

# Fast JSON for the agent logs (falls back to ConvertFrom-Json).
$script:Json = $null
if ($script:LangMode -eq 'FullLanguage') {
    try { Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop; $script:Json = New-Object System.Web.Script.Serialization.JavaScriptSerializer; $script:Json.MaxJsonLength = 67108864 } catch {}
}
function ConvertFrom-JsonText { param([string]$Text)
    if ($script:Json) { try { return $script:Json.DeserializeObject($Text) } catch { return $null } }
    try { return ($Text | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

#==============================================================================
# Error codes: decoded by Windows, classified by what they mean
#==============================================================================
$script:CodeText = @{}
function ConvertTo-Code { param($V)
    if ($null -eq $V) { return $null }
    $s = ([string]$V).Trim()
    if ($s -match '^%%(\d+)$') { return [long]$matches[1] }
    if ($s -match '^0[xX]([0-9a-fA-F]{1,8})$') { return (ConvertFrom-Hex $matches[1]) }
    if ($s -match '^-?\d{1,11}$') { $n = [long]$s; if ($n -lt 0) { $n += 4294967296L }; return $n }
    return $null
}
function Get-CodeText { param($V)
    $n = ConvertTo-Code $V
    if ($null -eq $n) { return [string]$V }
    if ($script:CodeText.ContainsKey($n)) { return $script:CodeText[$n] }
    $msg = $null
    if ($script:Native) {
        try {
            if ($n -ge 12000 -and $n -le 12999) { $msg = [PFDiag]::Message([uint32]$n, 'winhttp.dll') }
            if (-not $msg -and ($n -band 0xC0000000L) -eq 0xC0000000L) { $msg = [PFDiag]::Message([uint32]$n, 'ntdll.dll') }
            if (-not $msg -and ($n -band 0xFFFF0000L) -eq 0x80070000L) { $msg = [PFDiag]::Message([uint32]($n -band 0xFFFFL), $null) }
            if (-not $msg) { $msg = [PFDiag]::Message([uint32]$n, $null) }
            if (-not $msg -and ($n -band 0xC0000000L) -eq 0x40000000L) { $msg = [PFDiag]::Message([uint32]$n, 'ntdll.dll') }
        } catch {}
    } elseif ($n -lt 65536) {
        try { $o = @(& net.exe helpmsg $n 2>$null | Where-Object { $_ -and $_.Trim() }); if ($o.Count -gt 0) { $msg = ([string]$o[0]).Trim() } } catch {}
    }
    if (-not $msg -and $n -eq 0xE06D7363L) { $msg = 'Unhandled C++ exception (a throw that nothing caught).' }
    if (-not $msg -and $n -ge 100 -and $n -le 599) { $msg = $null }
    $txt = if ($n -lt 65536) { '{0} (0x{1:X})' -f $n, $n } else { '0x{0:X8}' -f $n }
    if ($msg) { $txt = $txt + ' ' + ($msg -replace '%\d', '...') }
    $script:CodeText[$n] = $txt
    return $txt
}
# Codes inside free text: %%4551, 0xC0000005, "error 1067", "win32=12007".
function Find-Codes { param([string]$Text)
    $out = @()
    if (-not $Text) { return $out }
    foreach ($m in [regex]::Matches($Text, '%%(\d{1,6})')) { $out += [long]$m.Groups[1].Value }
    foreach ($m in [regex]::Matches($Text, '\b0[xX]([0-9a-fA-F]{8})\b')) { $out += (ConvertFrom-Hex $m.Groups[1].Value) }
    foreach ($m in [regex]::Matches($Text, '(?i)\b(?:error|err|win32|gle|lasterror|last error|exit ?code|code|status|hresult|hr)\s*(?:code)?\s*[=:]?\s*(-?\d{1,10})\b')) {
        $n = [long]$m.Groups[1].Value
        if ($n -lt 0) { $n += 4294967296L }
        if ($n -ne 0) { $out += $n }
    }
    return @($out | Select-Object -Unique)
}
function Expand-Codes { param($Nums)
    $all = @()
    foreach ($n in @($Nums)) {
        if ($null -eq $n) { continue }
        $all += [long]$n
        if (([long]$n -band 0xFFFF0000L) -eq 0x80070000L) { $all += ([long]$n -band 0xFFFFL) }
    }
    return @($all | Select-Object -Unique)
}

# What a problem MEANS, from its codes first and its words second. Ordered.
$script:Classes = @(
    @{ C = 'policy-block';  Codes = @(1260, 4551, 4556, 4557, 4558, 4559, 4580, 4581, 4582, 4583, 577, 0xC0000428L, 0xC0E90002L, 0xC000035FL)
       Rx = '(?i)application control|applocker|code integrity|smart app control|software restriction|blocked by (your )?(system administrator|group policy|policy)|did not meet the .*signing|signing level requirements' },
    @{ C = 'av-block';      Codes = @(225, 226, 0xC0000906L)
       Rx = '(?i)\bvirus\b|malware|quarantin|potentially unwanted|threat (was )?(detected|found)|operation did not complete successfully because the file contains' },
    @{ C = 'file-missing';  Codes = @(2, 3, 126, 0xC0000135L, 0xC0000034L, 0xC000003AL)
       Rx = '(?i)cannot find the (file|path) specified|specified module could not be found|dll was not found|system cannot find' },
    @{ C = 'access-denied'; Codes = @(5, 0xC0000022L)
       Rx = '(?i)access (is )?denied' },
    @{ C = 'bad-image';     Codes = @(193, 216, 14001, 0xC000007BL, 0xC0000139L, 0xC0150002L, 0xC0000142L)
       Rx = '(?i)not a valid win32 application|side-by-side configuration|procedure entry point|invalid image|application was unable to start correctly' },
    @{ C = 'disabled';      Codes = @(1058); Rx = '(?i)service (is|has been) disabled' },
    @{ C = 'logon-failed';  Codes = @(1069, 1385); Rx = '(?i)logon failure' },
    @{ C = 'start-timeout'; Codes = @(1053); Rx = '(?i)did not respond to the start or control request in a timely fashion|timeout .* waiting for the .* service to connect' },
    @{ C = 'crash';         Codes = @(1067, 0xC0000005L, 0xC0000409L, 0xC0000374L, 0xC00000FDL, 0xE06D7363L, 0xC0000094L, 0xC000001DL, 0xC0000602L, 0x80000003L)
       Rx = '(?i)terminated unexpectedly|faulting application|stopped working|access violation|crash' },
    @{ C = 'dns';           Codes = @(12007, 11001, 11004, 9003, 12006)
       Rx = '(?i)name not resolved|no such host|could not be resolved|name resolution|host not found' },
    @{ C = 'proxy';         Codes = @(407, 12180, 12166, 12165)
       Rx = '(?i)proxy' },
    @{ C = 'tls';           Codes = @(12175, 12157, 12057, 12045, 12038, 12037, 12044, 12169, 0x80090325L, 0x80090327L, 0x80090302L, 0x8009030EL)
       Rx = '(?i)secure channel|ssl|tls|certificate|trust relationship' },
    @{ C = 'connect';       Codes = @(12029, 12002, 12030, 12031, 12152, 10060, 10061, 10065, 10051, 10054, 1225)
       Rx = '(?i)connection (with the server could not be established|refused|timed out|was (forcibly )?(closed|reset|terminated))|unable to connect|could not connect|operation timed out' }
)
function Get-Class { param($Nums, [string]$Text)
    $codes = Expand-Codes $Nums
    foreach ($c in $script:Classes) { foreach ($n in $codes) { if ($c.Codes -contains $n) { return $c.C } } }
    if ($Text) { foreach ($c in $script:Classes) { if ($Text -match $c.Rx) { return $c.C } } }
    return ''
}

#==============================================================================
# Evidence store
#==============================================================================
# One problem signal. Same Key = same problem seen again: counted, first/last kept.
function Add-Item {
    param([string]$Env = '*', [string]$Stage = 'other', [int]$Sev = 2, [string]$Source, [string]$Text,
          $Time, [string]$Key, $Codes, [string]$Class, [string]$Detail, [int]$Count = 1)
    $Text = Hide-Secrets $Text
    if (-not $Key) { $Key = $Env + '|' + $Stage + '|' + $Source + '|' + (Get-Template $Text) }
    $Time = To-Date $Time
    $it = $script:ItemIdx[$Key]
    if ($it) {
        $it.Count += $Count
        if ($Sev -gt $it.Sev) { $it.Sev = $Sev }
        if ($Time) {
            if (-not $it.First -or $Time -lt $it.First) { $it.First = $Time }
            if (-not $it.Last -or $Time -ge $it.Last) { $it.Last = $Time; $it.Text = $Text; if ($Detail) { $it.Detail = Hide-Secrets $Detail } }
        }
        return
    }
    $nums = @(Expand-Codes (@($Codes) + @(Find-Codes $Text)))
    if (-not $Class) { $Class = Get-Class $nums $Text }
    $it = @{
        Env = $Env; Stage = $Stage; Sev = $Sev; Source = $Source; Text = $Text; Count = $Count
        First = $Time; Last = $Time; Codes = $nums; Class = $Class; Detail = (Hide-Secrets $Detail); Key = $Key; Recovered = $null
    }
    $script:ItemIdx[$Key] = $it
    $script:Items += $it
}
function Add-Change { param($Time, [string]$Env = '*', [string]$Kind, [string]$Text)
    $Time = To-Date $Time
    if (-not $Time) { return }
    $script:Changes += @{ Time = $Time; Env = $Env; Kind = $Kind; Text = (Hide-Secrets $Text) }
}
function Get-EnvOf { param([string]$Text, [string]$Default = '*')
    if (-not $Text) { return $Default }
    if ($Text -match $script:StageRx) { return 'stage' }
    if ($Text -match $script:OurRx) { return 'prod' }
    return $Default
}
function Format-ItemLine { param($It)
    $when = if ($It.First -and $It.Last -and $It.First -ne $It.Last) { '{0} .. {1}' -f (Fmt-Time $It.First), (Fmt-Time $It.Last) } else { Fmt-Time $It.Last }
    $cnt = if ($It.Count -gt 1) { ' x' + $It.Count } else { '' }
    return ('{0}{1} [{2}]: {3}' -f $It.Source, $cnt, $when, (Short $It.Text 300))
}

#==============================================================================
# 1. DEVICE
#==============================================================================
Write-Host ''
Write-Host ('PiFocus diagnose ' + $script:ScriptVersion + ' - collecting (this takes 1 to 3 minutes)') -ForegroundColor Cyan

Step 'Device and Windows' {
    $Dev.Computer = $env:COMPUTERNAME
    $Dev.UtcOffset = (Get-Date).ToString('zzz')
    try { $Dev.TimeZone = (Get-TimeZone).Id } catch {}
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $Dev.OS = '{0} {1} (build {2})' -f $os.Caption, $os.OSArchitecture, $os.BuildNumber
    $Dev.LastBoot = $os.LastBootUpTime
    try { $cs = Get-CimInstance Win32_ComputerSystem; $Dev.Model = ('{0} {1}' -f $cs.Manufacturer, $cs.Model).Trim(); $Dev.CsUser = $cs.UserName } catch {}
    $Dev.PSVersion = $PSVersionTable.PSVersion.ToString()
    $Dev.LangMode = $script:LangMode
    $w = @(& whoami.exe /user /fo csv /nh 2>$null)
    if ($w.Count -gt 0 -and $w[0] -match '^"([^"]*)","([^"]*)"') { $Dev.RunAs = $matches[1]; $Dev.RunAsSid = $matches[2] }
    $g = (& whoami.exe /groups /fo csv /nh 2>$null) -join "`n"
    $Dev.IsSystem = ($Dev.RunAsSid -eq 'S-1-5-18')
    $Dev.Elevated = $Dev.IsSystem -or ($g -match 'S-1-16-12288|S-1-16-16384')
    $Dev.OwnSession = (Get-Process -Id $PID).SessionId
    try { $c = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'"; $Dev.FreeGB = Round1 ($c.FreeSpace / 1GB) } catch {}
}

Step 'Signed-in users and sessions' {
    $Dev.Sessions = @()
    $Dev.ConsoleSession = $null
    if ($script:Native) {
        $cs = [long][PFDiag]::WTSGetActiveConsoleSessionId()
        if ($cs -ne 4294967295L) { $Dev.ConsoleSession = [int]$cs }
        foreach ($s in [PFDiag]::Sessions()) {
            $p = $s -split '\|'
            $Dev.Sessions += @{ Id = [int]$p[0]; User = $p[1]; Domain = $p[2]; State = $p[3]; Lock = $p[4] }
        }
    } else {
        foreach ($l in @(& quser.exe 2>$null | Select-Object -Skip 1)) {
            if ($l -match '^\s*>?(\S+)\s+(\S*)\s+(\d+)\s+(\S+)') {
                $Dev.Sessions += @{ Id = [int]$matches[3]; User = $matches[1]; Domain = ''; State = $matches[4]; Lock = 'unknown' }
                if ($matches[2] -eq 'console') { $Dev.ConsoleSession = [int]$matches[3] }
            }
        }
    }
    $con = @($Dev.Sessions | Where-Object { $_.Id -eq $Dev.ConsoleSession -and $_.User }) | Select-Object -First 1
    if ($con) {
        $Dev.ConsoleUser = if ($con.Domain) { $con.Domain + '\' + $con.User } else { $con.User }
        $Dev.ConsoleLock = $con.Lock
    }
    # SID of the person at the console: owner of explorer.exe in that session.
    try {
        $ex = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Where-Object { $_.SessionId -eq $Dev.ConsoleSession }) | Select-Object -First 1
        if ($ex) { $r = Invoke-CimMethod -InputObject $ex -MethodName GetOwnerSid; if ($r.Sid) { $Dev.ConsoleSid = $r.Sid } }
    } catch {}
    if ($script:Native -and $Dev.OwnSession -eq $Dev.ConsoleSession) {
        $ms = [PFDiag]::IdleMs()
        if ($ms -ge 0) { $Dev.IdleMin = Round1 ($ms / 60000) }
    }
}

Step 'User profiles' {
    $Dev.Profiles = @(Get-CimInstance Win32_UserProfile | Where-Object { -not $_.Special -and $_.LocalPath } | ForEach-Object {
        @{ Sid = $_.SID; Path = $_.LocalPath; Loaded = $_.Loaded; Status = [int]$_.Status; LastUse = $_.LastUseTime } })
    if ($Dev.ConsoleSid) {
        $p = @($Dev.Profiles | Where-Object { $_.Sid -eq $Dev.ConsoleSid }) | Select-Object -First 1
        if ($p) {
            $Dev.ConsoleProfile = $p.Path
            $Dev.TempProfile = (($p.Status -band 1) -ne 0) -or ($p.Path -match '\\TEMP(\.[^\\]+)?$')
            $Dev.CorruptProfile = (($p.Status -band 8) -ne 0)
        }
    }
}

Step 'Enrollment and device identity' {
    $ds = @(& dsregcmd.exe /status 2>$null)
    foreach ($k in 'AzureAdJoined', 'DomainJoined', 'WorkplaceJoined', 'TenantName', 'MdmUrl') {
        $m = $ds | Select-String ('^\s*' + $k + '\s*:\s*(.+)$') | Select-Object -First 1
        if ($m) { $Dev[$k] = $m.Matches[0].Groups[1].Value.Trim() }
    }
    try {
        foreach ($ek in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction Stop) {
            $p = Get-ItemProperty -LiteralPath $ek.PSPath -ErrorAction SilentlyContinue
            if ($p.ProviderID -eq 'MS DM Server' -and $p.DeviceClientId -and -not $Dev.IntuneDmId) { $Dev.IntuneDmId = [string]$p.DeviceClientId }
            $dm = Join-Path $ek.PSPath 'DMClient\MS DM Server'
            if (Test-Path -LiteralPath $dm) {
                $v = (Get-ItemProperty -LiteralPath $dm -Name EntDMID -ErrorAction SilentlyContinue).EntDMID
                if ($v -and -not $Dev.EntDmid) { $Dev.EntDmid = ([string]$v).ToUpper() }
            }
        }
    } catch {}
    try { $Dev.Serial = ([string](Get-CimInstance Win32_BIOS).SerialNumber).Trim() } catch {}
    $Dev.SerialPlaceholder = (-not $Dev.Serial) -or ($Dev.Serial -match '^(?i:default string|to be filled.*|none|n/?a|unknown|system serial number|0+|chassis serial number|not applicable|invalid)$')
    try { $Dev.MachineGuid = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid).MachineGuid } catch {}
    $Dev.ImePresent = Test-Path 'C:\ProgramData\Microsoft\IntuneManagementExtension\Logs'
}

Step 'Pending restart' {
    $pf = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    # Files Windows will replace or delete at the next restart. Update leftovers in
    # TEMP (the installer's old-install copies) are expected and not listed.
    $Dev.PendingOurFiles = @($pf | Where-Object { $_ -and $_ -match $script:OurRx } | ForEach-Object { $_ -replace '^\*?\d*\\\?\?\\', '' } |
                             Where-Object { $_ -notmatch '(?i)\\Temp\\|\\old-install\\' } | Select-Object -Unique)
    $Dev.RebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                       (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

#==============================================================================
# 2. PER ENVIRONMENT: install, service, files, processes, registry, IPC
#==============================================================================
function Test-ImportFound { param([string]$Dll, [string]$Dir)
    if ($Dll -match '^(?i)(api|ext)-ms-') { return $true }
    foreach ($d in @($Dir, (Join-Path $env:WINDIR 'System32'), $env:WINDIR)) {
        if ($d -and (Test-Path -LiteralPath (Join-Path $d $Dll))) { return $true }
    }
    return $false
}
function Get-FileFacts { param([string]$Path)
    $fi = Get-Item -LiteralPath $Path -ErrorAction Stop
    $o = @{ Name = $fi.Name; Dir = $fi.DirectoryName; Path = $fi.FullName; Size = $fi.Length; Written = $fi.LastWriteTime
                     Version = $fi.VersionInfo.FileVersion; Sha256 = ''; Sig = ''; Signer = ''; Timestamped = $false
                     Machine = ''; Imports = @(); Delay = @(); Missing = @(); Zone = '' }
    try { $o.Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } catch {}
    if (-not $o.Sha256) {   # Get-FileHash cannot run in Constrained Language; certutil can
        try {
            $hl = @(& certutil.exe -hashfile $Path SHA256 2>$null | Where-Object { $_ -match '^\s*([0-9a-fA-F]{2}\s?){32}\s*$' } | Select-Object -First 1)
            if ($hl.Count -gt 0) { $o.Sha256 = ([string]$hl[0] -replace '\s', '').ToUpper() }
        } catch {}
    }
    if ($fi.Extension -match '^\.(exe|dll)$') {
        try {
            $s = Get-AuthenticodeSignature -LiteralPath $Path
            $o.Sig = [string]$s.Status
            if ($s.SignerCertificate) { $o.Signer = ($s.SignerCertificate.Subject -replace '^CN="?([^",]+)"?.*$', '$1') }
            $o.Timestamped = [bool]$s.TimeStamperCertificate
        } catch { $o.Sig = 'unreadable' }
        if ($script:Native) {
            try {
                $pe = [PFDiag]::PeInfo($Path)
                $o.Machine = $pe[0]
                $o.Imports = @($pe[1] -split '\|' | Where-Object { $_ })
                $o.Delay = @($pe[2] -split '\|' | Where-Object { $_ })
                $o.Missing = @($o.Imports | Where-Object { -not (Test-ImportFound $_ $fi.DirectoryName) })
            } catch { $o.Machine = 'unreadable: ' + $_.Exception.Message }
        }
        try {
            if (-not (Get-Item -LiteralPath $Path -Stream * -ErrorAction SilentlyContinue | Where-Object { $_.Stream -eq 'Zone.Identifier' })) { throw 'no zone' }
            $z = Get-Content -LiteralPath $Path -Stream Zone.Identifier -ErrorAction SilentlyContinue
            $zid = ($z | Select-String 'ZoneId=(\d)').Matches
            if ($zid) { $o.Zone = 'ZoneId=' + $zid[0].Groups[1].Value }
        } catch {}
    }
    return $o
}

foreach ($e in $script:Envs) {
    $e.F = @{}
    $EF = $e.F
    Step ($e.Name + ': installation and service') {
        $EF.SvcKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $e.Service
        $EF.HasSvc = Test-Path -LiteralPath $EF.SvcKey
        $EF.AppInstalls = @()
        foreach ($p in $Dev.Profiles) {
            $exe = Join-Path $p.Path ('AppData\Local\Programs\' + $e.AppDirName + '\' + $e.AppExe)
            if (Test-Path -LiteralPath $exe) {
                $fi = Get-Item -LiteralPath $exe
                $EF.AppInstalls += @{ Profile = $p.Path; Sid = $p.Sid; Exe = $exe; Version = $fi.VersionInfo.FileVersion; Written = $fi.LastWriteTime }
            }
        }
        if ($EF.HasSvc) {
            $rk = Get-ItemProperty -LiteralPath $EF.SvcKey
            $EF.ImagePath = [string]$rk.ImagePath
            $EF.StartValue = $rk.Start
            $EF.Delayed = $rk.DelayedAutostart
            $EF.Account = $rk.ObjectName
            $EF.DependOn = @($rk.DependOnService)
            $ip = $EF.ImagePath -replace '(?i)%SystemRoot%', $env:SystemRoot -replace '(?i)%ProgramFiles%', $env:ProgramFiles
            if ($ip -match '^\s*"([^"]+)"') { $EF.SvcExe = $matches[1] } elseif ($ip -match '^\s*(\S+?\.exe)\b') { $EF.SvcExe = $matches[1] }
            $EF.SvcExeExists = [bool]($EF.SvcExe -and (Test-Path -LiteralPath $EF.SvcExe))
            $EF.HasServiceFlag = ($EF.ImagePath -match '--service')
            $w = Get-CimInstance Win32_Service -Filter ("Name='" + $e.Service + "'")
            if ($w) {
                $EF.State = [string]$w.State; $EF.SvcPid = [int]$w.ProcessId; $EF.ExitCode = [long]$w.ExitCode
                $EF.SpecificExit = [long]$w.ServiceSpecificExitCode; $EF.StartMode = [string]$w.StartMode; $EF.DisplayName = [string]$w.DisplayName
                if ($EF.SvcPid -gt 0) { try { $EF.SvcStarted = (Get-Process -Id $EF.SvcPid -ErrorAction Stop).StartTime } catch {} }
            }
            $EF.Sddl = ((& sc.exe sdshow $e.Service 2>$null) | Where-Object { $_ -match 'D:' }) -join ''
            $EF.Failure = ((& sc.exe qfailure $e.Service 2>$null) | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^\[SC\]' }) -join ' | '
            if ($EF.SvcExe -and $EF.SvcExe.ToLower().StartsWith($e.InstallDir.ToLower())) { $EF.Topology = 'install.ps1 (Intune or by hand) in ' + $e.InstallDir }
            elseif ($EF.SvcExe -match '(?i)\\Users\\([^\\]+)\\AppData\\Local\\Programs\\') { $EF.Topology = 'desktop app (installed by user ' + $matches[1] + ')' }
            else { $EF.Topology = 'other location: ' + $EF.SvcExe }
        }
        $EF.InstallExe = Join-Path $e.InstallDir 'WindowService.exe'
        $e.Installed = $EF.HasSvc -or (Test-Path -LiteralPath $EF.InstallExe) -or ($EF.AppInstalls.Count -gt 0) -or (Test-Path -LiteralPath (Join-Path $e.DataDir 'HelperService.exe'))
        $EF.Leftovers = @($e.InstallDir, $e.DataDir, $e.MonDir, ('HKLM:\' + $e.Hklm) | Where-Object { Test-Path -LiteralPath $_ })
    }
    if (-not $e.Installed) { continue }

    Step ($e.Name + ': files (versions, hashes, signatures, DLL imports)') {
        $dirs = @()
        if ($EF.SvcExe) { $dirs += (Split-Path -Parent $EF.SvcExe) }
        $dirs += $e.InstallDir, $e.DataDir
        foreach ($ai in $EF.AppInstalls) { $dirs += (Join-Path (Split-Path -Parent $ai.Exe) 'resources\binaries') }
        $dirs = @($dirs | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)
        $EF.FileDirs = $dirs
        $EF.Files = @()
        foreach ($d in $dirs) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(exe|dll)$' })) {
                try { $EF.Files += Get-FileFacts $f.FullName } catch { Add-Gap ('file ' + $f.FullName + ': ' + $_.Exception.Message) }
            }
        }
        $EF.WsFile = @($EF.Files | Where-Object { $EF.SvcExe -and $_.Path -eq $EF.SvcExe }) | Select-Object -First 1
        $EF.HelperPath = Join-Path $e.DataDir 'HelperService.exe'
        $EF.HsFile = @($EF.Files | Where-Object { $_.Path -eq $EF.HelperPath }) | Select-Object -First 1
        # Version records the installers write.
        $EF.VersionFiles = @()
        foreach ($vf in @((Join-Path $e.InstallDir 'version.txt'), (Join-Path $e.DataDir 'service-installed-version.txt'), (Join-Path $e.DataDir 'helper-installed-version.txt')) + @($dirs | ForEach-Object { Join-Path $_ 'version.txt' })) {
            if ((Test-Path -LiteralPath $vf) -and -not ($EF.VersionFiles | Where-Object { $_.Path -eq $vf })) {
                $EF.VersionFiles += @{ Path = $vf; Value = ((Get-Content -LiteralPath $vf -Raw -ErrorAction SilentlyContinue) -replace '\s+', ' ').Trim(); Written = (Get-Item -LiteralPath $vf).LastWriteTime }
            }
        }
        # Build manifest (service-build.json): the sha256 of each binary in the SAME folder.
        $EF.ManifestCheck = @()
        foreach ($d in $dirs) {
            $mp = Join-Path $d 'service-build.json'
            if (-not (Test-Path -LiteralPath $mp)) { continue }
            try {
                $man = Get-Content -LiteralPath $mp -Raw | ConvertFrom-Json
                foreach ($prop in $man.files.PSObject.Properties) {
                    $want = [string]$prop.Value.sha256
                    $cand = Join-Path $d $prop.Name
                    $have = @($EF.Files | Where-Object { $_.Path -eq $cand }) | Select-Object -First 1
                    if ($have -and $want -and $have.Sha256) { $EF.ManifestCheck += @{ File = $cand; Manifest = $mp; Version = $man.serviceVersion; Match = ($have.Sha256 -ieq $want) } }
                }
            } catch { Add-Gap ('manifest ' + $mp + ': ' + $_.Exception.Message) }
        }
        # The service starts the helper (and its DLLs) from the data folder: they must be
        # the same build as the files next to the running service.
        $EF.Skew = @()
        if ($EF.SvcExe) {
            $svcDir = Split-Path -Parent $EF.SvcExe
            if ($svcDir -ne $e.DataDir) {
                foreach ($hf in @($EF.Files | Where-Object { $_.Dir -eq $e.DataDir -and $_.Name -ne 'WindowService.exe' })) {
                    $twin = @($EF.Files | Where-Object { $_.Dir -eq $svcDir -and $_.Name -eq $hf.Name }) | Select-Object -First 1
                    if ($twin -and $twin.Sha256 -and $hf.Sha256 -and $twin.Sha256 -ne $hf.Sha256) { $EF.Skew += ('{0}: {1} in {2} but {3} next to the service' -f $hf.Name, $hf.Version, $e.DataDir, $twin.Version) }
                }
            }
            # Other copies of the agent that the service does not use (an older install type).
            $EF.Unused = @($EF.Files | Where-Object { $_.Name -eq 'WindowService.exe' -and $_.Dir -ne $svcDir -and $_.Dir -ne $e.DataDir } | ForEach-Object { '{0} ({1}, written {2})' -f $_.Dir, $_.Version, (Fmt-Time $_.Written) })
        }
        # Every signer we see on any PiFocus file (for a policy rule).
        $EF.Signers = @($EF.Files | Where-Object { $_.Sig -eq 'Valid' -and $_.Signer } | ForEach-Object { $_.Signer } | Select-Object -Unique)
    }

    Step ($e.Name + ': registry') {
        $EF.Hklm = @{}
        $k = 'HKLM:\' + $e.Hklm
        if (Test-Path -LiteralPath $k) {
            $p = Get-ItemProperty -LiteralPath $k
            foreach ($pr in $p.PSObject.Properties) { if ($pr.Name -notmatch '^PS') { $EF.Hklm[$pr.Name] = $pr.Value } }
        }
        $EF.UserKeys = @()
        foreach ($pr in $Dev.Profiles) {
            $root = 'Registry::HKEY_USERS\' + $pr.Sid + '\' + $e.Hkcu
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($key in @(Get-Item -LiteralPath $root) + @(Get-ChildItem -LiteralPath $root -Recurse -ErrorAction SilentlyContinue)) {
                # Get-ItemProperty, not $key.GetValue(): method calls on registry keys
                # are refused in Constrained Language.
                $props = $null
                try { $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop } catch {}
                foreach ($vn in $key.Property) {
                    $v = $null
                    if ($props) { $v = $props.$vn }
                    $kind = if ($v -is [byte[]]) { 'binary' } elseif ($v -is [int] -or $v -is [long]) { 'number' } else { 'text' }
                    $len = if ($v -is [byte[]]) { $v.Length } else { ([string]$v).Length }
                    $rec = @{ Sid = $pr.Sid; Profile = $pr.Path; Key = ($key.Name -replace '^HKEY_USERS\\[^\\]+\\', 'HKU\<user>\'); Name = $vn; Kind = $kind; Length = $len; Value = $null; Raw = $null }
                    if ($vn -match '(?i)apikey|token|secret|key$') { $rec.Raw = $v } else { $rec.Value = $v }
                    $EF.UserKeys += $rec
                }
            }
        }
        $EF.Ifeo = @()
        foreach ($x in 'WindowService.exe', 'HelperService.exe') {
            $ik = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\' + $x
            if (Test-Path -LiteralPath $ik) {
                $p = Get-ItemProperty -LiteralPath $ik
                $vals = @($p.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object { $_.Name + '=' + $_.Value })
                if ($vals.Count -gt 0) { $EF.Ifeo += ($x + ': ' + ($vals -join ', ')) }
            }
        }
    }

    Step ($e.Name + ': live state (pipe, events)') {
        if (-not $script:Native) { return }
        $r = [PFDiag]::Pipe($e.Pipe, '{"type":"GET_TRACKING_STATE"}', 4000)
        $EF.PipeRaw = $r
        if ($r.StartsWith('OK|')) {
            $EF.PipeOk = $true
            try {
                $j = $r.Substring(3) | ConvertFrom-Json
                $EF.PipeEnabled = $j.enabled
                if ($j.changedAt -and [long]$j.changedAt -gt 0) { $EF.PipeChangedAt = ([datetime]'1970-01-01Z').AddSeconds([long]$j.changedAt) }
            } catch {}
        } else { $EF.PipeOk = $false; $EF.PipeError = $r.Substring(4) }
        $EF.PauseEvent = [PFDiag]::EventState($e.PauseEvent)
        $EF.ModeEvent = [PFDiag]::EventState($e.ModeEvent)
        $EF.HelperMutex = [PFDiag]::MutexExists($e.HelperMutex)
    }
}
$script:Installed = @($script:Envs | Where-Object { $_.Installed })

Step 'Processes' {
    $Dev.Procs = @()
    $all = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -in @('WindowService.exe', 'HelperService.exe') -or $_.Name -like 'piFocus Business*' })
    foreach ($p in $all) {
        $owner = ''
        try { $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner; if ($o.User) { $owner = $o.Domain + '\' + $o.User } } catch {}
        $envName = ''
        foreach ($e in $script:Envs) {
            $roots = @($e.DataDir, $e.InstallDir)
            if ($e.F.SvcExe) { $roots += (Split-Path -Parent $e.F.SvcExe) }
            foreach ($ai in @($e.F.AppInstalls)) { $roots += (Split-Path -Parent $ai.Exe) }
            foreach ($r in $roots) { if ($r -and $p.ExecutablePath -and $p.ExecutablePath.ToLower().StartsWith($r.ToLower())) { $envName = $e.Name } }
        }
        $Dev.Procs += @{ Name = $p.Name; Pid = [int]$p.ProcessId; Parent = [int]$p.ParentProcessId; Session = [int]$p.SessionId
                                       Path = $p.ExecutablePath; Started = $p.CreationDate; Owner = $owner; Env = $envName }
    }
}

#==============================================================================
# 3. LOGS: agent (NDJSON), install / remediation, desktop app, Intune
#==============================================================================
function Get-StageFor { param([string]$Svc, [string]$Cat, [string]$Endpoint)
    if ($Endpoint) {
        if ($Endpoint -match '(?i)machine-key') { return 'key' }
        if ($Endpoint -match '(?i)agent/state') { return 'control' }
        if ($Endpoint -match '(?i)ingest|device-status|device-version') { return 'upload' }
    }
    $c = ([string]$Cat).ToLower()
    if ($c -match '^sentry\.(.+)$') { $c = $matches[1] }
    if ($c -match 'helper')                                            { return 'helper' }
    if ($c -match '^(token|serial|machine|devicekey|key)|token|devicetoken') { return 'key' }
    if ($c -match '^(state|websocket|socket|pipe|control|push|agentstate)|websocket') { return 'control' }
    if ($c -match '^(api|activities|upload|ingest)|uploader')          { return 'upload' }
    if ($c -match '^(crash|watchdog|lifecycle|startup|service)')       { if ($Svc -eq 'HelperService') { return 'helper' } return 'service' }
    if ($c -match '^(tracking|pause|mode)')                            { return 'tracking' }
    if ($c -match '^(session|dedupe|capture|idle|lock|input|appusage|report|daily|window|browser|email)|tracker') { return 'capture' }
    if ($Svc -eq 'HelperService') { return 'helper' }
    return 'service'
}
function Get-ApiPath { param([string]$Endpoint)
    $p = ($Endpoint -split '\?')[0]
    $p = $p -replace ('^' + [regex]::Escape($script:ApiPrefix)), ''
    $segs = @($p -split '/' | ForEach-Object { if ($_ -match '\d' -and $_.Length -ge 6) { '{id}' } else { $_ } })
    return ($segs -join '/')
}
function Get-ServerMessage { param([string]$Body)
    if (-not $Body) { return '' }
    $j = ConvertFrom-JsonText $Body
    if ($j) {
        $parts = @()
        foreach ($k in 'code', 'message', 'error') { $v = $j.$k; if ($v -and -not ($v -is [bool]) -and -not ($v -is [System.Collections.IDictionary])) { $parts += [string]$v } }
        if ($j.data -and ($j.data -is [System.Collections.IDictionary] -or $j.data -is [pscustomobject])) { foreach ($k in 'code', 'message') { $v = $j.data.$k; if ($v) { $parts += [string]$v } } }
        if ($parts.Count -gt 0) { return Short (Hide-Secrets (($parts | Select-Object -Unique) -join ' - ')) 200 }
    }
    return Short (Hide-Secrets $Body) 160
}
function Get-DataText { param($Data)
    if ($null -eq $Data) { return '' }
    $pairs = @()
    $keys = if ($Data -is [System.Collections.IDictionary]) { @($Data.Keys) } else { @($Data.PSObject.Properties | ForEach-Object { $_.Name }) }
    foreach ($k in $keys) {
        if ($k -match '(?i)requestBody|responseBody|token|key|secret|password|title|url|window') { continue }
        $v = $Data.$k
        if ($v -is [System.Collections.IDictionary] -or $v -is [array]) { continue }
        $pairs += ($k + '=' + (Short ([string]$v) 80))
    }
    return ($pairs -join '; ')
}

foreach ($e in $script:Installed) {
    $EF = $e.F
    Step ($e.Name + ': agent logs (' + $e.MonDir + '\debugLogs)') {
        $dir = Join-Path $e.MonDir 'debugLogs'
        $EF.LogDir = $dir
        $EF.Log = @{}
        foreach ($svc in 'WindowService', 'HelperService') {
            $EF.Log[$svc] = @{ First = $null; Last = $null; Lines = 0; Starts = @(); Versions = @{}; Files = 0; Bytes = 0 }
        }
        $EF.Http = @{}        # "METHOD path status" -> stats
        $EF.Ingest = New-List # (time, status, version) for every activities POST
        $EF.StateCalls = New-List
        $EF.LastOkByPath = @{}    # path -> last 2xx (a later success means an earlier failure recovered)
        $EF.LastInfoByCat = @{}   # "service|category" -> last normal line
        $lastApplied = ''
        $EF.Identity = $null
        if (-not (Test-Path -LiteralPath $dir)) { return }
        $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $script:Since } | Sort-Object Name)
        foreach ($file in $files) {
            $svc = if ($file.Name -match 'HelperService') { 'HelperService' } elseif ($file.Name -match 'WindowService') { 'WindowService' } else { 'other' }
            if (-not $EF.Log.ContainsKey($svc)) { $EF.Log[$svc] = @{ First = $null; Last = $null; Lines = 0; Starts = @(); Versions = @{}; Files = 0; Bytes = 0 } }
            $LogInfo = $EF.Log[$svc]
            $LogInfo.Files++; $LogInfo.Bytes += $file.Length
            $lastPid = $null
            foreach ($line in (Read-Lines $file.FullName)) {
                if ($line.Length -lt 20) { continue }
                $o = ConvertFrom-JsonText $line
                if (-not $o) { continue }
                $t = To-Date $o.ts
                if (-not $t -or $t -lt $script:Since) { continue }
                $LogInfo.Lines++
                if (-not $LogInfo.First -or $t -lt $LogInfo.First) { $LogInfo.First = $t }
                if (-not $LogInfo.Last -or $t -gt $LogInfo.Last) { $LogInfo.Last = $t }
                $ver = [string]$o.version
                if ($ver -and -not $LogInfo.Versions.ContainsKey($ver)) { $LogInfo.Versions[$ver] = $t; Add-Change $t $e.Name 'version' ($svc + ' ' + $ver + ' first seen in its log') }
                $pidv = [string]$o.pid
                if ($pidv -and $pidv -ne $lastPid) {
                    if ($lastPid) { $LogInfo.Starts += @{ Time = $t; Pid = $pidv; Version = $ver } }
                    elseif ($LogInfo.Starts.Count -eq 0 -or $LogInfo.Starts[-1].Pid -ne $pidv) { $LogInfo.Starts += @{ Time = $t; Pid = $pidv; Version = $ver } }
                    $lastPid = $pidv
                }
                $lvl = ([string]$o.level).ToUpper()
                $cat = [string]$o.category
                $msg = [string]$o.message
                $ep = [string]$o.endpoint
                $sc = $o.statusCode
                if ($cat -eq 'serial.result' -and $o.data) { $EF.Identity = @{ Time = $t; Source = [string]$o.data.source } }
                # HTTP calls and transport failures
                if ($ep -or $cat -eq 'api.transport_fail') {
                    $meth = [string]$o.method
                    if (-not $meth -and $msg -match '^(GET|POST|PATCH|PUT|DELETE)\s') { $meth = $matches[1] }
                    $path = if ($ep) { Get-ApiPath $ep } elseif ($msg -match '(?i)(activities|device-status|device-version|machine-key|agent/state)') { $matches[1] } else { '?' }
                    $status = if ($null -ne $sc -and [string]$sc -ne '') { [int]$sc } else { 0 }
                    $code = $null
                    if ($o.data) { foreach ($ck in 'win32', 'lastError', 'gle', 'error', 'err') { $cv = $o.data.$ck; if ($cv -and (ConvertTo-Code $cv)) { $code = ConvertTo-Code $cv; break } } }
                    $hk = '{0} {1} {2}' -f $meth, $path, $(if ($status) { $status } else { 'no answer' })
                    $h = $EF.Http[$hk]
                    if (-not $h) { $h = @{ Method = $meth; Path = $path; Status = $status; Count = 0; First = $t; Last = $t; Msg = ''; Code = $code }; $EF.Http[$hk] = $h }
                    $h.Count++; if ($t -lt $h.First) { $h.First = $t }; if ($t -ge $h.Last) { $h.Last = $t }
                    if ($status -ge 400 -and $o.responseBody) { $h.Msg = Get-ServerMessage ([string]$o.responseBody) }
                    if ($code) { $h.Code = $code }
                    if ($status -ge 200 -and $status -lt 300) { $EF.LastOkByPath[$path] = $t }
                    if ($path -match 'ingest') { $EF.Ingest += @{ Time = $t; Status = $status; Version = $ver; Code = $code } }
                    if ($path -match 'agent/state') { $EF.StateCalls += @{ Time = $t; Status = $status; Body = $(if ($status -ne 200) { Get-ServerMessage ([string]$o.responseBody) } else { '' }) } }
                    if ($status -ge 400 -or $status -eq 0) {
                        $txt = if ($status) { 'HTTP {0} on {1} {2}' -f $status, $meth, $path } else { 'no answer from the backend on {0} {1}' -f $meth, $path }
                        if ($h.Msg -and $status) { $txt += ' - server said: ' + $h.Msg }
                        $codes = @(); if ($code) { $codes += $code; $txt += ' - ' + (Get-CodeText $code) }
                        $cls = if ($status -eq 401) { 'http-401' } elseif ($status -eq 403) { 'http-403' } elseif ($status -eq 404) { 'http-404' } elseif ($status -eq 429) { 'http-429' } elseif ($status -ge 500) { 'http-5xx' } elseif ($status -ge 400) { 'http-4xx' } else { '' }
                        Add-Item -Env $e.Name -Stage (Get-StageFor $svc $cat $ep) -Sev 3 -Source ($svc + ' log') -Text $txt -Time $t -Codes $codes -Class $cls -Key ('{0}|http|{1}|{2}|{3}' -f $e.Name, $path, $status, $code)
                    }
                    continue
                }
                if ($lvl -in @('ERROR', 'WARN', 'WARNING', 'CRASH', 'FATAL')) {
                    $sev = if ($lvl -eq 'WARN' -or $lvl -eq 'WARNING') { 2 } else { 3 }
                    $dt = Get-DataText $o.data
                    $codes = @()
                    if ($o.data) { foreach ($ck in 'win32', 'lastError', 'gle', 'error', 'err', 'code', 'exitCode', 'hr', 'status', 'exceptionCode') { $cv = $o.data.$ck; $cn = ConvertTo-Code $cv; if ($cn -and $cn -ne 0) { $codes += $cn } } }
                    $txt = '[' + $cat + '] ' + $msg
                    if ($codes.Count -gt 0) { $txt += ' - ' + ((@($codes | Select-Object -Unique) | ForEach-Object { Get-CodeText $_ }) -join '; ') }
                    # A pipe that "cannot be found" means the service was not running (or
                    # restarting) at that moment, not a missing file.
                    $cls = ''
                    if (($cat + ' ' + $msg) -match '(?i)pipe|ipc' -and (@($codes) | Where-Object { $_ -in @(2, 109, 231, 232, 233, 535) })) { $cls = 'pipe-down' }
                    Add-Item -Env $e.Name -Stage (Get-StageFor $svc $cat '') -Sev $sev -Source ($svc + ' log') -Text $txt -Time $t -Codes $codes -Class $cls -Detail $dt -Key ($e.Name + '|' + $svc + '|' + $lvl + '|' + $cat + '|' + (Get-Template $msg))
                } elseif ($cat) {
                    $EF.LastInfoByCat[$svc + '|' + $cat] = $t
                }
                # Things that change the agent's behaviour, for the timeline.
                if ($cat -eq 'state.apply') {
                    # only when the tracking state or mode really changes
                    if ($o.data -and $o.data.tracking) {
                        $now = 'tracking ' + $o.data.tracking + $(if ($o.data.mode) { ', mode ' + $o.data.mode } else { '' })
                        if ($now -ne $lastApplied) { if ($lastApplied) { Add-Change $t $e.Name 'agent' ($svc + ': backend state applied: ' + $now + ' (was ' + $lastApplied + ')') }; $lastApplied = $now }
                    }
                } elseif ($cat -match '^(token\.replace|state\.rekey|tracking|watchdog\.stall|crash)' -or ($cat -eq 'helper.launch' -and $lvl -ne 'INFO')) {
                    Add-Change $t $e.Name 'agent' ($svc + ': [' + $cat + '] ' + (Short $msg 160))
                }
            }
        }
        foreach ($svc in @($EF.Log.Keys)) {
            $LogInfo = $EF.Log[$svc]
            if ($LogInfo.Starts.Count -gt 1) { foreach ($s in $LogInfo.Starts | Select-Object -Skip 1) { Add-Change $s.Time $e.Name 'restart' ($svc + ' started (pid ' + $s.Pid + ')') } }
        }
        # Problems that cleared up by themselves: the same call succeeded later, or the
        # same component logged normally again later.
        $okTimes = { param($pat) foreach ($k in @($EF.LastOkByPath.Keys)) { if ($k -match $pat) { $EF.LastOkByPath[$k] } } }
        # What "this part works again" looks like, per stage of the data path.
        $health = @{
            upload  = Get-Latest @(& $okTimes 'ingest|device-status')
            control = Get-Latest (@(& $okTimes 'agent/state') + @($EF.LastInfoByCat['WindowService|websocket']))
            key     = Get-Latest @(& $okTimes '^(?!.*machine-key)')
        }
        foreach ($it in @($script:Items | Where-Object { $_.Env -eq $e.Name -and $_.Last })) {
            $kp = $it.Key -split '\|'
            $cands = @($health[$it.Stage])
            if ($it.Class -eq 'pipe-down') { $cands += @($health['control']) }
            if ($kp.Count -ge 3 -and $kp[1] -eq 'http') {
                $cands += @(& $okTimes ('(^|/)' + [regex]::Escape($kp[2].TrimStart('/')) + '$'))
            } elseif ($kp.Count -ge 4 -and $kp[1] -match 'Service$') {
                $cands += @($EF.LastInfoByCat[$kp[1] + '|' + $kp[3]])
            }
            $ok = Get-Latest $cands
            if ($ok -and $ok -gt $it.Last) { $it.Recovered = $ok }
        }
    }

    Step ($e.Name + ': daily reports (' + $e.MonDir + '\daily_reports)') {
        $rd = Join-Path $e.MonDir 'daily_reports'
        $EF.Reports = @(Get-ChildItem -LiteralPath $rd -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $script:Since } | Sort-Object Name)
        if ($EF.Reports.Count -gt 0) { $EF.LastReportWrite = ($EF.Reports | Sort-Object LastWriteTime | Select-Object -Last 1).LastWriteTime }
        $today = Join-Path $rd ((Get-Date).ToString('yyyy-MM-dd') + '.json')
        if (Test-Path -LiteralPath $today) {
            try {
                $j = ConvertFrom-JsonText (Read-Text $today)
                $act = 0; $idle = 0; $real = 0; $none = 0
                if ($j.metrics) { if ($j.metrics.totalActiveSeconds) { $act = [int]$j.metrics.totalActiveSeconds }; if ($j.metrics.totalIdleSeconds) { $idle = [int]$j.metrics.totalIdleSeconds } }
                foreach ($a in @($j.applications)) { $s = 0; if ($a.totalSeconds) { $s = [int]$a.totalSeconds }; if ([string]$a.name -eq 'None') { $none += $s } else { $real += $s } }
                $EF.Today = @{ Active = $act; Idle = $idle; RealApps = $real; NoneApp = $none; Written = (Get-Item -LiteralPath $today).LastWriteTime }
            } catch { Add-Gap ($e.Name + ' daily report today: ' + $_.Exception.Message) }
        }
        $have = @{}; foreach ($r in $EF.Reports) { $have[$r.BaseName] = $true }
        $EF.MissingDays = @()
        for ($i = 1; $i -le (Min2 $Days 14); $i++) {
            $d = (Get-Date).AddDays(-$i)
            if ($d.DayOfWeek -in @('Saturday', 'Sunday')) { continue }
            if (-not $have.ContainsKey($d.ToString('yyyy-MM-dd'))) { $EF.MissingDays += $d.ToString('yyyy-MM-dd ddd') }
        }
    }

    Step ($e.Name + ': install and remediation logs') {
        $EF.InstallRuns = @()
        $EF.MaintLogs = @()
        $ld = Join-Path $e.DataDir 'Logs'
        foreach ($lf in @(Get-ChildItem -LiteralPath $ld -Filter '*.log' -File -ErrorAction SilentlyContinue)) {
            $EF.MaintLogs += $lf.FullName
            $lines = @(Get-Content -LiteralPath $lf.FullName -ErrorAction SilentlyContinue)
            for ($n = 0; $n -lt $lines.Count; $n++) {
                $ln = $lines[$n]
                if ($ln -notmatch '^(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})\S*\s+\[?([A-Za-z]+)\]?:?\s+(.*)$') { continue }
                $t = To-Date $matches[1]; $lvl = $matches[2].ToUpper(); $msg = $matches[3]
                if ($msg -match '^Target Version:\s*(\S+)') {
                    $ok = $false
                    for ($m = $n + 1; $m -lt (Min2 ($n + 60) $lines.Count); $m++) { if ($lines[$m] -match 'Installed Successfully') { $ok = $true; break }; if ($lines[$m] -match 'Target Version:') { break } }
                    $EF.InstallRuns += @{ Time = $t; Version = $matches[1]; Ok = $ok; Log = $lf.Name }
                    continue
                }
                if (-not $t -or $t -lt $script:Since) { continue }
                if ($lvl -match '^(ERROR|WARN|WARNING|FAIL|FAILED)$') {
                    Add-Item -Env $e.Name -Stage 'install' -Sev $(if ($lvl -match 'ERROR|FAIL') { 3 } else { 2 }) -Source $lf.Name -Text $msg -Time $t
                }
                if ($lf.Name -match '(?i)remediat' -and $msg -match '(?i)restart|reinstall|repair|remediat|started') { Add-Change $t $e.Name 'remediation' ($lf.Name + ': ' + (Short $msg 160)) }
            }
        }
        foreach ($r in $EF.InstallRuns) {
            if ($r.Time -ge $script:Since.AddDays(-60)) { Add-Change $r.Time $e.Name 'install' ('install.ps1 installed ' + $r.Version + $(if ($r.Ok) { '' } else { ' (the run did NOT finish)' })) }
        }
        # File write times are install times too (desktop app, hand copies).
        foreach ($f in @($EF.WsFile, $EF.HsFile) | Where-Object { $_ }) { Add-Change $f.Written $e.Name 'install' ($f.Name + ' ' + $f.Version + ' written to ' + $f.Dir + ' (' + $f.Sig + ')') }
        foreach ($ai in $EF.AppInstalls) { Add-Change $ai.Written $e.Name 'install' ('desktop app ' + $ai.Version + ' written (' + $ai.Profile + ')') }
    }

    Step ($e.Name + ': desktop app logs') {
        $EF.AppLogs = @()
        foreach ($p in $Dev.Profiles) {
            $ud = Join-Path $p.Path ('AppData\Roaming\' + $e.AppDirName)
            foreach ($lf in @(Get-ChildItem -LiteralPath $ud -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $script:Since })) {
                $EF.AppLogs += $lf.FullName
                foreach ($ln in (Read-Lines $lf.FullName)) {
                    if ($ln -notmatch '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})[^\]]*\]\s*\[(error|warn|warning)\]\s*(.*)$') { continue }
                    $t = To-Date $matches[1]
                    if (-not $t -or $t -lt $script:Since) { continue }
                    $msg = $matches[3]
                    $stage = if ($msg -match '(?i)service|install|helper|elevat|uac|sudo|binar|freshness|sc\.exe') { 'install' } elseif ($msg -match '(?i)pause|resume|tracking') { 'tracking' } elseif ($msg -match '(?i)token|auth|login|401|device ?key|serial') { 'key' } else { 'app' }
                    Add-Item -Env $e.Name -Stage $stage -Sev $(if ($matches[2] -eq 'error') { 3 } else { 2 }) -Source ('desktop app log (' + (Split-Path $p.Path -Leaf) + ')') -Text $msg -Time $t
                }
            }
            foreach ($cd in 'Crashpad\reports', 'Crashpad\completed', 'Crash Reports\reports') {
                $dumps = @(Get-ChildItem -LiteralPath (Join-Path $ud $cd) -Filter '*.dmp' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $script:Since })
                foreach ($dm in $dumps) { Add-Item -Env $e.Name -Stage 'app' -Sev 2 -Source 'desktop app crash dump' -Text ('the desktop app crashed (' + $dm.Name + ')') -Time $dm.LastWriteTime -Key ($e.Name + '|appcrash') }
            }
        }
        # Service-install batch logs the desktop app writes to the user's TEMP.
        foreach ($p in $Dev.Profiles) {
            foreach ($bl in @(Get-ChildItem -LiteralPath (Join-Path $p.Path 'AppData\Local\Temp') -Filter 'pifocus_*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $script:Since })) {
                $EF.AppLogs += $bl.FullName
                foreach ($ln in @(Get-Content -LiteralPath $bl.FullName -ErrorAction SilentlyContinue | Where-Object { $_ -match '(?i)fail|error|denied|cannot|not found' })) {
                    Add-Item -Env (Get-EnvOf $ln $e.Name) -Stage 'install' -Sev 3 -Source ('service install batch log ' + $bl.Name) -Text $ln -Time $bl.LastWriteTime
                }
            }
        }
    }
}

Step 'Intune Management Extension logs' {
    $Dev.Ime = @()
    $dir = 'C:\ProgramData\Microsoft\IntuneManagementExtension\Logs'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $script:Since.AddDays(-7) })
    if ($files.Count -eq 0) { return }
    $hits = @(Select-String -LiteralPath ($files | ForEach-Object { $_.FullName }) -Pattern 'pifocus' -SimpleMatch -ErrorAction SilentlyContinue)
    $ids = @($hits | ForEach-Object { [regex]::Matches($_.Line, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value.ToLower() } } | Group-Object | Sort-Object Count -Descending | Select-Object -First 6 | ForEach-Object { $_.Name })
    $pat = 'pifocus'
    if ($ids.Count -gt 0) { $pat = '(?i)pifocus|' + ($ids -join '|') } else { $pat = '(?i)pifocus' }
    $rel = @(Select-String -LiteralPath ($files | ForEach-Object { $_.FullName }) -Pattern $pat -ErrorAction SilentlyContinue)
    foreach ($h in $rel) {
        $l = $h.Line
        $msg = $l; $t = $null
        if ($l -match '<!\[LOG\[(.*)\]LOG\]!>.*time="(\d{1,2}:\d{2}:\d{2})[^"]*"\s+date="(\d{1,2})-(\d{1,2})-(\d{4})"') {
            $msg = $matches[1]
            try { $t = Get-Date -Year ([int]$matches[5]) -Month ([int]$matches[3]) -Day ([int]$matches[4]) -Hour ([int]($matches[2] -split ':')[0]) -Minute ([int]($matches[2] -split ':')[1]) -Second ([int]($matches[2] -split ':')[2]) } catch {}
        }
        if ($msg -notmatch '(?i)exit ?code|error|fail|detect|enforcement|install|success|applicab|download|hash|timeout|result|status|0x[0-9a-f]{8}') { continue }
        $Dev.Ime += @{ Time = $t; File = $h.Filename; Text = (Hide-Secrets (Short $msg 300)) }
    }
    $Dev.Ime = @($Dev.Ime | Sort-Object { $_.Time })
    foreach ($x in $Dev.Ime) {
        if ($x.Text -match '(?i)\b(error|fail(ed|ure)?)\b|exit ?code[^0-9]*[1-9]|0x8[0-9a-f]{7}') {
            Add-Item -Env (Get-EnvOf $x.Text '*') -Stage 'install' -Sev 2 -Source ('Intune (' + $x.File + ')') -Text $x.Text -Time $x.Time
        }
        if ($x.Text -match '(?i)install(ed|ation)? (completed|succeeded|success)|detected app|exit ?code') { Add-Change $x.Time (Get-EnvOf $x.Text '*') 'intune' ('Intune: ' + (Short $x.Text 160)) }
    }
}

#==============================================================================
# 4. WINDOWS EVENT LOGS: every entry that names PiFocus, plus device changes
#==============================================================================
Step ('Windows event logs: every PiFocus mention, last ' + $Days + ' days') {
    $Dev.EventLogsRead = 0
    $Dev.EventsMatched = 0
    $full = @('System', 'Application', 'Microsoft-Windows-CodeIntegrity/Operational', 'Microsoft-Windows-AppLocker/EXE and DLL',
              'Microsoft-Windows-AppLocker/MSI and Script', 'Microsoft-Windows-Windows Defender/Operational', 'Microsoft-Windows-SmartScreen/Debug',
              'Microsoft-Windows-Security-Mitigations/KernelMode', 'Microsoft-Windows-Security-Mitigations/UserMode')
    # PowerShell's own logs record script text (this script, install.ps1), not what the agent did: skipped.
    $logs = @(Get-WinEvent -ListLog * -ErrorAction SilentlyContinue | Where-Object { $_.IsEnabled -and $_.RecordCount -gt 0 -and $_.LastWriteTime -and $_.LastWriteTime -ge $script:Since -and $_.LogName -notmatch '(?i)powershell' })
    foreach ($lg in $logs) {
        $isFull = $full -contains $lg.LogName
        $flt = @{ LogName = $lg.LogName; StartTime = $script:Since }
        if (-not $isFull) { $flt.Level = @(1, 2, 3) }
        $evs = @()
        try { $evs = @(Get-WinEvent -FilterHashtable $flt -MaxEvents 40000 -ErrorAction Stop) } catch { continue }
        $Dev.EventLogsRead++
        foreach ($ev in $evs) {
            $props = ''
            try { $props = (@($ev.Properties | ForEach-Object { [string]$_.Value }) -join ' | ') } catch {}
            if ($props -notmatch $script:OurRx) { continue }
            # The desktop app is Chromium-based: its sandboxed child processes are kept
            # away from win32k by design, which Windows logs as a "block". Not a fault.
            if ($lg.LogName -match 'Security-Mitigations' -and $props -match '(?i)piFocus Business') { continue }
            if ($ev.ProviderName -eq 'Service Control Manager' -and $ev.Id -eq 7036) {
                # running/stopped notices: kept for the timeline only
                Add-Change $ev.TimeCreated (Get-EnvOf $props) 'service-state' ('service state: ' + (Short $ev.Message 140))
                continue
            }
            $Dev.EventsMatched++
            $msg = ''
            try { $msg = [string]$ev.Message } catch {}
            if (-not $msg) { $msg = $props }
            $first = (@($msg -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 3) -join ' '
            $codes = @(Find-Codes ($msg + ' ' + $props))
            if ($ev.ProviderName -eq 'Service Control Manager' -and $ev.Properties.Count -ge 2) { $c2 = ConvertTo-Code ([string]$ev.Properties[1].Value); if ($c2) { $codes += $c2 } }
            $envName = Get-EnvOf $props
            $stage = 'other'
            if ($lg.LogName -match 'CodeIntegrity|AppLocker|Defender|SmartScreen|Security-Mitigations') { $stage = 'allowed' }
            elseif ($ev.ProviderName -eq 'Service Control Manager') { $stage = 'service'; if ($ev.Id -in @(7045, 7040)) { Add-Change $ev.TimeCreated $envName 'install' ('service config: ' + (Short $first 160)) } }
            elseif ($props -match '(?i)helperservice') { $stage = 'helper' }
            elseif ($props -match '(?i)windowservice') { $stage = 'service' }
            elseif ($ev.ProviderName -match '(?i)installer') { $stage = 'install'; Add-Change $ev.TimeCreated $envName 'install' ('Windows Installer: ' + (Short $first 160)) }
            $sev = switch ([int]$ev.Level) { 1 { 3 } 2 { 3 } 3 { 2 } default { 1 } }
            $cls = Get-Class $codes $msg
            if ($cls -in @('policy-block', 'av-block')) { $stage = 'allowed'; if ($sev -lt 3) { $sev = 3 } }
            if ($stage -eq 'allowed' -and $sev -lt 2 -and $cls -eq '') { $sev = 1 }
            $decoded = @(Expand-Codes $codes | Where-Object { $_ -ge 2 } | Select-Object -First 3 | ForEach-Object { Get-CodeText $_ })
            $text = $first
            if ($decoded.Count -gt 0) { $text += ' [codes: ' + ($decoded -join '; ') + ']' }
            $src = '{0} / {1} {2}' -f $lg.LogName, $ev.ProviderName, $ev.Id
            Add-Item -Env $envName -Stage $stage -Sev $sev -Source $src -Text $text -Time $ev.TimeCreated -Codes $codes -Class $cls `
                     -Key ($envName + '|ev|' + $lg.LogName + '|' + $ev.ProviderName + '|' + $ev.Id + '|' + (Get-Template $first))
        }
    }
}

Step 'Windows event logs: device changes (restarts, sleep, sign-ins, updates, policies)' {
    $q = @(
        @{ L = 'System'; P = 'EventLog'; I = @(6005, 6006, 6008) },
        @{ L = 'System'; P = 'Microsoft-Windows-Kernel-Power'; I = @(41, 42, 107, 506, 507) },
        @{ L = 'System'; P = 'User32'; I = @(1074) },
        @{ L = 'System'; P = 'Microsoft-Windows-Power-Troubleshooter'; I = @(1) },
        @{ L = 'System'; P = 'Microsoft-Windows-Winlogon'; I = @(7001, 7002) },
        @{ L = 'System'; P = 'Microsoft-Windows-WindowsUpdateClient'; I = @(19, 20) },
        @{ L = 'System'; P = 'Microsoft-Windows-Kernel-General'; I = @(1) },
        @{ L = 'Microsoft-Windows-NetworkProfile/Operational'; P = $null; I = @(10000, 10001) }
    )
    $sidName = @{}; foreach ($p in $Dev.Profiles) { $sidName[$p.Sid] = Split-Path $p.Path -Leaf }
    foreach ($x in $q) {
        $flt = @{ LogName = $x.L; Id = $x.I; StartTime = $script:Since }
        if ($x.P) { $flt.ProviderName = $x.P }
        $evs = @()
        try { $evs = @(Get-WinEvent -FilterHashtable $flt -MaxEvents 3000 -ErrorAction Stop) } catch { continue }
        foreach ($ev in $evs) {
            $t = $ev.TimeCreated
            switch ($ev.ProviderName) {
                'EventLog' { if ($ev.Id -eq 6005) { Add-Change $t '*' 'boot' 'Windows started' } elseif ($ev.Id -eq 6006) { Add-Change $t '*' 'shutdown' 'Windows shut down cleanly' } else { Add-Change $t '*' 'shutdown' 'Windows had shut down unexpectedly (crash or power loss)' } }
                'Microsoft-Windows-Kernel-Power' {
                    if ($ev.Id -eq 41) { Add-Change $t '*' 'shutdown' 'Windows restarted without shutting down cleanly (Kernel-Power 41)' }
                    elseif ($ev.Id -in @(42, 506)) { Add-Change $t '*' 'sleep' 'sleep / standby' }
                    else { Add-Change $t '*' 'wake' 'woke from sleep / standby' }
                }
                'User32' { Add-Change $t '*' 'shutdown' ('restart/shutdown requested: ' + (Short ([string]$ev.Message) 150)) }
                'Microsoft-Windows-Power-Troubleshooter' { Add-Change $t '*' 'wake' 'woke from sleep' }
                'Microsoft-Windows-Winlogon' {
                    $sid = ''; try { $sid = [string]$ev.Properties[1].Value } catch {}
                    $who = if ($sidName.ContainsKey($sid)) { $sidName[$sid] } else { $sid }
                    Add-Change $t '*' $(if ($ev.Id -eq 7001) { 'logon' } else { 'logoff' }) ($(if ($ev.Id -eq 7001) { 'user signed in: ' } else { 'user signed out: ' }) + $who)
                }
                'Microsoft-Windows-WindowsUpdateClient' {
                    # 19: [0]=title. 20: [0]=error code, [1]=title. Daily Defender signature and
                    # Store app updates are left out: they do not touch services.
                    $title = ''; $err = ''
                    try { if ($ev.Id -eq 19) { $title = [string]$ev.Properties[0].Value } else { $err = Get-CodeText ([string]$ev.Properties[0].Value); $title = [string]$ev.Properties[1].Value } } catch {}
                    if ($title -match '(?i)Security Intelligence Update|KB2267602' -or $title -notmatch '(?i)\bKB\d{6,}') { break }
                    Add-Change $t '*' 'windows-update' ($(if ($ev.Id -eq 19) { 'Windows Update installed: ' } else { 'Windows Update FAILED (' + $err + '): ' }) + (Short $title 140))
                }
                'Microsoft-Windows-Kernel-General' {
                    try {
                        # Reason 2 = resynced from the hardware clock after sleep: not a real change.
                        $nt = [datetime]$ev.Properties[0].Value; $ot = [datetime]$ev.Properties[1].Value
                        $why = 0; try { $why = [int]$ev.Properties[3].Value } catch {}
                        $who = ''; try { $who = Split-Path -Leaf ([string]$ev.Properties[4].Value) } catch {}
                        if ($why -ne 2 -and (Abs1 ($nt - $ot).TotalMinutes) -ge 2) { Add-Change $t '*' 'clock' ('system clock changed by {0:N0} min{1}' -f ($nt - $ot).TotalMinutes, $(if ($who) { ' (by ' + $who + ')' } else { '' })) }
                    } catch {}
                }
                default { $nm = ''; try { $nm = [string]$ev.Properties[0].Value } catch {}; Add-Change $t '*' 'network' ($(if ($ev.Id -eq 10000) { 'network connected: ' } else { 'network disconnected: ' }) + $nm) }
            }
        }
    }
    # App Control policies: first and last activation seen (event 3099 at every boot/refresh).
    $Dev.PolicyHistory = @()
    try {
        $pe = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3099 } -MaxEvents 20000 -ErrorAction Stop)
        $logStart = ($pe | Sort-Object TimeCreated | Select-Object -First 1).TimeCreated
        $seen = @{}
        foreach ($ev in $pe) {
            $n = ''
            try { $n = [string]$ev.Properties[1].Value } catch {}
            if (-not $n) { continue }
            if (-not $seen.ContainsKey($n)) { $seen[$n] = @{ First = $ev.TimeCreated; Last = $ev.TimeCreated } }
            if ($ev.TimeCreated -lt $seen[$n].First) { $seen[$n].First = $ev.TimeCreated }
            if ($ev.TimeCreated -gt $seen[$n].Last) { $seen[$n].Last = $ev.TimeCreated }
        }
        foreach ($n in $seen.Keys) {
            $atStart = (($seen[$n].First - $logStart).TotalHours -lt 24)
            $Dev.PolicyHistory += @{ Name = $n; First = $seen[$n].First; Last = $seen[$n].Last; AtLogStart = $atStart }
            if (-not $atStart -and $n -notmatch '^(Microsoft Windows|Windows )') { Add-Change $seen[$n].First '*' 'policy' ('App Control policy "' + $n + '" first active') }
        }
    } catch {}
}

Step 'Crash reports (Windows Error Reporting)' {
    $roots = @('C:\ProgramData\Microsoft\Windows\WER\ReportArchive', 'C:\ProgramData\Microsoft\Windows\WER\ReportQueue')
    foreach ($p in $Dev.Profiles) { $roots += (Join-Path $p.Path 'AppData\Local\Microsoft\Windows\WER\ReportArchive'), (Join-Path $p.Path 'AppData\Local\Microsoft\Windows\WER\ReportQueue') }
    $Dev.Wer = @()
    foreach ($r in $roots) {
        foreach ($d in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)windowservice|helperservice|pifocus|pi-focus' })) {
            $wf = Get-ChildItem -LiteralPath $d.FullName -Filter '*.wer' -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $wf) { continue }
            $h = @{}
            try {
                $txt = Read-Text $wf.FullName -Unicode
                foreach ($ln in ($txt -split "[`r`n]+")) { if ($ln -match '^([^=]+)=(.*)$') { $h[$matches[1].Trim()] = $matches[2].Trim() } }
            } catch { continue }
            $sig = @{}
            for ($i = 0; $i -lt 40; $i++) { if ($h.ContainsKey("Sig[$i].Name")) { $sig[$h["Sig[$i].Name"]] = $h["Sig[$i].Value"] } }
            $t = $wf.LastWriteTime
            if ($h.EventTime) { try { $t = [datetime]::FromFileTime([long]$h.EventTime) } catch {} }
            if ($t -lt $script:Since) { continue }
            $app = if ($sig['Application Name']) { $sig['Application Name'] } else { $h.AppName }
            $rec = @{ Time = $t; Type = $h.EventType; App = $app; AppVer = $sig['Application Version']; Module = $sig['Fault Module Name']
                                      ModVer = $sig['Fault Module Version']; Code = $sig['Exception Code']; Offset = $sig['Exception Offset']; Path = $d.FullName }
            $Dev.Wer += $rec
            $codes = @(); $cn = ConvertTo-Code ('0x' + $rec.Code); if ($cn) { $codes += $cn }
            $cls = 'crash'
            if ($rec.Module -match '(?i)^(msvcp140|vcruntime140|vcruntime140_1|ucrtbase)\.dll$') { $cls = 'crt-skew' }
            $what = if ($h.EventType -match '(?i)hang') { 'stopped responding (hang)' } else { 'crashed' }
            $txt = '{0} {1} {2} in {3} {4} at offset 0x{5}' -f $app, $rec.AppVer, $what, $rec.Module, $rec.ModVer, $rec.Offset
            if ($cn) { $txt += ' - ' + (Get-CodeText $cn) }
            $stage = if ($app -match '(?i)helper') { 'helper' } else { 'service' }
            Add-Item -Env (Get-EnvOf $d.FullName 'prod') -Stage $stage -Sev 3 -Source 'Windows Error Reporting' -Text $txt -Time $t -Codes $codes -Class $cls `
                     -Key ('wer|' + $app + '|' + $rec.AppVer + '|' + $rec.Module + '|' + $rec.Code + '|' + $rec.Offset)
        }
    }
}

#==============================================================================
# 5. SECURITY: App Control, AppLocker, Smart App Control, antivirus, firewall
#==============================================================================
Step 'Security policies and antivirus' {
    try {
        $sac = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -ErrorAction Stop).VerifiedAndReputablePolicyState
        $Dev.SmartAppControl = switch ($sac) { 0 { 'off' } 1 { 'ON (blocks files without a valid signature or cloud reputation)' } 2 { 'evaluation (audit only)' } default { 'not reported' } }
        $Dev.SacOn = ($sac -eq 1)
    } catch { $Dev.SmartAppControl = 'not reported' }
    $Dev.CiPolicies = @()
    $ct = Join-Path $env:WINDIR 'System32\CiTool.exe'
    if (Test-Path -LiteralPath $ct) {
        try {
            $raw = (& $ct -lp -json 2>$null | Out-String)
            $i = $raw.IndexOf('{'); $k = $raw.LastIndexOf('}')
            if ($i -ge 0 -and $k -gt $i) {
                $lp = $raw.Substring($i, $k - $i + 1) | ConvertFrom-Json
                foreach ($p in @($lp.Policies)) {
                    if (-not $p.IsEnforced) { continue }
                    $sys = [bool]$p.IsSystemPolicy
                    if ($sys -and $p.FriendlyName -notlike 'VerifiedAndReputable*') { continue }
                    $audit = (@($p.PolicyOptions) -contains 'Enabled:Audit Mode')
                    $Dev.CiPolicies += @{ Name = $(if ($p.FriendlyName) { $p.FriendlyName } else { $p.PolicyID }); Audit = $audit; System = $sys }
                }
            }
        } catch { Add-Gap ('CiTool: ' + $_.Exception.Message) }
    }
    $Dev.CiEnforcing = @($Dev.CiPolicies | Where-Object { -not $_.Audit })
    # AppLocker: which rule collections are enforced, and would they allow our files?
    $Dev.AppLocker = @()
    try {
        $xml = [xml](Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop)
        foreach ($rc in @($xml.AppLockerPolicy.RuleCollection)) {
            $n = @($rc.ChildNodes).Count
            if ($rc.EnforcementMode -in @('Enabled', 'AuditOnly')) { $Dev.AppLocker += ('{0}: {1} ({2} rules)' -f $rc.Type, $rc.EnforcementMode, $n) }
        }
        $Dev.AppLockerSvc = (Get-Service AppIDSvc -ErrorAction SilentlyContinue).Status
    } catch {}
    # Antivirus
    try { $Dev.AvProducts = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop | ForEach-Object { $_.displayName } | Select-Object -Unique) } catch {}
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $Dev.Defender = 'running={0} realtime={1} mode={2}' -f $mp.AMServiceEnabled, $mp.RealTimeProtectionEnabled, $mp.AMRunningMode
    } catch {}
    try {
        $pref = Get-MpPreference -ErrorAction Stop
        $Dev.DefenderExclusions = @(@($pref.ExclusionPath) + @($pref.ExclusionProcess) | Where-Object { $_ -and $_ -match $script:OurRx })
        $ids = @($pref.AttackSurfaceReductionRules_Ids); $acts = @($pref.AttackSurfaceReductionRules_Actions)
        $Dev.AsrBlock = 0; for ($i = 0; $i -lt $ids.Count; $i++) { if ($acts[$i] -eq 1) { $Dev.AsrBlock++ } }
    } catch {}
    try {
        foreach ($th in @(Get-MpThreatDetection -ErrorAction Stop | Where-Object { (@($_.Resources) -join ' ') -match $script:OurRx })) {
            $res = (@($th.Resources) | Where-Object { $_ -match $script:OurRx } | Select-Object -First 2) -join ', '
            $name = ''; try { $name = (Get-MpThreat -ThreatID $th.ThreatID -ErrorAction Stop).ThreatName } catch {}
            Add-Item -Env (Get-EnvOf $res) -Stage 'allowed' -Sev 3 -Source 'Microsoft Defender' -Text ('Defender detected ' + $name + ' in ' + $res + ' (action ' + $th.ThreatStatusID + ')') -Time $th.InitialDetectionTime -Class 'av-block'
        }
    } catch {}
    # Firewall rules that block our programs.
    try {
        $Dev.FirewallBlocks = @()
        foreach ($af in @(Get-NetFirewallApplicationFilter -ErrorAction Stop | Where-Object { $_.Program -match $script:OurRx })) {
            $rule = $af | Get-NetFirewallRule -ErrorAction SilentlyContinue
            if ($rule -and $rule.Enabled -eq 'True' -and $rule.Action -eq 'Block') { $Dev.FirewallBlocks += ('{0} ({1}) blocks {2}' -f $rule.DisplayName, $rule.Direction, $af.Program) }
        }
        $Dev.FirewallOutbound = @(Get-NetFirewallProfile -ErrorAction Stop | ForEach-Object { '{0}={1}' -f $_.Name, $_.DefaultOutboundAction }) -join ', '
    } catch {}
}

#==============================================================================
# 6. LIVE TESTS: can Windows load the files, network, backend's view
#==============================================================================
foreach ($e in $script:Installed) {
    $EF = $e.F
    Step ($e.Name + ': test-load the PiFocus files') {
        $EF.Probe = @()
        $script:ProbeTime = Get-Date
        if (-not $script:Native) { return }
        foreach ($f in @($EF.Files | Where-Object { $_.Machine -eq 'x64' -or $_.Machine -eq '' })) {
            if ($f.Name -match '^(?i)(WindowService|HelperService)\.exe$') { $rc = [PFDiag]::ProbeExe($f.Path); $kind = 'start' }
            elseif ($f.Name -match '(?i)\.dll$') { $rc = [PFDiag]::ProbeDll($f.Path); $kind = 'load' }
            else { continue }
            $EF.Probe += @{ File = $f.Path; Name = $f.Name; Kind = $kind; Code = $rc }
            if ($rc -ne 0) {
                $stage = if ($f.Name -match '(?i)^WindowService\.exe$') { 'allowed' } elseif ($f.Name -match '(?i)^HelperService\.exe$') { 'allowed' } else { 'allowed' }
                $cls = Get-Class @($rc) ''
                if ($rc -eq 2 -or $rc -eq 126) { $cls = 'dll-missing' }
                Add-Item -Env $e.Name -Stage $stage -Sev 3 -Source 'load test (now)' -Text ('Windows refuses to {0} {1}: {2}' -f $kind, $f.Path, (Get-CodeText $rc)) -Time (Get-Date) -Codes @($rc) -Class $cls -Key ($e.Name + '|probe|' + $f.Path)
            }
        }
    }
}

# Network: the hosts the installed agents use.
$script:Net = @{}
function Get-WinHttpProxy {
    $o = (& netsh.exe winhttp show proxy 2>$null) -join "`n"
    if ($o -match '(?im)Proxy Server\(s\)\s*:\s*(\S+)') { return $matches[1] }
    return 'direct'
}
Step 'Network: proxy settings' {
    $Dev.WinHttpProxy = Get-WinHttpProxy
    if ($Dev.ConsoleSid) {
        try {
            $is = Get-ItemProperty ('Registry::HKEY_USERS\' + $Dev.ConsoleSid + '\Software\Microsoft\Windows\CurrentVersion\Internet Settings') -ErrorAction Stop
            $Dev.UserProxy = if ($is.ProxyEnable -eq 1) { [string]$is.ProxyServer } else { 'off' }
            if ($is.AutoConfigURL) { $Dev.UserProxy += ' (PAC ' + $is.AutoConfigURL + ')' }
        } catch {}
    }
}
foreach ($h in @($script:Installed | ForEach-Object { $_.ApiHost; $_.WsHost } | Select-Object -Unique)) {
    Step ('Network: ' + $h) {
        $n = @{ Host = $h }
        try {
            $r = @(Resolve-DnsName -Name $h -Type A -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress })
            $n.Dns = ($r | ForEach-Object { $_.IPAddress }) -join ', '
            $n.DnsOk = $r.Count -gt 0
        } catch { $n.DnsOk = $false; $n.DnsError = $_.Exception.Message }
        if (-not $n.DnsOk) {   # Resolve-DnsName may not load (Constrained Language); nslookup always runs
            try {
                $ns = @(& nslookup.exe $h 2>&1 | ForEach-Object { [string]$_ })
                $at = -1; for ($i = 0; $i -lt $ns.Count; $i++) { if ($ns[$i] -match '^Name:') { $at = $i; break } }
                if ($at -ge 0) {
                    $ips = @($ns[$at..($ns.Count - 1)] | ForEach-Object { [regex]::Matches($_, '\b\d{1,3}(\.\d{1,3}){3}\b') | ForEach-Object { $_.Value } })
                    if ($ips.Count -gt 0) { $n.DnsOk = $true; $n.Dns = $ips -join ', '; $n.DnsError = $null }
                } elseif ($n.DnsError -match '(?i)module|not recognized|could not be loaded|language mode') {
                    $err = @($ns | Where-Object { $_ -match '\*\*\*' } | Select-Object -First 1)
                    $n.DnsError = 'nslookup: ' + $(if ($err.Count -gt 0) { $err[0].Trim() } else { ($ns -join ' ').Trim() })
                }
            } catch {}
        }
        if ($script:Native) {
            $t = [PFDiag]::Tls($h, 443, 8000)
            $n.TlsOk = ($t[0] -eq '1'); $n.ConnectMs = $t[1]; $n.Protocol = $t[2]; $n.CertSubject = $t[3]; $n.CertIssuer = $t[4]
            $n.CertUntil = $t[5]; $n.Chain = $t[6]; $n.TlsError = $t[7]; $n.Ip = $t[8]
        } else {
            try { $n.TlsOk = (Test-NetConnection -ComputerName $h -Port 443 -WarningAction SilentlyContinue).TcpTestSucceeded } catch {}
        }
        $px = $Dev.WinHttpProxy
        $url = if ($h -match 'pi-os-backend') { 'https://' + $h + '/ws/?EIO=4&transport=polling' } else { 'https://' + $h + $script:ApiPrefix + '/agent/state' }
        $n.Url = $url
        if ($script:Native) {
            $r = [PFDiag]::Http($url, $null, $px, 15000)
            $n.Status = [int]$r[0]; $n.StatusText = $r[1]; $n.Body = Get-ServerMessage $r[2]; $n.Ms = $r[3]; $n.Date = $r[4]
            if ($n.Status -eq 0 -and $Dev.UserProxy -and $Dev.UserProxy -ne 'off') {
                $r2 = [PFDiag]::Http($url, $null, 'system', 15000)
                $n.ViaUserProxy = '{0} {1}' -f $r2[0], $r2[1]
            }
        } else {
            $t0 = Get-Date
            try { $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15 -ErrorAction Stop; $n.Status = [int]$resp.StatusCode; $n.Date = $resp.Headers['Date'] }
            catch { if ($_.Exception.Response) { $n.Status = [int]$_.Exception.Response.StatusCode; $n.Date = $_.Exception.Response.Headers['Date'] } else { $n.Status = 0; $n.StatusText = $_.Exception.Message } }
            $n.Ms = [int]((Get-Date) - $t0).TotalMilliseconds
        }
        # an HTTP answer proves the name resolved, whatever the DNS tools said
        if (-not $n.DnsOk -and $n.Status -gt 0) { $n.DnsOk = $true; $n.Dns = 'resolved (the HTTP call reached it)'; $n.DnsError = $null }
        if ($n.Date) { try { $n.SkewMin = Round1 ((Get-Date).ToUniversalTime() - ([datetime]$n.Date).ToUniversalTime()).TotalMinutes } catch {} }
        $script:Net[$h] = $n
    }
}

# Backend's own answer for this device (the device key, decrypted only in memory).
foreach ($e in $script:Installed) {
    $EF = $e.F
    Step ($e.Name + ': device key and the backend''s answer') {
        $EF.Key = $null
        $keys = @($EF.UserKeys | Where-Object { $_.Name -eq 'DeviceApiKey' })
        if ($Dev.ConsoleSid) { $EF.Key = @($keys | Where-Object { $_.Sid -eq $Dev.ConsoleSid }) | Select-Object -First 1 }
        $EF.KeyUsers = @($keys | ForEach-Object { Split-Path $_.Profile -Leaf })
        $EF.KeyFor = @($EF.UserKeys | Where-Object { $_.Name -eq 'DeviceApiKeyFor' -and $_.Sid -eq $Dev.ConsoleSid }) | Select-Object -First 1
        if (-not $EF.Key -or -not $script:Native) { return }
        $plain = $null; $how = ''
        if ($EF.Key.Raw -is [byte[]]) { $plain = [PFDiag]::Unprotect([byte[]]$EF.Key.Raw, $script:TokenEntropy, [ref]$how) }
        elseif ($EF.Key.Raw) { $plain = [string]$EF.Key.Raw; $how = 'stored as plain text' }
        $EF.KeyHow = $how
        if (-not $plain) { $EF.KeyReadable = $false; return }
        $EF.KeyReadable = $true
        $EF.KeyLooksValid = ($plain -match '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$')
        $url = 'https://' + $e.ApiHost + $script:ApiPrefix + '/agent/state'
        $r = [PFDiag]::Http($url, $plain, $Dev.WinHttpProxy, 15000)
        $plain = $null
        $EF.Backend = @{ Status = [int]$r[0]; Text = $r[1]; Message = ''; Device = ''; Raw = $null }
        if ([int]$r[0] -eq 200) {
            $j = ConvertFrom-JsonText $r[2]
            $dd = $null; if ($j -and $j.data) { $dd = $j.data }
            if ($dd -and $dd.device) {
                $parts = @()
                $devKeys = if ($dd.device -is [System.Collections.IDictionary]) { @($dd.device.Keys) } else { @($dd.device.PSObject.Properties | ForEach-Object { $_.Name }) }
                foreach ($k in $devKeys) { $v = $dd.device.$k; if ($v -is [System.Collections.IDictionary] -or $v -is [pscustomobject]) { $v = Get-DataText $v }; $parts += ($k + '=' + (Short ([string]$v) 80)) }
                $EF.Backend.Device = $parts -join '; '
                $EF.Backend.Raw = $dd.device
            }
        } else {
            $EF.Backend.Message = Get-ServerMessage $r[2]
            if ([int]$r[0] -eq 0) { $EF.Backend.Message = $r[1] }
        }
    }
}

#==============================================================================
# 7. ANALYSIS: the data path, step by step
#==============================================================================
$script:Fix = @{
    'policy-block'   = 'Windows App Control (WDAC / App Control for Business), Smart App Control or AppLocker refuses to run PiFocus files on this device. Deploy a PiFocus build whose files are signed by a publisher this policy trusts, or have IT allow the files in the policy (a publisher rule, or file-hash rules with the SHA256 values below).'
    'policy-risk'    = 'Unsigned PiFocus files on a device that enforces App Control: nothing is blocked yet, but a policy change or a stricter rule will stop the agent. Deploy signed files, or have IT allow them (SHA256 values below).'
    'av-block'       = 'Antivirus blocked or quarantined a PiFocus file. Restore it (or reinstall PiFocus) and add an antivirus exclusion for the PiFocus folders: the service folder, C:\ProgramData\PiFocus* and C:\ProgramData\ProgramMonitor*.'
    'file-missing'   = 'A file PiFocus needs is missing. Reinstall PiFocus (company device: redeploy the Intune app; personal device: reinstall the desktop app).'
    'dll-missing'    = 'A DLL that a PiFocus program needs is missing (listed below). Reinstall PiFocus so all files are put back.'
    'access-denied'  = 'Windows denies access to a PiFocus file or folder. Reinstall PiFocus; the installer resets the permissions (SYSTEM and Administrators full control, Users read and execute).'
    'bad-image'      = 'A PiFocus file is damaged, for the wrong Windows type, or does not match the files around it. Reinstall PiFocus.'
    'crash'          = 'The PiFocus program crashes (crash details below: module, exception code, offset, version). Send this report to the PiFocus team. Reinstalling helps only if the files are damaged.'
    'crt-skew'       = 'The program crashes inside the Microsoft C++ runtime: the runtime DLLs next to it and in System32 do not match. Install the latest Microsoft Visual C++ 2015-2022 Redistributable (x64), or redeploy a PiFocus build that ships msvcp140.dll, vcruntime140.dll and vcruntime140_1.dll together.'
    'start-timeout'  = 'Windows gave up waiting for the service to start. Look at what the service log says at that time (below); restart the PC and check again. Report it to the PiFocus team if it repeats.'
    'disabled'       = 'The service start type is Disabled, so Windows never starts it. Set it to Automatic and start it: sc.exe config <svc> start= auto, then sc.exe start <svc>; or reinstall.'
    'logon-failed'   = 'Windows cannot log the service on. It must run as LocalSystem: reinstall PiFocus.'
    'not-registered' = 'The PiFocus files are on disk but the Windows service is not registered. Reinstall (company device: redeploy the Intune app; personal device: open the PiFocus app and accept the administrator prompt).'
    'zombie'         = 'The service is registered but points at a program file that no longer exists (an install that was removed). Remove the registration (sc.exe delete <svc>) and reinstall PiFocus.'
    'stopped'        = 'The service is stopped and nothing shows it was blocked or crashed. Start it: sc.exe start <svc>. If it stops again, the reason will be in this report on the next run.'
    'unstable'       = 'The service keeps restarting (reasons below). Send this report to the PiFocus team.'
    'hung'           = 'The service runs but does not answer. Restart it: sc.exe stop <svc>, then sc.exe start <svc>. If it repeats, send this report to the PiFocus team.'
    'no-user'        = 'Nobody is signed in to Windows, so there is nothing to capture. Not a fault: run this again while the user is signed in.'
    'helper'         = 'The helper that captures activity is not running in the signed-in user''s session (reasons below). The service starts it within a minute of sign-in; if it does not, sign out and in again, or restart the service.'
    'helper-silent'  = 'The helper runs but has not written its log for a long time: it may be stuck. Restart the service (sc.exe stop <svc>, then sc.exe start <svc>).'
    'key-missing'    = 'There is no device key for the signed-in user, so the agent cannot send data. Company device: the service fetches the key itself from the backend for the device''s assigned user; check the device is assigned in the PiFocus admin panel. Personal device: sign in to the PiFocus desktop app.'
    'key-unreadable' = 'The device key exists but cannot be decrypted for the signed-in user (it belongs to another user, or the user''s Windows keys changed). Company device: the service replaces it within minutes. Personal device: sign out and in again in the PiFocus desktop app.'
    'http-401'       = 'The backend rejects this device''s key (message below). If it says the device is not assigned: assign it in the PiFocus admin panel; the agent then gets a key and resumes by itself. Otherwise the agent replaces the key itself; if it persists, check the device''s assignment.'
    'http-403'       = 'The backend refuses this device (message below). Check the device and user in the PiFocus admin panel.'
    'http-404'       = 'The backend does not know this device (message below). Check that the device is registered and assigned in the PiFocus admin panel with this serial number.'
    'http-429'       = 'The backend rate-limits this device. Nothing to fix on the device; it retries later.'
    'http-5xx'       = 'The backend returns server errors. Nothing to fix on the device; the agent keeps the data and sends it later. Report it to the backend team with the times below.'
    'http-4xx'       = 'The backend refuses the data (message below). Report it to the PiFocus team with this report.'
    'paused'         = 'Tracking is paused for this device. An admin pause is resumed in the PiFocus admin panel; a self-pause on a personal device in the PiFocus app (the backend also resumes it at 06:00 the next day).'
    'capture'        = 'The helper runs but no activity has been written recently while the user is active. Restart the service (sc.exe stop <svc>, then sc.exe start <svc>) and send this report to the PiFocus team.'
    'dns'            = 'This device cannot resolve the backend''s name. Check the DNS / VPN settings of this network.'
    'connect'        = 'This device cannot open a connection to the backend (firewall, VPN or network). Allow outbound HTTPS (port 443) to the hosts below.'
    'tls'            = 'The secure connection to the backend fails (certificate or TLS inspection). If a proxy or security product inspects HTTPS, exclude the PiFocus hosts below from inspection, or make its root certificate trusted for the computer account.'
    'proxy'          = 'The network needs a proxy, but the Windows service uses the machine proxy (WinHTTP), which is not set. Set it: netsh winhttp import proxy source=ie (or netsh winhttp set proxy <proxy:port>).'
    'clock'          = 'The device clock is wrong, which breaks secure connections and times. Turn on automatic time (Settings > Time & language).'
    'uploads'        = 'Uploads are not being accepted (reasons below).'
    'pipe-down'      = 'The helper could not reach the service''s named pipe: the service was stopped or restarting at that moment (an update, a restart, or a crash: see the timeline at the same time). Nothing to fix if it cleared up.'
    'key-stale'      = 'The key stored for this user is rejected by the backend, but the running agent still sends data with the key it loaded earlier. Nothing is lost yet; the agent loads the stored key at its next restart or sign-in. Agent 1.4.3 and later then ask for a new key by themselves when it is refused; older agents retry for up to two hours. If the device was given to another person, check its assignment in the PiFocus admin panel.'
    'partial-update' = 'The helper files in the data folder are a different build than the files next to the running service (an update that did not finish). Reinstall PiFocus, or restart the PC so the service copies its helper again.'
    'other'          = 'See the evidence below.'
}
function Get-FixText { param([string]$Class, $E)
    $t = $script:Fix[$Class]
    if (-not $t) { $t = $script:Fix['other'] }
    if ($E) { $t = $t -replace '<svc>', $E.Service }
    return $t
}
function Get-EnvItems { param($E, [string[]]$Stages, [int]$MinSev = 2, $After)
    return @($script:Items | Where-Object {
        ($_.Env -eq $E.Name -or $_.Env -eq '*') -and ($Stages -contains $_.Stage) -and $_.Sev -ge $MinSev -and (-not $After -or ($_.Last -and $_.Last -ge $After)) } |
        Sort-Object @{ Expression = { $_.Sev }; Descending = $true }, @{ Expression = { $_.Last }; Descending = $true })
}
function New-Stage { param([int]$N, [string]$Title)
    return @{ N = $N; Title = $Title; Status = 'OK'; Summary = ''; Class = ''; Why = @(); LastGood = $null; Items = @() }
}
function Set-Stage { param($S, [string]$Status, [string]$Summary, [string]$Class = '', $Items = @(), [string[]]$Why = @())
    $S.Status = $Status; $S.Summary = $Summary; $S.Class = $Class; $S.Items = @($Items | Where-Object { $_ }); $S.Why = @($Why | Where-Object { $_ })
}

foreach ($e in $script:Installed) {
    $EF = $e.F
    $st = @()
    $wsLast = $EF.Log['WindowService'].Last
    $hsLast = $EF.Log['HelperService'].Last
    $okIngest = @($EF.Ingest | Where-Object { $_.Status -ge 200 -and $_.Status -lt 300 } | Sort-Object { $_.Time })
    $EF.LastIngestOk = if ($okIngest.Count -gt 0) { $okIngest[-1].Time } else { $null }
    $userOn = [bool]$Dev.ConsoleUser
    $probeFail = @($EF.Probe | Where-Object { $_.Code -ne 0 })

    # 1. installed
    $s = New-Stage 1 'PiFocus installed'
    $s.LastGood = $wsLast
    $wsv = if ($EF.WsFile) { $EF.WsFile.Version } else { '?' }
    $hsv = if ($EF.HsFile) { $EF.HsFile.Version } else { '?' }
    $missing = @($EF.Files | Where-Object { $_.Missing.Count -gt 0 } | ForEach-Object { $_.Name + ' needs ' + ($_.Missing -join ', ') })
    $instItems = @(Get-EnvItems $e @('install') 3 $script:T0.AddDays(-2))
    if (-not $EF.HasSvc) {
        Set-Stage $s 'FAIL' ('PiFocus files are here but the Windows service ' + $e.Service + ' is not registered') 'not-registered' $instItems
    } elseif (-not $EF.SvcExeExists) {
        Set-Stage $s 'FAIL' ('the service points at ' + $EF.SvcExe + ', which does not exist') 'zombie' $instItems
    } elseif (-not $EF.HsFile) {
        Set-Stage $s 'FAIL' ('HelperService.exe is missing from ' + $e.DataDir) 'file-missing' $instItems
    } elseif ($missing.Count -gt 0) {
        Set-Stage $s 'FAIL' ('DLLs are missing: ' + ($missing -join '; ')) 'dll-missing' $instItems
    } else {
        $warn = @(); $cls = 'bad-image'
        if ($wsv -ne $hsv) { $warn += ('WindowService ' + $wsv + ' but HelperService ' + $hsv); $cls = 'partial-update' }
        if (@($EF.Skew).Count -gt 0) { $warn += ('helper files differ from the running service''s build: ' + ($EF.Skew -join '; ')); $cls = 'partial-update' }
        $bad = @($EF.ManifestCheck | Where-Object { -not $_.Match })
        if ($bad.Count -gt 0) { $warn += ('files differ from the build manifest next to them (damaged or replaced): ' + (($bad | ForEach-Object { $_.File + ' vs ' + $_.Manifest }) -join '; ')) }
        if (-not $EF.HasServiceFlag) { $warn += ('the service command line has no --service: ' + $EF.ImagePath) }
        $note = if (@($EF.Unused).Count -gt 0) { '; also an unused copy the service does not run: ' + ($EF.Unused -join ', ') } else { '' }
        if ($warn.Count -gt 0) { Set-Stage $s 'WARN' (($warn -join '; ') + $note) $cls $instItems }
        else { Set-Stage $s 'OK' ('WindowService ' + $wsv + ', HelperService ' + $hsv + $(if ($script:Native) { ', every DLL they import is present' } else { ' (DLL imports not read: no Windows API access)' }) + $note) }
    }
    $st += $s

    # 2. allowed to run
    $s = New-Stage 2 'Windows allows the PiFocus files to run'
    $s.LastGood = $wsLast
    $blockItems = @(Get-EnvItems $e @('allowed') 3 | Where-Object { $_.Class -in @('policy-block', 'av-block', 'access-denied', 'bad-image', 'dll-missing', 'file-missing') })
    $recentBlocks = @($blockItems | Where-Object { $_.Last -ge $script:T0.AddHours(-24) })
    $unsigned = @($EF.Files | Where-Object { $_.Sig -ne 'Valid' -and $_.Name -match '(?i)\.(exe|dll)$' -and $_.Name -notmatch '^(?i)(msvcp|vcruntime|ucrtbase|concrt)' })
    if ($probeFail.Count -gt 0) {
        $cls = (@($probeFail | ForEach-Object { Get-Class @($_.Code) '' } | Where-Object { $_ }) + @('other'))[0]
        Set-Stage $s 'FAIL' ('Windows refuses to ' + $probeFail[0].Kind + ' ' + $probeFail[0].Name + ': ' + (Get-CodeText $probeFail[0].Code)) $cls $blockItems
    } elseif ($recentBlocks.Count -gt 0) {
        Set-Stage $s 'FAIL' ('blocked in the last 24 hours: ' + (Short $recentBlocks[0].Text 200)) $recentBlocks[0].Class $blockItems
    } elseif ($blockItems.Count -gt 0) {
        Set-Stage $s 'WARN' ('was blocked before (last ' + (Fmt-Time $blockItems[0].Last) + '), loads now') $blockItems[0].Class $blockItems
    } elseif ($unsigned.Count -gt 0 -and ($Dev.CiEnforcing.Count -gt 0 -or $Dev.SacOn -or ($Dev.AppLocker | Where-Object { $_ -match 'Enabled' }))) {
        Set-Stage $s 'WARN' ('unsigned files (' + (($unsigned | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', ') + ') on a device that enforces App Control; not blocked so far') 'policy-risk'
    } else {
        $how = if ($script:Native) { 'test-load OK for ' + @($EF.Probe).Count + ' files' } else { 'not test-loaded (no Windows API access)' }
        Set-Stage $s 'OK' ($how + '; no App Control, AppLocker or antivirus blocks in the event logs')
    }
    $st += $s

    # 3. service running
    $s = New-Stage 3 'Windows service running'
    $s.LastGood = $wsLast
    $svcItems = @(Get-EnvItems $e @('service') 2 $script:T0.AddDays(-3))
    $starts24 = @($EF.Log['WindowService'].Starts | Where-Object { $_.Time -ge $script:T0.AddHours(-24) }).Count
    if ($EF.State -ne 'Running') {
        $why = @()
        if ($EF.ExitCode -and $EF.ExitCode -ne 1077) { $why += ('last exit code: ' + (Get-CodeText $EF.ExitCode)) }
        if ($EF.ExitCode -eq 1066 -and $EF.SpecificExit) { $why += ('service-specific exit code: ' + $EF.SpecificExit) }
        $cls = (@($svcItems | Where-Object { $_.Class } | ForEach-Object { $_.Class }) + @((Get-Class @($EF.ExitCode) '')) + @('stopped') | Where-Object { $_ })[0]
        if ($EF.StartValue -eq 4) { $cls = 'disabled' }
        Set-Stage $s 'FAIL' ('the service is ' + $EF.State + ' (start type ' + $EF.StartMode + ')') $cls $svcItems $why
    } elseif ($EF.StartValue -eq 4) {
        Set-Stage $s 'WARN' 'running, but its start type is Disabled: it will not start after a restart' 'disabled'
    } elseif ($starts24 -ge 4) {
        $cls = (@($svcItems | Where-Object { $_.Class -in @('crash', 'crt-skew') } | ForEach-Object { $_.Class }) + @('unstable'))[0]
        Set-Stage $s 'WARN' ('running, but it started ' + $starts24 + ' times in the last 24 hours') $cls $svcItems
    } else {
        $up = if ($EF.SvcStarted) { 'since ' + (Fmt-Time $EF.SvcStarted) } else { '' }
        Set-Stage $s 'OK' ('running ' + $up + ' (pid ' + $EF.SvcPid + ')')
    }
    $st += $s

    # 4. service working (answers, control plane)
    $s = New-Stage 4 'Service working (answers, talks to the backend)'
    $s.LastGood = $wsLast
    $ctlItems = @(Get-EnvItems $e @('control') 3 $script:T0.AddHours(-24))
    $lastState = @($EF.StateCalls | Sort-Object { $_.Time } | Select-Object -Last 1)
    if ($EF.State -ne 'Running') {
        Set-Stage $s 'SKIP' 'service not running'
    } elseif ($script:Native -and -not $EF.PipeOk) {
        Set-Stage $s 'FAIL' ('the service does not answer on its named pipe: ' + $EF.PipeError) 'hung' $ctlItems
    } elseif ($ctlItems.Count -gt 0 -and ($ctlItems | Where-Object { $_.Last -ge $script:T0.AddHours(-1) })) {
        Set-Stage $s 'WARN' ('errors in the last hour: ' + (Short $ctlItems[0].Text 160)) $ctlItems[0].Class $ctlItems
    } else {
        $ans = if ($EF.PipeOk) { 'answers on its pipe' } else { 'pipe not checked' }
        $bs = if ($lastState.Count -gt 0) { '; last backend state check ' + (Fmt-Age $lastState[0].Time) + ' (HTTP ' + $lastState[0].Status + ')' } else { '' }
        Set-Stage $s 'OK' ($ans + $bs)
    }
    $st += $s

    # 5. helper in the user's session
    $s = New-Stage 5 'Helper running for the signed-in user'
    $s.LastGood = $hsLast
    $helpers = @($Dev.Procs | Where-Object { $_.Name -eq 'HelperService.exe' -and $_.Env -eq $e.Name })
    $mine = @($helpers | Where-Object { $_.Session -eq $Dev.ConsoleSession })
    $hItems = @(Get-EnvItems $e @('helper') 2 $script:T0.AddDays(-2))
    if (-not $userOn) {
        Set-Stage $s 'SKIP' 'nobody is signed in to Windows right now' 'no-user'
    } elseif ($EF.State -ne 'Running') {
        Set-Stage $s 'SKIP' 'service not running'
    } elseif ($mine.Count -eq 0) {
        $other = if ($helpers.Count -gt 0) { ' (it runs in session ' + (($helpers | ForEach-Object { $_.Session }) -join ', ') + ', the console is session ' + $Dev.ConsoleSession + ')' } else { '' }
        $cls = (@($hItems | Where-Object { $_.Class } | ForEach-Object { $_.Class }) + @('helper'))[0]
        Set-Stage $s 'FAIL' ('HelperService.exe is not running in ' + $Dev.ConsoleUser + '''s session' + $other) $cls $hItems
    } elseif ($hsLast -and ($script:T0 - $hsLast).TotalMinutes -gt 30 -and $Dev.ConsoleLock -ne 'locked') {
        Set-Stage $s 'WARN' ('the helper runs (pid ' + $mine[0].Pid + ') but its log is ' + (Fmt-Age $hsLast)) 'helper-silent' $hItems
    } elseif ($mine.Count -gt 1) {
        Set-Stage $s 'WARN' ($mine.Count.ToString() + ' helpers in the same session') 'helper' $hItems
    } else {
        Set-Stage $s 'OK' ('pid ' + $mine[0].Pid + ' in session ' + $mine[0].Session + ' (' + $Dev.ConsoleUser + '), log ' + (Fmt-Age $hsLast))
    }
    $st += $s

    # 6. device key
    $s = New-Stage 6 'Device key accepted by the backend'
    $kItems = @(Get-EnvItems $e @('key') 2 $script:T0.AddDays(-2))
    $ok200 = @($EF.StateCalls | Where-Object { $_.Status -eq 200 } | Sort-Object { $_.Time } | Select-Object -Last 1)
    $s.LastGood = if ($ok200.Count -gt 0 -and (-not $EF.LastIngestOk -or $ok200[0].Time -gt $EF.LastIngestOk)) { $ok200[0].Time } else { $EF.LastIngestOk }
    $last401 = @(@($EF.StateCalls) + @($EF.Ingest) | Where-Object { $_.Status -eq 401 } | Sort-Object { $_.Time } | Select-Object -Last 1)
    if (-not $userOn) {
        Set-Stage $s 'SKIP' 'nobody is signed in (the key lives in the signed-in user''s registry)' 'no-user'
    } elseif (-not $EF.Key) {
        $others = if ($EF.KeyUsers.Count -gt 0) { ' (keys exist for: ' + ($EF.KeyUsers -join ', ') + ')' } else { '' }
        Set-Stage $s 'FAIL' ('no device key in ' + $Dev.ConsoleUser + '''s registry (HKU\...\' + $e.Hkcu + '\Helper\DeviceApiKey)' + $others) 'key-missing' $kItems
    } elseif ($EF.Backend -and $EF.Backend.Status -eq 200) {
        Set-Stage $s 'OK' ('the backend accepts the key right now (GET /agent/state 200)')
    } elseif ($EF.Backend -and $EF.Backend.Status -ge 400) {
        $cls = 'http-' + $EF.Backend.Status; if ($EF.Backend.Status -ge 500) { $cls = 'http-5xx' }
        if (-not $script:Fix.ContainsKey($cls)) { $cls = 'http-4xx' }
        $live = 'live check now: GET /agent/state with the key stored for ' + $Dev.ConsoleUser + ' -> HTTP ' + $EF.Backend.Status + $(if ($EF.Backend.Message) { ' ' + $EF.Backend.Message } else { '' })
        # Calls the agent made with its own key (every agent call except machine-key needs it).
        $authOk = @($EF.LastOkByPath.Keys | Where-Object { $_ -notmatch 'machine-key' } | ForEach-Object { $EF.LastOkByPath[$_] } | Sort-Object | Select-Object -Last 1)
        if ($EF.Backend.Status -in @(401, 403, 404) -and $authOk.Count -gt 0 -and ($script:T0 - $authOk[0]).TotalMinutes -le 60) {
            Set-Stage $s 'WARN' ('the stored key is rejected right now (HTTP ' + $EF.Backend.Status + '), but the running agent''s own calls still succeed (last ' + (Fmt-Age $authOk[0]) + '): it uses a key it loaded earlier') 'key-stale' $kItems @($live, ('agent calls with its in-memory key: last accepted ' + (Fmt-Time $authOk[0])), ('stored key: ' + $EF.Key.Kind + ' value, ' + $EF.Key.Length + ' bytes' + $(if ($EF.Key.Kind -eq 'text') { ' (plain text: written by the desktop app and not yet taken over by the helper, which encrypts it when it reads it)' } else { '' })))
        } else {
            Set-Stage $s 'FAIL' ('the backend answers HTTP ' + $EF.Backend.Status + ' for this device''s key right now: ' + $EF.Backend.Message) $cls $kItems @($live)
        }
    } elseif ($script:Native -and $EF.KeyReadable -eq $false) {
        if ($Dev.IsSystem -or $Dev.RunAsSid -eq $Dev.ConsoleSid) {
            Set-Stage $s 'FAIL' ('the key cannot be decrypted for ' + $Dev.ConsoleUser + ': ' + $EF.KeyHow) 'key-unreadable' $kItems
        } elseif ($last401.Count -gt 0 -and (-not $s.LastGood -or $last401[0].Time -gt $s.LastGood)) {
            Set-Stage $s 'FAIL' ('the backend rejected the key at ' + (Fmt-Time $last401[0].Time) + ' (from the agent log)') 'http-401' $kItems
        } else {
            Set-Stage $s 'OK' ('key present (' + $EF.Key.Kind + ', ' + $EF.Key.Length + ' bytes; this account cannot decrypt ' + $Dev.ConsoleUser + '''s key, so it was judged from the agent log); last accepted ' + (Fmt-Age $s.LastGood))
        }
    } elseif ($last401.Count -gt 0 -and (-not $s.LastGood -or $last401[0].Time -gt $s.LastGood)) {
        Set-Stage $s 'FAIL' ('the backend rejected the key at ' + (Fmt-Time $last401[0].Time) + ' (from the agent log)') 'http-401' $kItems
    } else {
        Set-Stage $s 'OK' ('key present; last accepted ' + (Fmt-Age $s.LastGood))
    }
    $st += $s

    # 7. tracking on
    $s = New-Stage 7 'Tracking turned on'
    $tItems = @(Get-EnvItems $e @('tracking') 2 $script:T0.AddDays(-2))
    $regOff = ($EF.Hklm.ContainsKey('TrackingEnabled') -and [int]$EF.Hklm['TrackingEnabled'] -eq 0)
    $backendOff = $false
    if ($EF.Backend -and $EF.Backend.Raw) { $v = $EF.Backend.Raw.isTrackingEnabled; if ($null -ne $v -and -not [bool]$v) { $backendOff = $true } }
    $paused = ($EF.PipeOk -and $EF.PipeEnabled -eq $false) -or ($EF.PauseEvent -eq 1) -or (-not $EF.PipeOk -and $regOff) -or $backendOff
    if ($paused) {
        $why = @()
        if ($EF.PipeChangedAt) { $why += ('paused since ' + (Fmt-Time $EF.PipeChangedAt.ToLocalTime())) ; $s.LastGood = $EF.PipeChangedAt.ToLocalTime() }
        if ($backendOff) { $why += ('the backend says tracking is OFF for this device: ' + $EF.Backend.Device) }
        $agentPause = @($script:Changes | Where-Object { $_.Env -eq $e.Name -and $_.Kind -eq 'agent' -and $_.Text -match '(?i)pause|tracking|401' } | Sort-Object { $_.Time } | Select-Object -Last 3)
        foreach ($c in $agentPause) { $why += ((Fmt-Time $c.Time) + ' ' + $c.Text) }
        Set-Stage $s 'FAIL' 'tracking is PAUSED: nothing is captured' 'paused' $tItems $why
    } else {
        $src = if ($EF.PipeOk) { 'service says tracking is on' } elseif ($regOff) { 'registry says off' } else { 'registry says on' }
        $mode = if ($EF.Backend -and $EF.Backend.Raw -and $EF.Backend.Raw.mode) { '; mode ' + $EF.Backend.Raw.mode } else { '' }
        Set-Stage $s 'OK' ($src + $mode)
    }
    $st += $s

    # 8. activity captured
    $s = New-Stage 8 'Activity captured on this device'
    $s.LastGood = $EF.LastReportWrite
    $cItems = @(Get-EnvItems $e @('capture') 3 $script:T0.AddHours(-24))
    $active = $userOn -and $Dev.ConsoleLock -ne 'locked' -and ($null -eq $Dev.IdleMin -or $Dev.IdleMin -lt 10)
    if (-not $userOn) { Set-Stage $s 'SKIP' 'nobody is signed in' 'no-user' }
    elseif ($paused) { Set-Stage $s 'SKIP' 'tracking is paused' }
    elseif (-not $EF.LastReportWrite) { Set-Stage $s $(if ($active) { 'FAIL' } else { 'WARN' }) ('no daily report written in the last ' + $Days + ' days (' + $e.MonDir + '\daily_reports)') 'capture' $cItems }
    elseif ($active -and ($script:T0 - $EF.LastReportWrite).TotalMinutes -gt 30) { Set-Stage $s 'FAIL' ('the user is active but the daily report was last written ' + (Fmt-Age $EF.LastReportWrite)) 'capture' $cItems }
    elseif ($EF.Today -and $EF.Today.RealApps -lt 120 -and $EF.Today.NoneApp -gt 1800 -and $active) {
        Set-Stage $s 'WARN' ('today almost only idle/locked time was captured (apps {0} s, idle {1} s) although the user is active now' -f $EF.Today.RealApps, $EF.Today.NoneApp) 'capture' $cItems
    } else {
        $td = if ($EF.Today) { '; today: apps {0:N0} min, idle/locked {1:N0} min' -f ($EF.Today.RealApps / 60), ($EF.Today.NoneApp / 60) } else { '' }
        Set-Stage $s 'OK' ('daily report written ' + (Fmt-Age $EF.LastReportWrite) + $td)
    }
    $st += $s

    # 9. network
    $s = New-Stage 9 'Network path to the backend'
    $n = $script:Net[$e.ApiHost]
    $wsn = $script:Net[$e.WsHost]
    $s.LastGood = $EF.LastIngestOk
    $nItems = @(Get-EnvItems $e @('upload', 'control', 'key') 2 $script:T0.AddDays(-1) | Where-Object { $_.Class -in @('dns', 'connect', 'tls', 'proxy') })
    if (-not $n) { Set-Stage $s 'SKIP' 'not tested' }
    elseif (-not $n.DnsOk) { Set-Stage $s 'FAIL' ('cannot resolve ' + $e.ApiHost + ': ' + $n.DnsError) 'dns' $nItems }
    elseif ($script:Native -and -not $n.TlsOk) {
        $cls = Get-Class @(Find-Codes $n.TlsError) $n.TlsError; if (-not $cls) { $cls = 'connect' }
        Set-Stage $s 'FAIL' ('cannot connect securely to ' + $e.ApiHost + ':443: ' + $n.TlsError) $cls $nItems
    } elseif ($n.Status -eq 0) {
        $cls = Get-Class @(Find-Codes $n.StatusText) $n.StatusText; if (-not $cls) { $cls = 'connect' }
        $via = if ($n.ViaUserProxy) { '; through the user''s proxy: ' + $n.ViaUserProxy } else { '' }
        if ($n.ViaUserProxy -and $n.ViaUserProxy -notmatch '^0 ') { $cls = 'proxy' }
        Set-Stage $s 'FAIL' ('no HTTP answer from ' + $n.Url + ' (proxy: ' + $Dev.WinHttpProxy + '): ' + $n.StatusText + $via) $cls $nItems
    } elseif ($null -ne $n.SkewMin -and (Abs1 $n.SkewMin) -ge 5) {
        Set-Stage $s 'WARN' ('the device clock is off by ' + $n.SkewMin + ' min against the backend') 'clock'
    } elseif ($wsn -and $script:Native -and -not $wsn.TlsOk) {
        Set-Stage $s 'WARN' ('the API answers, but the push host ' + $e.WsHost + ' is unreachable (' + $wsn.TlsError + '): admin pause/resume arrives only by polling') 'connect'
    } else {
        Set-Stage $s 'OK' ('API answers (HTTP ' + $n.Status + ' in ' + $n.Ms + ' ms, proxy: ' + $Dev.WinHttpProxy + ')')
    }
    $st += $s

    # 10. uploads accepted
    $s = New-Stage 10 'Uploads accepted by the backend'
    $s.LastGood = $EF.LastIngestOk
    $uItems = @(Get-EnvItems $e @('upload') 2 $script:T0.AddDays(-2))
    $tries = @($EF.Ingest | Sort-Object { $_.Time })
    $failedSince = @($tries | Where-Object { -not $EF.LastIngestOk -or $_.Time -gt $EF.LastIngestOk })
    if ($tries.Count -eq 0) {
        $sev = if ($userOn -and -not $paused -and $EF.State -eq 'Running') { 'WARN' } else { 'SKIP' }
        Set-Stage $s $sev ('no upload attempts in the agent log in the last ' + $Days + ' days') 'uploads' $uItems
    } elseif ($failedSince.Count -ge 3) {
        $l = $failedSince[-1]
        $cls = if ($l.Status -eq 401) { 'http-401' } elseif ($l.Status -eq 403) { 'http-403' } elseif ($l.Status -eq 404) { 'http-404' } elseif ($l.Status -eq 429) { 'http-429' } elseif ($l.Status -ge 500) { 'http-5xx' } elseif ($l.Status -ge 400) { 'http-4xx' } elseif ($l.Code) { Get-Class @($l.Code) '' } else { 'connect' }
        if (-not $cls) { $cls = 'connect' }
        $what = if ($l.Status) { 'HTTP ' + $l.Status } else { 'no answer' + $(if ($l.Code) { ' (' + (Get-CodeText $l.Code) + ')' } else { '' }) }
        Set-Stage $s 'FAIL' ($failedSince.Count.ToString() + ' upload attempts failed since the last accepted one (' + (Fmt-Time $EF.LastIngestOk) + '); latest: ' + $what) $cls $uItems
    } else {
        $n24 = @($okIngest | Where-Object { $_.Time -ge $script:T0.AddHours(-24) }).Count
        Set-Stage $s 'OK' ('last upload accepted ' + (Fmt-Age $EF.LastIngestOk) + ' (' + $n24 + ' accepted in 24 h)')
    }
    $st += $s

    $e.Stages = $st
    $e.Root = @($st | Where-Object { $_.Status -eq 'FAIL' }) | Select-Object -First 1
}

# What changed just before a stage broke.
function Get-Triggers { param($E, $LastGood, $FirstBad)
    $a = $null; $b = $null
    if ($LastGood) { $a = $LastGood.AddHours(-6); $b = $LastGood.AddMinutes(90) }
    if ($FirstBad) { if (-not $a -or $FirstBad.AddHours(-6) -lt $a) { $a = $FirstBad.AddHours(-6) }; if (-not $b -or $FirstBad.AddMinutes(10) -gt $b) { $b = $FirstBad.AddMinutes(10) } }
    if (-not $a) { return @() }
    $ref = if ($FirstBad) { $FirstBad } else { $LastGood }
    $kinds = @('install', 'policy', 'windows-update', 'boot', 'shutdown', 'logon', 'logoff', 'agent', 'intune', 'remediation', 'clock', 'version', 'network', 'service-state')
    return @($script:Changes | Where-Object { ($_.Env -eq $E.Name -or $_.Env -eq '*') -and $_.Time -ge $a -and $_.Time -le $b -and $kinds -contains $_.Kind } |
             Sort-Object @{ Expression = { (Abs1 ($_.Time - $ref).TotalMinutes) } } | Select-Object -First 8 | Sort-Object { $_.Time })
}

#==============================================================================
# 8. REPORT
#==============================================================================
$script:Lines = @()
Out-Head ('PiFocus DIAGNOSE  -  ' + $Dev.Computer + '  -  ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' (UTC' + $Dev.UtcOffset + ')')
Out-KV 'Script' $script:ScriptVersion
Out-KV 'Windows' $Dev.OS
Out-KV 'Device' ('{0}; serial {1}{2}' -f $Dev.Model, $Dev.Serial, $(if ($Dev.SerialPlaceholder) { ' (PLACEHOLDER - not a real serial)' } else { '' }))
Out-KV 'Signed-in user' $(if ($Dev.ConsoleUser) { '{0} (session {1}, screen {2}{3})' -f $Dev.ConsoleUser, $Dev.ConsoleSession, $Dev.ConsoleLock, $(if ($null -ne $Dev.IdleMin) { ', idle ' + $Dev.IdleMin + ' min' } else { '' }) } else { 'NOBODY is signed in at the console' })
Out-KV 'Run as' ('{0}{1}{2}' -f $Dev.RunAs, $(if ($Dev.Elevated) { ' (administrator)' } else { ' (NOT administrator: some checks were limited)' }), $(if ($Dev.LangMode -ne 'FullLanguage') { '; PowerShell ' + $Dev.LangMode } else { '' }))
Out-KV 'Management' ('Entra joined: {0}; domain joined: {1}; MDM: {2}' -f $Dev.AzureAdJoined, $Dev.DomainJoined, $(if ($Dev.MdmUrl) { 'yes (Intune)' } else { 'no' }))
Out-KV 'PiFocus installs found' $(if ($script:Installed.Count -gt 0) { ($script:Installed | ForEach-Object { $_.Name + ' (' + $_.F.Topology + ')' }) -join '; ' } else { 'NONE' })

#---------------------------------------------------------------- verdict
Out-Head 'VERDICT'
if ($script:Installed.Count -eq 0) {
    Out-Rep '  PiFocus is NOT installed on this device: no service, no program files, no desktop app.' 'Red'
    $lo = @($script:Envs | ForEach-Object { $_.F.Leftovers } | Where-Object { $_ })
    if ($lo.Count -gt 0) { Out-Rep ('  Leftovers of an earlier install: ' + ($lo -join ', ')) 'Yellow' }
    Out-Rep ('  FIX: install PiFocus (company device: assign the Intune app to this device or its user; personal device: install the PiFocus desktop app).') 'White'
}
$deviceNotes = @()
if ($Dev.TempProfile)    { $deviceNotes += ('Windows loaded a TEMPORARY profile for ' + $Dev.ConsoleUser + ': per-user data (device key, app) is missing in this session. Sign out and restart; if it stays temporary, the profile needs repair.') }
if ($Dev.CorruptProfile) { $deviceNotes += ('Windows marks the profile of ' + $Dev.ConsoleUser + ' as corrupted.') }
if ($null -ne $Dev.FreeGB -and $Dev.FreeGB -lt 1) { $deviceNotes += ('Only ' + $Dev.FreeGB + ' GB free on ' + $env:SystemDrive + ': logs and activity files cannot be written.') }
if ($Dev.PendingOurFiles.Count -gt 0) { $deviceNotes += ('A restart is pending that will replace or delete PiFocus files: ' + ($Dev.PendingOurFiles -join ', ')) }

foreach ($e in $script:Installed) {
    $EF = $e.F
    $r = $e.Root
    $ver = if ($EF.WsFile) { $EF.WsFile.Version } else { '?' }
    Out-Rep ''
    Out-Rep ('  [{0}]  {1}, {2}, version {3}' -f $e.Name.ToUpper(), $e.Service, $EF.Topology, $ver) 'Cyan'
    if (-not $r) {
        $warns = @($e.Stages | Where-Object { $_.Status -eq 'WARN' })
        if ($warns.Count -eq 0) { Out-Rep ('  WORKING: every step of the data path is fine; last upload accepted ' + (Fmt-Age $EF.LastIngestOk) + '.') 'Green' }
        else { Out-Rep ('  WORKING, with ' + $warns.Count + ' warning(s) below; last upload accepted ' + (Fmt-Age $EF.LastIngestOk) + '.') 'Yellow' }
        if ($EF.LastIngestOk) { Out-Rep '  If the dashboard still shows no data for this user, the data is reaching the backend: the cause is on the backend side (device/user mapping or reporting), not on this device.' 'Gray' }
    } else {
        Out-Rep ('  BROKEN AT STEP {0}: {1}' -f $r.N, $r.Title) 'Red'
        Out-Rep ('  PROBLEM : ' + $r.Summary) 'White'
        $whyLines = @($r.Why)
        foreach ($it in @($r.Items | Select-Object -First 6)) { $whyLines += (Format-ItemLine $it) }
        if ($r.N -in @(2, 3) -and $EF.Probe) { foreach ($p in @($EF.Probe | Where-Object { $_.Code -ne 0 } | Select-Object -First 3)) { $whyLines = @('load test now: Windows refuses to ' + $p.Kind + ' ' + $p.File + ': ' + (Get-CodeText $p.Code)) + $whyLines } }
        if ($r.Class -in @('policy-block', 'policy-risk')) {
            $uns = @($EF.Files | Where-Object { $_.Sig -ne 'Valid' } | ForEach-Object { $_.Name } | Select-Object -Unique)
            if ($uns.Count -gt 0) { $whyLines += ('not signed: ' + ($uns -join ', ')) }
            if ($Dev.CiEnforcing.Count -gt 0) { $whyLines += ('App Control policies enforced here: ' + (($Dev.CiEnforcing | ForEach-Object { $_.Name }) -join '; ')) }
            if ($Dev.SacOn) { $whyLines += 'Smart App Control is ON' }
            if ($Dev.AppLocker.Count -gt 0) { $whyLines += ('AppLocker: ' + ($Dev.AppLocker -join '; ')) }
        }
        if ($whyLines.Count -eq 0) { $whyLines += 'no error recorded anywhere for this step; the problem is the state shown above' }
        $first = $true
        foreach ($w in ($whyLines | Select-Object -Unique)) { Out-Rep ($(if ($first) { '  WHY     : ' } else { '            ' }) + $w) 'White'; $first = $false }
        # since when
        $firstBad = @($r.Items | Where-Object { $_.First -and (-not $r.LastGood -or $_.First -ge $r.LastGood.AddHours(-1)) } | Sort-Object { $_.First } | Select-Object -First 1)
        $fb = if ($firstBad.Count -gt 0) { $firstBad[0].First } else { $null }
        if ($r.N -eq 7 -and $EF.PipeChangedAt) { $fb = $EF.PipeChangedAt.ToLocalTime() }
        $sinceTxt = @()
        if ($r.LastGood) { $sinceTxt += ('last good ' + (Fmt-Time $r.LastGood) + ' (' + (Fmt-Age $r.LastGood) + ')') } else { $sinceTxt += ('no sign of this step working in the last ' + $Days + ' days') }
        if ($fb) { $sinceTxt += ('first failure ' + (Fmt-Time $fb)) }
        if ($EF.LastIngestOk -and $r.N -ne 10) { $sinceTxt += ('last data accepted by the backend ' + (Fmt-Time $EF.LastIngestOk)) }
        Out-Rep ('  SINCE   : ' + ($sinceTxt -join '; ')) 'White'
        $trig = @(Get-Triggers $e $r.LastGood $fb)
        $first = $true
        foreach ($c in $trig) { Out-Rep ($(if ($first) { '  CHANGED : ' } else { '            ' }) + (Fmt-Time $c.Time) + '  ' + $c.Text) 'Yellow'; $first = $false }
        if ($trig.Count -eq 0) { Out-Rep '  CHANGED : nothing recorded on the device around that time (installs, policies, updates, restarts, sign-ins were checked)' 'Gray' }
        # did an earlier version work here?
        $byVer = @($EF.Ingest | Where-Object { $_.Status -ge 200 -and $_.Status -lt 300 -and $_.Version } | Group-Object { $_.Version } | ForEach-Object { @{ Version = $_.Name; Last = ($_.Group | Sort-Object { $_.Time } | Select-Object -Last 1).Time } } | Sort-Object { $_.Last })
        $norm = { param($v) ([string]$v -replace '(\.0)+$', '') }
        if ($byVer.Count -gt 0 -and $ver -ne '?' -and (& $norm $byVer[-1].Version) -ne (& $norm $ver)) {
            Out-Rep ('  BEFORE  : version ' + $byVer[-1].Version + ' uploaded data on this device until ' + (Fmt-Time $byVer[-1].Last) + '; version ' + $ver + ' has no accepted upload here.') 'White'
        }
        Out-Rep ('  FIX     : ' + (Get-FixText $r.Class $e)) 'Green'
        if ($r.Class -in @('policy-block', 'policy-risk', 'av-block')) {
            Out-Rep '            Files (SHA256) for an allow rule or exclusion:' 'Green'
            foreach ($f in @($EF.Files | Where-Object { $_.Name -notmatch '^(?i)(msvcp|vcruntime|ucrtbase|concrt)' } | Sort-Object { $_.Path })) { Out-Rep ('              {0}  {1}  {2}' -f $f.Sha256, $f.Path, $f.Sig) 'Green' }
        }
    }
}
foreach ($n in $deviceNotes) { Out-Rep ''; Out-Rep ('  DEVICE  : ' + $n) 'Yellow' }

#---------------------------------------------------------------- data path table
foreach ($e in $script:Installed) {
    Out-Head ('DATA PATH  [' + $e.Name + ']')
    foreach ($s in $e.Stages) {
        $col = switch ($s.Status) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } default { 'DarkGray' } }
        Out-Rep ('  [{0,-4}] {1,2}. {2,-48} {3}' -f $s.Status, $s.N, $s.Title, $s.Summary) $col
    }
}

#---------------------------------------------------------------- everything else wrong
Out-Head 'ALL PROBLEMS FOUND (each with its reason and fix)'
$listed = @{}
foreach ($e in $script:Installed) {
    foreach ($s in @($e.Stages | Where-Object { $_.Status -in @('FAIL', 'WARN') -and $_ -ne $e.Root })) {
        Out-Rep ('  [{0}] step {1} {2}: {3}' -f $e.Name, $s.N, $s.Status, $s.Summary) $(if ($s.Status -eq 'FAIL') { 'Red' } else { 'Yellow' })
        foreach ($w in @($s.Why)) { Out-Rep ('      ' + $w) 'Gray' }
        foreach ($it in @($s.Items | Select-Object -First 3)) { Out-Rep ('      ' + (Format-ItemLine $it)) 'Gray'; $listed[$it.Key] = $true }
        Out-Rep ('      fix: ' + (Get-FixText $s.Class $e)) 'DarkGreen'
    }
    if ($e.Root) { foreach ($it in $e.Root.Items) { $listed[$it.Key] = $true } }
}
$recentAll = @($script:Items | Where-Object { -not $listed.ContainsKey($_.Key) -and $_.Sev -ge 2 -and $_.Last -and $_.Last -ge $script:T0.AddDays(-3) })
$recent = @($recentAll | Where-Object { -not $_.Recovered } |
            Sort-Object @{ Expression = { $_.Sev }; Descending = $true }, @{ Expression = { $_.Last }; Descending = $true } | Select-Object -First 40)
$healed = @($recentAll | Where-Object { $_.Recovered } | Sort-Object @{ Expression = { $_.Count }; Descending = $true } | Select-Object -First 15)
if ($recent.Count -gt 0) {
    Out-Sub 'Other errors and warnings in the last 3 days, still open (grouped; codes decoded by Windows)'
    foreach ($it in $recent) {
        $col = if ($it.Sev -ge 3) { 'Yellow' } else { 'DarkYellow' }
        Out-Rep ('  [{0}/{1}] {2}' -f $it.Env, $it.Stage, (Format-ItemLine $it)) $col
        if ($it.Detail) { Out-Rep ('        data: ' + (Short $it.Detail 200)) 'DarkGray' }
        if ($it.Class -and $script:Fix.ContainsKey($it.Class)) { Out-Rep ('        means: ' + $it.Class + ' - ' + (Short (Get-FixText $it.Class $null) 220)) 'DarkGray' }
    }
}
if ($healed.Count -gt 0) {
    Out-Sub 'Errors that cleared up by themselves (the same call or component worked again afterwards)'
    foreach ($it in $healed) {
        Out-Rep ('  [{0}/{1}] {2} - OK again {3}' -f $it.Env, $it.Stage, (Format-ItemLine $it), (Fmt-Time $it.Recovered)) 'DarkGray'
    }
}
if ($recent.Count -eq 0 -and -not ($script:Installed | Where-Object { $_.Stages | Where-Object { $_.Status -in @('FAIL', 'WARN') } })) { Out-Rep '  none' 'Green' }

#---------------------------------------------------------------- timeline
Out-Head ('TIMELINE (last ' + $Days + ' days, device time; repeated entries are merged)')
$tl = @($script:Changes | Where-Object { $_.Time -ge $script:Since -and $_.Kind -notin @('sleep', 'wake', 'service-state', 'network') })
foreach ($e in $script:Installed) {
    foreach ($s in $e.Stages) { if ($s.Status -eq 'FAIL') { foreach ($it in @($s.Items | Select-Object -First 3)) { if ($it.First) { $tl += @{ Time = $it.First; Env = $e.Name; Kind = 'problem'; Text = ('first: ' + (Short $it.Text 150) + $(if ($it.Count -gt 1) { ' (x' + $it.Count + ' until ' + (Fmt-Time $it.Last) + ')' } else { '' })) } } } } }
    if ($e.F.LastIngestOk) { $tl += @{ Time = $e.F.LastIngestOk; Env = $e.Name; Kind = 'good'; Text = 'last upload accepted by the backend' } }
    if ($e.F.LastReportWrite) { $tl += @{ Time = $e.F.LastReportWrite; Env = $e.Name; Kind = 'good'; Text = 'last daily report written' } }
}
$tl = @($tl | Sort-Object { $_.Time })
$merged = @()
foreach ($x in $tl) {
    $k = $x.Env + '|' + $x.Kind + '|' + (Get-Template $x.Text)
    $prev = if ($merged.Count -gt 0) { $merged[-1] } else { $null }
    if ($prev -and $prev.K -eq $k) { $prev.N++; $prev.Last = $x.Time; continue }
    $merged += @{ K = $k; Time = $x.Time; Last = $x.Time; N = 1; Env = $x.Env; Kind = $x.Kind; Text = $x.Text }
}
$shown = @($merged | Select-Object -Last 160)
if ($merged.Count -gt $shown.Count) { Out-Rep ('  (' + ($merged.Count - $shown.Count) + ' older entries not shown; all are in PiFocusDiag.zip)') 'DarkGray' }
foreach ($x in $shown) {
    $col = switch ($x.Kind) { 'problem' { 'Red' } 'good' { 'Green' } 'install' { 'Cyan' } 'policy' { 'Magenta' } 'intune' { 'Cyan' } 'agent' { 'Yellow' } default { 'Gray' } }
    $rep = if ($x.N -gt 1) { ' (x{0} until {1})' -f $x.N, (Fmt-Time $x.Last) } else { '' }
    Out-Rep ('  {0}  {1,-5} {2,-14} {3}{4}' -f (Fmt-Time $x.Time), $x.Env, $x.Kind, (Short $x.Text 170), $rep) $col
}
$sw = @($script:Changes | Where-Object { $_.Kind -in @('sleep', 'wake') }).Count
if ($sw -gt 0) { Out-Rep ('  (' + $sw + ' sleep/wake entries are left out of this list)') 'DarkGray' }

#---------------------------------------------------------------- details
Out-Head 'DETAILS'
Out-Sub 'Device'
Out-KV 'Last Windows start' (Fmt-Time $Dev.LastBoot)
Out-KV 'Time zone' ('{0} (UTC{1})' -f $Dev.TimeZone, $Dev.UtcOffset)
Out-KV 'Free disk space' ('{0} GB on {1}' -f $Dev.FreeGB, $env:SystemDrive)
Out-KV 'Pending restart' ('{0}{1}' -f $Dev.RebootPending, $(if ($Dev.PendingOurFiles.Count -gt 0) { '; PiFocus files waiting: ' + ($Dev.PendingOurFiles -join ', ') } else { '' }))
Out-KV 'Identity' ('serial {0}; Intune EntDMID {1}; Intune device id {2}; MachineGuid {3}' -f $Dev.Serial, $(if ($Dev.EntDmid) { $Dev.EntDmid } else { '-' }), $(if ($Dev.IntuneDmId) { $Dev.IntuneDmId } else { '-' }), $Dev.MachineGuid)
Out-KV 'Tenant' $Dev.TenantName
Out-KV 'PowerShell' ('{0}, {1}, this script runs in session {2}' -f $Dev.PSVersion, $Dev.LangMode, $Dev.OwnSession)
foreach ($s in $Dev.Sessions) { Out-KV ('Session ' + $s.Id) ('{0}\{1}  {2}  screen {3}{4}' -f $s.Domain, $s.User, $s.State, $s.Lock, $(if ($s.Id -eq $Dev.ConsoleSession) { '  <- console' } else { '' })) }
foreach ($g in @($Dev.Procs | Group-Object { $_.Path }, { $_.Session })) {
    $p = $g.Group[0]
    $pids = ($g.Group | ForEach-Object { $_.Pid }) -join ', '
    Out-KV ('Process ' + $p.Name) ('{0}pid {1}, session {2}, {3}, started {4}, {5}, env {6}' -f $(if ($g.Count -gt 1) { $g.Count.ToString() + ' processes, ' } else { '' }), $pids, $p.Session, $p.Owner, (Fmt-Time $p.Started), $p.Path, $(if ($p.Env) { $p.Env } else { '?' }))
}

Out-Sub 'Security'
Out-KV 'Smart App Control' $Dev.SmartAppControl
Out-KV 'App Control policies (enforced)' $(if ($Dev.CiPolicies.Count -gt 0) { ($Dev.CiPolicies | ForEach-Object { $_.Name + $(if ($_.Audit) { ' [audit]' } else { '' }) }) -join '; ' } else { 'none besides Windows'' own' })
foreach ($p in @($Dev.PolicyHistory | Where-Object { $_.Name -notmatch '^(Microsoft Windows|Windows )' } | Sort-Object { $_.First })) { Out-KV ('  policy ' + $p.Name) ('{0} {1}; last refreshed {2}' -f $(if ($p.AtLogStart) { 'active at least since' } else { 'first active' }), (Fmt-Time $p.First), (Fmt-Time $p.Last)) }
Out-KV 'AppLocker' $(if ($Dev.AppLocker.Count -gt 0) { ($Dev.AppLocker -join '; ') + ' (AppID service ' + $Dev.AppLockerSvc + ')' } else { 'not configured' })
Out-KV 'Antivirus' (($Dev.AvProducts -join ', ') + $(if ($Dev.Defender) { '; Defender ' + $Dev.Defender } else { '' }))
Out-KV 'Defender exclusions (PiFocus)' $(if ($Dev.DefenderExclusions.Count -gt 0) { $Dev.DefenderExclusions -join ', ' } else { 'none' })
Out-KV 'ASR rules in block mode' $Dev.AsrBlock
Out-KV 'Firewall' ('outbound default: {0}; rules blocking PiFocus: {1}' -f $Dev.FirewallOutbound, $(if ($Dev.FirewallBlocks.Count -gt 0) { $Dev.FirewallBlocks -join '; ' } else { 'none' }))

Out-Sub 'Network'
Out-KV 'Machine proxy (WinHTTP, used by the service)' $Dev.WinHttpProxy
Out-KV 'User proxy (browser)' $Dev.UserProxy
foreach ($n in $script:Net.Values) {
    Out-KV $n.Host ('DNS {0}; TCP+TLS {1} {2} ms {3}; HTTP {4} {5} ({6} ms); clock skew {7} min' -f $(if ($n.DnsOk) { $n.Dns } else { 'FAILED ' + $n.DnsError }), $(if ($n.TlsOk) { 'ok' } else { 'FAILED' }), $n.ConnectMs, $n.Protocol, $n.Status, $n.Body, $n.Ms, $n.SkewMin)
    if ($n.CertIssuer) { Out-KV '  certificate' ('{0}; issuer {1}; valid until {2}; chain: {3}' -f $n.CertSubject, $n.CertIssuer, $n.CertUntil, $n.Chain) }
    if ($n.TlsError) { Out-KV '  error' $n.TlsError 'Yellow' }
    if ($n.ViaUserProxy) { Out-KV '  through the user''s proxy' $n.ViaUserProxy }
}

foreach ($e in $script:Installed) {
    $EF = $e.F
    Out-Sub ('[' + $e.Name + '] service ' + $e.Service)
    Out-KV 'Command line' $EF.ImagePath
    Out-KV 'State' ('{0}, start type {1}{2}, account {3}, pid {4}, started {5}' -f $EF.State, $EF.StartMode, $(if ($EF.Delayed -eq 1) { ' (delayed)' } else { '' }), $EF.Account, $EF.SvcPid, (Fmt-Time $EF.SvcStarted))
    Out-KV 'Last exit code' (Get-CodeText $EF.ExitCode)
    Out-KV 'Recovery actions' (Short $EF.Failure 200)
    Out-KV 'Permissions (SDDL)' $EF.Sddl
    Out-KV 'Depends on' $(if ($EF.DependOn) { $EF.DependOn -join ', ' } else { '-' })
    if ($EF.Ifeo.Count -gt 0) { Out-KV 'Debugger/IFEO settings' ($EF.Ifeo -join '; ') 'Yellow' }
    Out-KV ('Named pipe \\.\pipe\' + $e.Pipe) $(if ($EF.PipeOk) { 'answers: ' + $EF.PipeRaw.Substring(3) } elseif ($EF.PipeError) { 'NO ANSWER: ' + $EF.PipeError } else { 'not checked' })
    Out-KV 'Pause event' $(switch ($EF.PauseEvent) { 1 { 'SIGNALED (paused)' } 0 { 'not signaled (tracking)' } default { if ($null -ne $EF.PauseEvent) { 'not present (' + (Get-CodeText (-1 * $EF.PauseEvent)) + ')' } else { 'not checked' } } })
    Out-KV 'Helper singleton' $(if ($EF.HelperMutex -eq 1) { 'held (a helper is running)' } elseif ($null -ne $EF.HelperMutex) { 'not present' } else { 'not checked' })
    Out-KV ('HKLM\' + $e.Hklm) (($EF.Hklm.Keys | ForEach-Object { $_ + '=' + (Short ([string]$EF.Hklm[$_]) 60) }) -join '; ')
    foreach ($u in @($EF.UserKeys)) { Out-KV ('  ' + (Split-Path $u.Profile -Leaf) + ' ' + $u.Key + '\' + $u.Name) $(if ($null -ne $u.Raw) { $u.Kind + ', ' + $u.Length + ' bytes (value hidden)' } else { Short ([string]$u.Value) 80 }) }
    if ($EF.Key) { Out-KV 'Device key check' ('{0}{1}' -f $(if ($EF.KeyReadable) { 'decrypted ' + $EF.KeyHow } elseif ($EF.KeyHow) { 'not decrypted: ' + $EF.KeyHow } else { 'not checked' }), $(if ($EF.KeyReadable -and -not $EF.KeyLooksValid) { '; the key is not in the id.secret form' } else { '' })) }
    if ($EF.Backend) { Out-KV 'Backend /agent/state' ('HTTP {0} {1} {2}' -f $EF.Backend.Status, $EF.Backend.Message, $EF.Backend.Device) }
    if ($EF.Identity) { Out-KV 'Agent identity source' ('{0} (at {1})' -f $EF.Identity.Source, (Fmt-Time $EF.Identity.Time)) }

    Out-Sub ('[' + $e.Name + '] files')
    foreach ($f in @($EF.Files | Sort-Object { $_.Dir }, { $_.Name })) {
        $flag = ''
        if ($f.Missing.Count -gt 0) { $flag += ' MISSING DLLs: ' + ($f.Missing -join ', ') }
        if ($f.Zone) { $flag += ' (' + $f.Zone + ', downloaded)' }
        $pr = @($EF.Probe | Where-Object { $_.File -eq $f.Path }) | Select-Object -First 1
        $pt = if ($pr) { if ($pr.Code -eq 0) { 'loads' } else { 'BLOCKED ' + $pr.Code } } else { '-' }
        Out-Rep ('    {0,-24} {1,-14} {2,10:N0} B  {3}  {4,-10} {5,-26} {6,-6} {7}  {8}{9}' -f $f.Name, $f.Version, $f.Size, (Fmt-Time $f.Written), $f.Sig, (Short $f.Signer 26), $f.Machine, $pt, $f.Dir, $flag) $(if ($flag -match 'MISSING' -or $pt -match 'BLOCKED') { 'Red' } else { 'Gray' })
        Out-Rep ('        sha256 ' + $f.Sha256) 'DarkGray'
    }
    foreach ($v in $EF.VersionFiles) { Out-KV ('version file ' + (Split-Path $v.Path -Leaf)) ('{0} ({1}, {2})' -f $v.Value, $v.Path, (Fmt-Time $v.Written)) }
    foreach ($m in $EF.ManifestCheck) { Out-KV ('manifest ' + (Split-Path $m.File -Leaf)) ('{0} vs {1} {2}' -f $(if ($m.Match) { 'matches' } else { 'DIFFERS' }), $m.Manifest, $m.Version) }
    foreach ($ai in $EF.AppInstalls) { Out-KV 'desktop app' ('{0} in {1} (written {2})' -f $ai.Version, $ai.Exe, (Fmt-Time $ai.Written)) }

    Out-Sub ('[' + $e.Name + '] agent activity')
    foreach ($svc in @($EF.Log.Keys)) {
        $LogInfo = $EF.Log[$svc]
        Out-KV ($svc + ' log') ('{0} lines in {1} files ({2:N1} MB); first {3}; last {4} ({5}); starts: {6}; versions: {7}' -f $LogInfo.Lines, $LogInfo.Files, ($LogInfo.Bytes / 1MB), (Fmt-Time $LogInfo.First), (Fmt-Time $LogInfo.Last), (Fmt-Age $LogInfo.Last), $LogInfo.Starts.Count, (($LogInfo.Versions.Keys | ForEach-Object { $_ + ' from ' + (Fmt-Time $LogInfo.Versions[$_]) }) -join ', '))
    }
    Out-KV 'Daily reports' ('{0} files in {1} days; last written {2}{3}' -f @($EF.Reports).Count, $Days, (Fmt-Time $EF.LastReportWrite), $(if ($EF.MissingDays.Count -gt 0) { '; weekdays with NO report: ' + ($EF.MissingDays -join ', ') } else { '' }))
    if ($EF.Today) { Out-KV 'Today' ('active {0:N0} min, idle {1:N0} min; apps {2:N0} min, idle/locked/sleep {3:N0} min' -f ($EF.Today.Active / 60), ($EF.Today.Idle / 60), ($EF.Today.RealApps / 60), ($EF.Today.NoneApp / 60)) }
    Out-Rep '    Backend calls (from the agent log):' 'Gray'
    foreach ($h in @($EF.Http.Values | Sort-Object { $_.Path }, { $_.Status })) {
        $col = if ($h.Status -ge 200 -and $h.Status -lt 300) { 'DarkGray' } else { 'Yellow' }
        $extra = ''
        if ($h.Msg) { $extra += ' - ' + $h.Msg }
        if ($h.Code) { $extra += ' - ' + (Get-CodeText $h.Code) }
        Out-Rep ('      {0,-6} {1,-34} {2,-9} x{3,-6} {4} .. {5}{6}' -f $h.Method, (Short $h.Path 34), $(if ($h.Status) { $h.Status } else { 'no answer' }), $h.Count, (Fmt-Time $h.First), (Fmt-Time $h.Last), $extra) $col
    }
    if ($EF.InstallRuns.Count -gt 0) {
        Out-Rep '    Install history (install.ps1):' 'Gray'
        foreach ($ir in @($EF.InstallRuns | Select-Object -Last 10)) { Out-Rep ('      {0}  {1}  {2}' -f (Fmt-Time $ir.Time), $ir.Version, $(if ($ir.Ok) { 'installed OK' } else { 'did NOT finish' })) $(if ($ir.Ok) { 'DarkGray' } else { 'Yellow' }) }
    }
}

if ($Dev.Ime.Count -gt 0) {
    Out-Sub 'Intune Management Extension (PiFocus app lines)'
    foreach ($x in @($Dev.Ime | Select-Object -Last 40)) { Out-Rep ('    {0}  {1}' -f (Fmt-Time $x.Time), (Short $x.Text 220)) 'DarkGray' }
}
if ($Dev.Wer.Count -gt 0) {
    Out-Sub 'Crash reports (Windows Error Reporting)'
    foreach ($w in @($Dev.Wer | Sort-Object { $_.Time } | Select-Object -Last 20)) { Out-Rep ('    {0}  {1} {2} {3}: {4} {5} code 0x{6} offset 0x{7}' -f (Fmt-Time $w.Time), $w.Type, $w.App, $w.AppVer, $w.Module, $w.ModVer, $w.Code, $w.Offset) 'Yellow' }
}

Out-Sub 'What this run could not check'
if ($script:Gaps.Count -eq 0) { Out-Rep '    nothing: every check ran' 'DarkGray' }
foreach ($g in $script:Gaps) { Out-Rep ('    ' + $g) 'DarkYellow' }
Out-KV 'Event logs read' ('{0} logs, {1} entries naming PiFocus' -f $Dev.EventLogsRead, $Dev.EventsMatched)
Out-KV 'Run time' ('{0:N0} s' -f ((Get-Date) - $script:T0).TotalSeconds)
foreach ($t in $script:Timing) { Out-Rep ('    ' + $t) 'DarkGray' }

#==============================================================================
# 9. SAVE, ZIP, UPLOAD
#==============================================================================
$outPath = $null
$outDir = $null
foreach ($dir in @('C:\pifocus', 'C:\ProgramData\pifocus', (Join-Path ([string]$env:USERPROFILE) 'Desktop'), $env:TEMP)) {
    if (-not $dir) { continue }
    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        $cand = Join-Path $dir 'PiFocusDiag.logs'
        $script:Lines | Out-File -FilePath $cand -Encoding utf8 -Force -ErrorAction Stop
        $outPath = $cand; $outDir = $dir
        break
    } catch { continue }
}

# Evidence bundle: what was read, without activity contents or keys.
$zipPath = $null
if ($outDir -and -not $NoZip) {
    try {
        $stageDir = Join-Path $env:TEMP ('PiFocusDiag-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
        Copy-Item -LiteralPath $outPath -Destination (Join-Path $stageDir 'PiFocusDiag.logs')
        foreach ($e in $script:Installed) {
            $ed = Join-Path $stageDir $e.Name
            New-Item -ItemType Directory -Path $ed -Force | Out-Null
            $ld = $e.F.LogDir
            if ($ld -and (Test-Path -LiteralPath $ld)) {
                New-Item -ItemType Directory -Path (Join-Path $ed 'debugLogs') -Force | Out-Null
                foreach ($f in @(Get-ChildItem -LiteralPath $ld -Filter '*.json' -File | Where-Object { $_.LastWriteTime -ge $script:Since })) {
                    $txt = Read-Text $f.FullName
                    $txt = [regex]::Replace($txt, '"(requestBody|responseBody)":"(?:[^"\\]|\\.)*"', '"$1":"<removed>"')
                    $txt = Hide-Secrets $txt
                    Set-Content -LiteralPath (Join-Path $ed ('debugLogs\' + $f.Name)) -Value $txt -Encoding UTF8
                }
            }
            foreach ($lf in @($e.F.MaintLogs) + @($e.F.AppLogs)) {
                if ($lf -and (Test-Path -LiteralPath $lf)) {
                    $name = (($lf -replace '^[A-Za-z]:\\', '') -replace '[\\/:]', '_')
                    Set-Content -LiteralPath (Join-Path $ed $name) -Value (Hide-Secrets (Read-Text $lf)) -Encoding UTF8
                }
            }
        }
        foreach ($w in $Dev.Wer) { $wf = Get-ChildItem -LiteralPath $w.Path -Filter '*.wer' -File -ErrorAction SilentlyContinue | Select-Object -First 1; if ($wf) { Copy-Item -LiteralPath $wf.FullName -Destination (Join-Path $stageDir ('WER_' + (Split-Path $w.Path -Leaf) + '.wer')) -ErrorAction SilentlyContinue } }
        ($script:Items | Sort-Object { $_.Last } | ForEach-Object { $it = $_; (@('Env', 'Stage', 'Sev', 'Class', 'Source', 'Count', 'First', 'Last', 'Text', 'Detail') | ForEach-Object { '{0,-7}: {1}' -f $_, $it[$_] }) -join "`r`n"; '' }) | Out-File (Join-Path $stageDir 'all-findings.txt') -Encoding utf8
        ($script:Changes | Sort-Object { $_.Time } | ForEach-Object { '{0}  {1,-5} {2,-14} {3}' -f $_.Time.ToString('yyyy-MM-dd HH:mm:ss'), $_.Env, $_.Kind, $_.Text }) | Out-File (Join-Path $stageDir 'all-changes.txt') -Encoding utf8
        ($Dev.Ime | ForEach-Object { '{0}  {1}  {2}' -f (Fmt-Time $_.Time), $_.File, $_.Text }) | Out-File (Join-Path $stageDir 'intune-lines.txt') -Encoding utf8
        $zipPath = Join-Path $outDir 'PiFocusDiag.zip'
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
        Compress-Archive -Path (Join-Path $stageDir '*') -DestinationPath $zipPath -Force
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    } catch { $zipPath = $null; Write-Host ('Evidence zip not written: ' + $_.Exception.Message) -ForegroundColor Yellow }
}

Write-Host ''
if ($outPath) {
    Write-Host ('Report saved to : ' + $outPath) -ForegroundColor Green
    if ($zipPath) { Write-Host ('Evidence (zip)  : ' + $zipPath) -ForegroundColor Green }
} else {
    Write-Host 'Could not write the report anywhere (C:\pifocus, C:\ProgramData\pifocus, Desktop, TEMP). Copy the text above.' -ForegroundColor Yellow
}

# Upload the report to the backend (3-call contract; best effort).
#   1) POST /diagnostics/upload-url  -> reportId + presigned uploadUrl + mimeType
#   2) PUT the file to uploadUrl     (Content-Type must equal mimeType)
#   3) POST /diagnostics/{id}/uploaded
# IT reads it back with GET /diagnostics?identifier=<serial or Intune device id>.
if ($outPath -and -not $NoUpload) {
    $serial = if ($Dev.Serial -and -not $Dev.SerialPlaceholder) { $Dev.Serial } elseif ($Dev.Serial) { $Dev.Serial } else { $null }
    $dmId = $Dev.IntuneDmId
    if (-not $serial -and -not $dmId) {
        Write-Host 'Not uploaded: this device has no serial number and no Intune device id. Send the report file instead.' -ForegroundColor Yellow
    } else {
        try {
            try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
            $base = 'https://' + $script:DiagUploadHost + $script:ApiPrefix + '/diagnostics'
            $agentVersion = $null
            $anyWs = @($script:Installed | Where-Object { $_.F.WsFile } | Select-Object -First 1)
            if ($anyWs.Count -gt 0) { $agentVersion = $anyWs[0].F.WsFile.Version }
            $slot = @{ deviceName = $env:COMPUTERNAME; fileSize = [int](Get-Item -LiteralPath $outPath).Length; capturedAt = (Get-Date).ToUniversalTime().ToString('o') }
            if ($serial) { $slot.serialNumber = $serial }
            if ($dmId) { $slot.intuneDmId = $dmId }
            if ($agentVersion) { $slot.agentVersion = [string]$agentVersion }
            $ticket = Invoke-RestMethod -Method Post -Uri ($base + '/upload-url') -ContentType 'application/json' -Body ($slot | ConvertTo-Json -Compress) -TimeoutSec 60 -ErrorAction Stop
            $td = if ($ticket.data) { $ticket.data } else { $ticket }
            if (-not $td.uploadUrl -or -not $td.reportId) { throw 'upload-url answer has no uploadUrl / reportId' }
            $ctype = if ($td.mimeType) { [string]$td.mimeType } else { 'text/plain' }
            Invoke-WebRequest -Method Put -Uri $td.uploadUrl -InFile $outPath -ContentType $ctype -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop | Out-Null
            Invoke-RestMethod -Method Post -Uri ('{0}/{1}/uploaded' -f $base, $td.reportId) -TimeoutSec 60 -ErrorAction Stop | Out-Null
            $idUsed = if ($serial) { $serial } else { $dmId }
            Write-Host ('Report uploaded : reportId ' + $td.reportId + ' (IT reads it with GET ' + $script:ApiPrefix + '/diagnostics?identifier=' + $idUsed + ')') -ForegroundColor Green
        } catch {
            Write-Host ('Report NOT uploaded: ' + $_.Exception.Message + '. Send ' + $outPath + ' instead.') -ForegroundColor Yellow
        }
    }
}
