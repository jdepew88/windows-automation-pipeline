# Windows Update engine 2.5.0 and Retry Windows Update 1.3.0

Engine: `src/engine/windows-update/scripts/WindowsUpdateEngine.ps1` (installed to
`C:\ProgramData\WindowsDeploymentBuilder\Updates`). Recovery tool:
`src/engine/windows-update/scripts/Invoke-WindowsUpdateRetry.ps1` (in the deployment package, the
Windows Update assets and the standalone `windows-update-recovery.zip`). The Windows Update engine is
not part of the signed application engine.

Engine 2.4.0 ran on hardware in deployment 6. Engine 2.5.0 (its refinements, see
[deployment-6/windows-update-findings.md](../deployment-6/windows-update-findings.md)) is verified by
simulation only (`tests/powershell/WindowsUpdateLifecycle.Tests.ps1`, `Engine.Tests.ps1`,
`UpdateRetry.Tests.ps1`).

## Engine 2.5.0 (after deployment 6)

- **Cumulative record.**
  - When the stage is launched again in the same deployment (the orchestrator's re-check,
    `Resume-Deployment -RestartStage`, a recovery), the new run continues the earlier record.
  - `Install-UpdateEngine.ps1` keeps the earlier state as `Updates\previous-state.json`. The engine
    imports it when `packageId|initializedUtc` of `state\deployment.json` matches.
  - These are cumulative, and every record carries its `run`: `installed[]`, `restarts[]`,
    `passes[]`, `searches[]`, the ledger, `reboots` and `starts`.
  - `result.json` adds `run`, `runStartedUtc`, `runs[]`, `counts.installedThisRun`, `counts.runs`
    and `earlierRunFailures[]`.
  - A continued run skips the initial delay. `carryOverRuns = false` turns this off.
- **Settings refresh.**
  - The scan is requested without waiting at the first empty search of the final verification.
  - Afterwards the engine checks for at most `settingsRefreshMinutes` (3, was 15), polling every
    `settingsRefreshPollSeconds` (10).
  - When the orchestrator's last scan is newer than the last installation (and at most
    `settingsRefreshFreshMinutes`, 180, old), the status is `AlreadyCurrent`: no request, no wait.
  - `settingsRefresh.status` is `Confirmed`, `AlreadyCurrent`, `Unconfirmed`, `Refused` or
    `NotAvailable`.
- **`verificationStatus`** reports `wuaVerification`, `settingsRefresh`, `remainingApplicable` and
  `pendingRestart` separately. `fullyVerified` is true only when all four are good.
- **`timings`** (seconds): per run, in total, per pass and per search. They cover searching,
  downloading, installing, the install lock, Windows servicing, confirmation, verification, the
  Settings refresh, restarts (request to resume), idle monitoring, the initial delay and the network
  wait.
- **Orchestrator re-check** (`Step-WddUpdateRecheck`):
  - Definition updates alone never relaunch the stage (`DefinitionUpdatesOnly`, informational).
  - An `untilFinalization` result whose final verification completed is reported, never relaunched
    (`Remaining`).

## Driver policies (`windowsUpdate.drivers` → `config.json › drivers`)

| Profile value | Label | What WDB's own searches do |
| --- | --- | --- |
| `resolveMissing` | Resolve missing and necessary drivers — recommended | Search includes drivers. A driver is installed only when its `DriverHardwareID` matches a hardware or compatible ID of a **present** device (`Win32_PnPEntity`, read-only) that has a problem code (28, 1, 10, 18, 31, 37, 39, 43 …), is an unknown device, or runs on a generic fallback driver (Microsoft Basic Display Adapter / Basic Render, Standard VGA, an inbox "Standard"/"Generic" driver of the display, system, storage, net or media class). Optional (BrowseOnly) drivers are allowed for those devices, whatever "optional updates" says. Every other driver is recorded as `excluded: policy resolveMissing (…)` with its device. |
| `include` | All applicable Windows Update drivers | Every driver Windows Update offers, optional ones included. An offered replacement is not necessarily newer or better than a working driver. |
| `exclude` | Windows native behavior only | `Type='Software'` is added to the search; Plug and Play and Windows' own servicing are unchanged. |
| `followPolicy` | Follow the Windows Update driver setting | `include` while "Do not include drivers with Windows quality updates" is off, `exclude` while it is on. |

`resolveMissing` and `include` are rejected together with `updates.excludeDrivers = true`: that policy
(`ExcludeWUDriversInQualityUpdate`, written during specialize) hides drivers from the Windows Update
Agent. The separate driver engine (`drivers.enabled`) stays off.

Order of the passes: **A** servicing prerequisites → **M** missing and necessary drivers (net,
display, system/chipset, storage, audio, other; one driver per installation call) → **B** normal
updates → **C** optional updates, previews and other drivers → **D** final verification.

Not treated as a missing driver: disabled devices (22, 29), devices that are not present (24, 45, or
`Present = false`), devices waiting for a restart (14), and USB descriptor/reset failures
(`USB\DEVICE_DESCRIPTOR_FAILURE` …), which are hardware or cabling problems.

## Lifecycle (`windowsUpdate.lifecycle`)

- `singleRun`: as engine 2.3.0. The stage finishes when a search finds nothing more to install
  (confirmation search, Settings refresh, verification).
- `untilFinalization` (new profiles): the stage is never final because one search was empty.
  - It enters **Monitoring** (`status.json` phase `Monitoring`) and searches again in four cases:
    - after a restart (`afterRestart`);
    - when the devices that need a driver change (`afterDriverChange`);
    - every `recheckIntervalHours` (`scheduled`);
    - at finalization (`final`).
  - Runs between searches, started by the task's startup and hourly triggers, only check the
    finalize signal and the devices, and write a heartbeat. They make no Windows Update search.
  - `maxRuntimeHours` counts only time spent searching and installing.
  - Monitoring ends:
    - when the finalize signal arrives;
    - or after `maxMonitoringHours`, 168 h, the length of the task's hourly trigger. The engine then
      finalizes by itself, with `finalization.by = engine`.

An empty search is reported as "No additional applicable updates were found during this search".
It never means that nothing can become applicable.

## Files

| File | Written by | Content |
| --- | --- | --- |
| `state\windows-update.ready.json` | engine | `{ writtenUtc, reason, driversInstalled, devicesStillMissing, degraded, engineVersion, lifecycle }`. Written once, after readiness, pass A and pass M, in both lifecycles. It is also written, with `degraded: true`, when the engine is offline, hits an engine error or ends early. |
| `state\finalize-requested.json` | orchestrator | `{ requestedUtc, by, reason }` |
| `state\restart-requests\windowsUpdate.json` | engine (`restartOwner = orchestrator`) | `{ owner: "windowsUpdate", reason, requestedUtc, bootTimeUtc, resume: "search" }` |
| `Updates\status.json` | engine | `phase`, `lifecycle`, `currentActivity`, `heartbeatUtc`, `lastSearchUtc`, `lastSuccessfulSearchUtc`, `nextSearchUtc`, `lastProgressUtc`, `counts { installed, drivers, optional, previews, excludedByPolicy, failed, unresolved, searches }`, `pendingRestart`, `finalVerification`, `hardware`, `searches` (last 10) |
| `Updates\result.json` | engine, final states only | 2.3.0 fields plus `lifecycle`, `lifecycleMode`, `finalVerification`, `finalization`, `searches[]`, `readyMarker`, `hardware`, `driverDecisions[]`, `policy.lifecycle` |

`hardware.state` is one of:

- `NoDeviceNeedsADriver`;
- `DevicesStillNeedDrivers` (with the devices);
- `InventoryUnavailable`;
- `NotChecked`.

An empty driver search is never reported as complete hardware health.

## Retry Windows Update (`Invoke-WindowsUpdateRetry.ps1`, tool 1.3.0)

Run from an elevated Windows PowerShell 5.1 in the folder that holds the tool and the engine. The
modes `Status`, `Scan`, `ExportDiagnostics` and `HealthAudit` are read-only. Tool 1.3.0: for an engine
2.5.0 result, `Status` also shows:

- the number of runs of the stage;
- the verification parts;
- the time by activity.

```powershell
# Readiness, the original result, earlier retries, devices with problems or the Basic Display Adapter
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode Status

# Read-only search: what would be installed (by pass), the device each driver is for,
# and the devices still needing a driver
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode Scan
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode Scan -DriverPolicy include

# Windows updates only (no drivers)
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryUpdates -Wait

# Drivers for devices that need one, optional driver updates included (default -DriverPolicy resolveMissing)
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryDrivers -Wait

# Every applicable Windows Update driver
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryDrivers -DriverPolicy include -Wait

# Everything the deployment's policy allows (its driver policy unless -DriverPolicy is given)
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryAll -Wait

# A new run instead of resuming an unfinished one of the same kind
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryDrivers -Fresh -Wait

# ZIP with logs, results, history, devices and the before/after comparison (desktop or -OutputPath)
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode ExportDiagnostics

# The read-only health audit
powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode HealthAudit
```

Add `-Json` to `Status` or `Scan` for machine-readable output.

Recovery results stay apart from the deployment's results:

- Every retry is its own single run (`lifecycle = singleRun`) with its own folder
  `C:\ProgramData\WindowsDeploymentBuilder\UpdateRetry\<runId>\` (config, state, status, result,
  log).
- It has its own marker `state\windows-update-retry.done` and its own task
  `\WindowsDeploymentBuilder\WindowsUpdateRetry`.
- Every search record in its `result.json` has `reason: "recovery"`.
- A retry never writes the deployment's `Updates\*`, the ready marker or a restart request. It
  restarts the computer itself, with the usual warning.
