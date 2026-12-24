# PiFocus Agent — Intune Proactive Remediation

A **detect + remediate** script pair that keeps the PiFocus Windows service actually
*running* on company devices. It is deployed through **Intune → Devices → Remediations**
(Proactive Remediations), separately from the Win32 app in the repo root — no app
repackage or version bump is needed to ship or update it.

## Why this exists
The Win32 app's own `detect.ps1` only checks that the right `version.txt` is on disk; by
design it ignores whether the service is running. So a device whose service has been
stopped (or whose main loop is wedged) for days still reports *installed*, and Intune never
fixes it — meanwhile the helper keeps the last lock state it saw and the user books **0%
active / inactive**. This pair closes that gap.

| File | Role | Changes the device? |
|---|---|---|
| `Detect-PiFocusAgent.ps1` | Read-only health check. Exit **1** = problem found (Intune then runs remediate); exit **0** = healthy, not installed, or an install is in progress. | No |
| `Remediate-PiFocusAgent.ps1` | Repairs only what's broken; a healthy device is left untouched. Exit **0** = service Running at the end. | Yes |

## What it checks / fixes
1. **StartMode → Auto** (what `install.ps1` sets).
2. **SCM recovery re-armed** to exactly `install.ps1`'s policy — `reset= 86400
   actions= restart/5000/restart/10000/restart/30000` — **plus `failureflag 1`**, so an
   *error* stop (not just a crash) is also restarted. `install.ps1` sets the flag itself
   since 1.3.0; devices installed by older packages only get it from this remediation.
3. **Service not Running** → starts it (kills a leftover `WindowService.exe` holding the
   pipe first; retries once).
4. **Service Running but wedged** → if the console user has had no `HelperService.exe` for
   10+ min (re-checked after 60 s), restarts the service.

It deliberately does **not** touch `HelperService.exe` (it reconnects itself), the pause
state (`HKLM\SOFTWARE\PiFocus\TrackingEnabled` is re-applied on start), or a missing service
registration (that's `install.ps1`'s job — reinstall the app instead).

Both **prod** and **stage** agents are discovered and handled automatically from the
services/folders that exist; nothing is hard-configured.

## Deploy in Intune
**Devices → Remediations → Create script package**
- **Detection script file:** `Detect-PiFocusAgent.ps1`
- **Remediation script file:** `Remediate-PiFocusAgent.ps1`
- **Run this script using the logged-on credentials:** **No** (runs as SYSTEM — the service
  SDDL only lets SYSTEM/Administrators start it)
- **Enforce script signature check:** No (unless you sign them)
- **Run script in 64-bit PowerShell:** **Yes**
- **Assignment → Schedule:** **Hourly** (the intended cadence)
- Assign to the device group that has the PiFocus app.

## Logs
Each run appends to `C:\ProgramData\PiFocus\Logs\Remediation.log` (next to `Install.log`;
`…\PiFocusStage\Logs\` for stage), rotated at 1 MB. Detection output also shows in the
Intune remediation report per device.

## The installer's own check task
`install.ps1` also registers a scheduled task, "PiFocus Service Check". It starts a service
that is not running, every 10 minutes and after every unlock. This pair is still the only
thing that repairs a disabled start mode, cleared recovery actions or a wedged main loop,
and the only one that helps devices installed by a package without the task.

## Agent 1.3.1
The pair works unchanged with the 1.3.1 agent; there is no need to re-upload it for 1.3.1.
- `install.ps1` sets `failureflag 1` itself since 1.3.0, so the flag check only fires on
  devices installed by older packages (or where something cleared it).
- The 1.3.1 service exits on a real main-loop stall so that SCM restarts it, and it ignores
  sleep/standby. The restart actions this pair keeps armed are what bring it back.
- A device the backend reports as unassigned (401) keeps its service and helper running
  with tracking paused. The pair leaves it alone, which is correct: assigning the device in
  the admin panel resumes it. `diagnose.ps1` explains that state.
