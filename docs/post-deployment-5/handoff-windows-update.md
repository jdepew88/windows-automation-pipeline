# Handoff: Agent 1, Windows Update and driver acquisition

- Branch: `feature/pd5-windows-update`, based on `054694a`.
- Versions:
  - Windows Update engine **2.3.0 → 2.4.0**. Not signed and not part of the application engine.
  - Retry Windows Update tool **1.1.0 → 1.2.0**.
- User documentation with the exact commands: `docs/post-deployment-5/windows-update.md`.

Evidence:

- **Deployment 5:** the figures are reported by the owner and not re-verified. The logs are not on
  this computer.
- **Deployment 4:** its report, `deployment-report.txt`, was read read-only, as supporting evidence
  only.
  - The run used `drivers = include`.
  - The WDB search offered 11 drivers. They covered:
    - Intel chipset: SMBus A123, PMC A121, root ports;
    - Intel I219-V network;
    - Realtek USB WLAN.
  - The same search offered no NVIDIA display driver.
  - The only device left with a problem was a USB `DEVICE_DESCRIPTOR_FAILURE` (Code 43).
  - Nothing from that report is copied into the repository. The fixtures use generic IDs.

## What changed

1. **Driver policy `resolveMissing`** (engine, contract §2.3). These functions are in
   `WindowsUpdateEngine.ps1`:
   - `Get-WduPnpDevices`: reads `Win32_PnPEntity` and `Win32_PnPSignedDriver` (provider),
     read-only. It returns `$null` when the inventory fails.
   - `Get-WduDeviceNeed`: one of `problem`, `unknown`, `generic`, `absent` or working.
   - `Add-WduDriverMatches`: matches `DriverHardwareID` against the device's hardware and
     compatible IDs, case-insensitive.
   - `Test-WduNeededDriver`.
   - The new **pass M** runs between A and B, sorted net → display → system → storage → audio →
     other (stable within a class).
   - Optional (BrowseOnly) drivers are allowed for devices that need them, even when
     `optionalUpdates = skip`.
   - Exclusions use these reasons:
     - `excluded: policy resolveMissing (device has a working driver)`;
     - `excluded: policy resolveMissing (no present device has this hardware ID; drivers for absent hardware are never installed)`;
     - `excluded: policy resolveMissing (the device inventory could not be read)`.
   - Each exclusion carries the device (`match`).
   - Every offered driver is in `driverDecisions[]`.
   - Only `exclude` adds `Type='Software'`.
   - `include` now installs optional drivers whatever `optionalUpdates` says (contract §1).
   - A USB descriptor or reset failure (`USB\DEVICE_DESCRIPTOR_FAILURE` and similar) is not
     treated as a missing driver. This is from the deployment 4 evidence.
2. **Ready marker** `state\windows-update.ready.json` (§2.2):
   - It is written once, when pass A and pass M have nothing left to install, in both lifecycles.
   - It is also written with `degraded: true` in these cases:
     - offline after the first network wait;
     - an unhandled engine error (`Error` outcome);
     - any final state reached before the marker.
   - Fields: `writtenUtc, reason, driversInstalled, devicesStillMissing, degraded, engineVersion, lifecycle`.
     - `devicesStillMissing` is `null` when the inventory failed.
   - Normal reason: `prerequisites and missing drivers handled`.
   - `Install-UpdateEngine.ps1` deletes an old ready marker and an old `windowsUpdate.json`
     restart request on a new installation.
3. **Lifecycle `untilFinalization`** (§2.1, §2.4, §2.5):
   - An empty search leads to `Enter-WduMonitoring`. Its status phases are `UpToDate`, then
     `Monitoring`. The stage is not final, no `result.json` is written and the task is kept.
   - `Get-WduRunDecision` decides each run:
     - **finalize signal:** start finalization;
     - **monitoring limit:** after `maxMonitoringHours` (168 h), the engine finalizes itself, with
       `by: engine`;
     - **new boot:** search with reason `afterRestart`;
     - **device signature changed:** search with reason `afterDriverChange`;
     - **`now >= nextSearchUtc`:** search with reason `scheduled`;
     - **otherwise:** heartbeat only. No WUA search and no network wait.
   - Search records live in `state.searches` (the last 100) and in `result.searches`. The last 10
     are also in `status.searches`.
   - Reasons:
     - `initial`: the first search;
     - `readiness`: a readiness retry;
     - `afterInstall` or `afterDriverChange`: after an install round;
     - `afterRestart`;
     - `scheduled`;
     - `final`;
     - `recovery`: retry tool runs, forced through `config.searchReason`.
   - Search failures after readiness:
     - **bounded backoff:** 15, 30, 60 min …, at most `recheckIntervalHours`;
     - **outcome:** the run returns `Monitoring`, and no update attempt is used;
     - **during finalization:** after `maxSearchFailureRuns` (3) failing runs the stage ends
       `Failed`.
   - `maxRuntimeHours` counts `state.activeSeconds`: time in runs that searched or installed.
     Before the first successful search it still counts wall-clock time, so `Offline` behaves as
     before.
   - Finalization follows the contract steps:
     1. the final search;
     2. the installs;
     3. a restart request;
     4. `afterRestart` search, confirmation search, Settings refresh, verification;
     5. `Complete-Wdu` (`finalization.status = Completed`).
   - `singleRun` runs the same code path as 2.3.0. Its search records, ready marker and telemetry
     are new.
4. **Restart requests** (§4):
   - With `restartOwner = orchestrator`, `Request-WduReboot` calls `Request-WduOrchestratorRestart`.
     The `maxReboots` check still happens first. The order is:
     1. Save `state.pendingRestart`.
     2. Write `state\restart-requests\windowsUpdate.json`.
     3. Set phase `WaitingForRestart` (lifecycle `RestartRequired`).
     4. Return `WaitingForRestart`.
   - It takes no install lock, writes no `restart-pending.json` and never calls `shutdown.exe`.
   - A later run in the same boot only waits.
   - In a new boot the engine does three things:
     - increments `reboots`;
     - deletes its own request if it carries an older `bootTimeUtc`;
     - searches with reason `afterRestart`.
5. **Install lock:**
   - Downloads and searches run without the lock.
   - The servicing-idle check runs first, then `Enter-WdbInstallLock` is taken per installation
     batch and released after it.
   - When the lock cannot be taken, the untried attempts are given back. Attempt records created
     only for that round are removed. The outcome is `WaitingForLock` (as before).
6. **Telemetry:**
   - `status.json` adds these fields:
     - `lifecycle`, `lifecycleMode`, `currentActivity`, `heartbeatUtc`;
     - `lastSearchUtc`, `lastSuccessfulSearchUtc`, `nextSearchUtc` (only while monitoring),
       `lastProgressUtc`;
     - `counts { installed, drivers, optional, previews, excludedByPolicy, failed, unresolved, searches }`.
       `failed` means still being retried; `unresolved` means given up.
     - `pendingRestart`, `finalVerification`, `readyMarkerWritten`, `hardware`, `searches`.
   - `result.json` adds these fields:
     - `lifecycle`, `lifecycleMode`, `finalVerification`, `finalization`;
     - `searches`, `readyMarker`, `hardware`, `driverDecisions`;
     - `counts.{drivers, optional, previews, excludedByPolicy, unresolved, searches}`;
     - `policy.{lifecycle, recheckIntervalHours, restartOwner}`.
   - `hardware.state` is one of `NoDeviceNeedsADriver`, `DevicesStillNeedDrivers`,
     `InventoryUnavailable` or `NotChecked`. An empty driver search is never reported as complete
     hardware health.
7. **Retry tool 1.2.0:**
   - `-DriverPolicy resolveMissing|include`:
     - RetryDrivers defaults to `resolveMissing` and always considers optional drivers.
     - RetryAll follows the deployment's driver policy unless `-DriverPolicy` is given.
   - Retry runs are `singleRun`, `readyMarker = 'none'`, `restartOwner = ''`,
     `searchReason = 'recovery'`. They use their own folder and marker (as before).
   - Status lists display adapters on the Microsoft Basic Display Adapter (`kind = genericDriver`)
     and advises RetryDrivers.
   - Scan prints the device for each driver and the devices that still need a driver.
8. **TypeScript side:**
   - `src/engine/windows-update/index.ts`:
     - new constants `READY_MARKER`, `FINALIZE_SIGNAL`, `RESTART_REQUESTS_DIR`,
       `MAX_MONITORING_HOURS`;
     - `LIMITS.recheckIntervalHours [1,12]`;
     - the `EngineConfig` fields;
     - `restartOwner: 'orchestrator'` **only** when `lifecycle === 'untilFinalization'`.
   - `src/features/windows-update/index.ts`:
     - the 4-choice Drivers radio, with resolveMissing first;
     - `windowsUpdate.lifecycle` (advanced: false);
     - `windowsUpdate.recheckIntervalHours` (advanced, visible with untilFinalization);
     - the resolveMissing/include conflict with `updates.excludeDrivers`.
   - `src/features/updates/index.ts`: the excludeDrivers description names the conflict.
   - The driver engine (`DriverEngine.ps1`, `drivers/index.ts` README) treats `resolveMissing` as
     "Windows Update may install drivers". This is a three-line change with no version bump. The
     driver engine stays off.

## What the lead must consume

- **`$script:RestartSafePhases`** (DeploymentOrchestrator.ps1): add `'Monitoring'` and `'UpToDate'`.
  - The snapshot's stage `status` is `status.json` `phase` (DeploymentCommon.ps1:905).
  - `WaitingForRestart` is already in the list.
  - `WaitingForInstaller` and `WaitingForRetry` are not safe: they mean work is in progress.
- **Detecting WU monitoring:** `Updates\status.json` with `phase = 'Monitoring'`.
  - `lifecycle` is `Monitoring`. During finalization it is `FinalVerification`.
  - `nextSearchUtc` says when the next search runs.
  - The task stays registered and `result.json` does not exist.
  - Treat the stage as **running but idle**, not stalled. Heartbeats come hourly, from
    `heartbeatUtc`/`updatedUtc`.
  - The stall detection (`stalledAfterMinutes` 120) must use a threshold of at least 1 hour plus
    the startup delay for Monitoring.
- **Finalize signal:** write `state\finalize-requested.json` once:
  - applications, Office and settings are final;
  - before anything waits for the WU stage to be final.

  The engine picks it up at the next hourly or startup run (start the task to speed it up:
  `Start-ScheduledTask -TaskPath '\WindowsDeploymentBuilder\' -TaskName 'WindowsUpdate'`).

  It is also picked up in the middle of a run, before each search.
- **Waits on the WU stage:** these stages `waitsFor: ['windowsUpdate']` (src/engine/deployment/index.ts):
  - applications under `updatesFirst`;
  - drivers when `useWindowsUpdate`;
  - the final/security stage (line ~669).

  With untilFinalization, WU becomes final only after the finalize signal. Write the signal before
  these waits block, or gate them on the ready marker. Agent 2 handles applications.
- **Restart request format:** `{ owner: "windowsUpdate", reason, requestedUtc, bootTimeUtc, resume: "search" }`.
  - `requestedUtc` is ISO `o` and comes from the engine's clock.
  - `bootTimeUtc` comes from the shared `Get-WdbBootTime`: format `yyyy-MM-ddTHH:mm:ssZ`, whole
    seconds.
  - The orchestrator's `Get-WddBootTime` uses `.ToString('o')`. **Compare boot times as parsed
    DateTimes (for example within ±2 s), not as strings.**
  - After the restart the engine deletes its own stale request as well. The orchestrator deleting
    it first is fine.
- **`restartOwner`:** the engine reads it from `Updates\config.json`, not from the manifest. The
  generator sets it only for untilFinalization, so `singleRun` packages restart by themselves.
- **Orchestrator re-check:** the "Windows Update re-check after the stages finished" (around
  DeploymentOrchestrator.ps1:373) is redundant with the engine's final search under
  untilFinalization. Consider skipping it when `result.lifecycleMode = 'untilFinalization'`.
- **Monitoring limit:** `maxMonitoringHours` (168) is fixed in `engineConfig`. If you want it tied
  to `deadlineHours(p)`, set it in the generator. The deployment module imports from
  windows-update, so it was not done here to avoid a cycle.
- **Snapshots and versions to regenerate or update** (not touched here):
  - `tests/unit/__snapshots__/components.test.ts.snap` and `generate.test.ts.snap`: they embed the
    engine source and the config.
  - `tests/e2e/update-recovery.spec.ts:41` and `tests/production/pages.spec.ts:142`: they expect
    `'2.3.0'`.
  - `src/ui/review.ts:137` and `src/engine/quick.ts:474`: these summaries know only
    include/exclude/followPolicy. They should name resolveMissing ("Resolve missing drivers") and
    the lifecycle.
  - `src/ui/layout.ts:147`: the windowsUpdate path list does not contain `windowsUpdate.lifecycle`
    or `windowsUpdate.recheckIntervalHours`. Add them if layout decides visibility.

## Files outside my ownership (minimal changes)

- `tests/unit/powershell.test.ts`: one `it` that runs `WindowsUpdateLifecycle.Tests.ps1`.
- `tests/unit/fresh-install-package.test.ts:78`: the engine version string 2.3.0 → 2.4.0.

## Contract deviations and interpretations

- **Ready marker fields:** it carries `degraded`, `engineVersion` and `lifecycle` in addition to
  the four contract fields. They are additive.
- **Lifecycle values:** `UpToDate` is set briefly after an empty search; the run then exits in
  `Monitoring`. `Searching` is used for the `Scanning` and `Confirming` phases.
- **Generic fallback rule (§2.3):** it treats every present device of class Display, System, HDC,
  SCSIAdapter, Net or MEDIA with a `(Standard …)`/`(Generic …)` manufacturer, or a name starting
  with Standard/Generic, and with a Microsoft or unknown provider, as needing a driver.
  - On the deployment 4 hardware this selects the Intel chipset INF drivers for root ports. Those
    were offered there and are harmless (naming).
  - It would also allow an offered storage controller driver for a "Standard SATA AHCI Controller".
  - This is exactly what the contract says. If storage replacement is unwanted, drop `HDC` and
    `SCSIAdapter` from `$script:FallbackClasses`; the lead decides.
- **`include` and optional updates:** `include` ignores `optionalUpdates = skip` for drivers
  (contract §1, "optional ones included"). Before 2.4.0, `include` with `skip` left optional drivers
  out.
- **Search failures in finalization:** a final search that keeps failing over 3 runs ends the stage
  `Failed`, so it is never stuck. A search failure while monitoring never ends the stage.

## Tests run (foreground, one file at a time)

| Suite | Result |
| --- | --- |
| `tests/powershell/Engine.Tests.ps1` | 67 passed, 0 failed (≈32 s) |
| `tests/powershell/WindowsUpdateLifecycle.Tests.ps1` (new) | 18 passed, 0 failed |
| `tests/powershell/UpdateRetry.Tests.ps1` | 18 passed, 0 failed |
| vitest `windows-update`, `drivers`, `preview-updates`, `windows-update-recovery`, `fresh-install-package` (`--maxWorkers=1`) | all passed |
| vitest `registry.test.ts` | WU settings fixed; 1 remaining failure is `applications.coordination` ('concurrent' choice, Agent 2) |
| `tsc --noEmit` | clean |
| Parse and ASCII check of every changed .ps1 | 0 errors, 0 non-ASCII bytes |

The new lifecycle suite covers:

- resolveMissing selection: GPU on the Basic Display Adapter, Code 28 SM Bus and PCI memory
  controller, unknown device, working NIC excluded, absent and not-present hardware never selected,
  USB descriptor failure not counted;
- optional drivers with `optionalUpdates = skip`;
- an inventory failure;
- include and exclude;
- an empty first search, then updates after a restart;
- the heartbeat without a search;
- an optional driver that appears later, found by a scheduled search;
- an `afterDriverChange` search on a new problem device;
- an unresolved update while searches continue;
- search backoff that uses no attempts;
- the finalize flow with a restart request;
- self-finalization at `maxMonitoringHours`;
- active time against monitoring time;
- the restart request in place of shutdown;
- singleRun, unchanged plus the marker;
- the lock being free during searches and downloads;
- the degraded marker when offline;
- Scan mode;
- a RetryDrivers recovery run (own folder, `recovery` records, the original untouched).

Not run:

- `Drivers.Tests.ps1`: it needs the `-Fixture` that `powershell.test.ts` generates. The driver
  engine change is three comparisons.
- The full suites and Playwright: the lead runs them.

## Known limitations (simulated only)

- **Nothing here ran against the real Windows Update Agent or real hardware.**
  - `Win32_PnPEntity.Present`/`HardwareID`/`CompatibleID` and the
    `Win32_PnPSignedDriver.DriverProviderName` join are used as documented but untested on hardware.
  - On Windows 10/11, `Win32_PnPEntity` normally lists present devices only. `Present` is honoured
    when it is reported.
- **No offered driver, no fix.** resolveMissing can only install what the WUA search offers. If
  Windows Update does not offer the GPU driver to the WDB search, the display stays on the Basic
  Display Adapter. Deployment 4's search offered no NVIDIA driver. The result then reports
  `hardware.state = DevicesStillNeedDrivers`, and Retry Windows Update Status points at
  RetryDrivers. A vendor driver would need the opt-in driver engine or the technician.
- **Device-change detection** reads the device inventory once per hourly run while monitoring.
  That is read-only and takes a few seconds; it is not a WUA search.
- **Real timing:** the startup trigger delay (2 min) and the hourly cadence were not exercised with
  real Task Scheduler timing.

## Integration review fixes (engine side, on top of 16daf6a)

- **The restart wait is bounded.** A restart request that is still pending in the same boot ends the
  wait in three cases:
  - `state\restart-declined.json` of this boot exists;
  - 120 min have passed (`restartRequestWaitMinutes`);
  - 30 min have passed once finalization runs (`restartRequestFinalizeWaitMinutes`). Set it to 0 to
    end the wait at once.

  The engine then searches once more and verifies, without installing. It finishes
  `CompletedWithFollowUp` (lifecycle `CompletedWithWarnings`) with `updateState = RestartRequired`
  and `result.restartRequired { reason, request, remainingAfterRestart }`. It never restarts itself.
  The request file stays.
- **Finalize signal while waiting:** it is recorded at once (`finalization.status = Running`,
  `finalVerification = Running`).
  - Deviation from "end the wait at once when the signal exists": a restart requested during
    finalization is contract step 3, so the engine still waits up to 30 min for the orchestrator.
    The orchestrator restarts within one or two monitor passes. Set
    `restartRequestFinalizeWaitMinutes = 0` to end the wait at once instead.
- **Boot comparisons:** `Test-WduSameBoot` compares parsed dates with 240 s tolerance; values that
  are not dates are compared as text. It is used for:
  - the pending restart;
  - its own stale request;
  - `afterRestart` detection;
  - the restart chance of a failed update;
  - `restart-declined.json`.

  The shared `Test-WdbRestartPending` in the coordination region is unchanged, because both engines
  must keep identical copies of that region. Agent 2 and the lead should change it in both together
  if wanted.
- **Lock fairness:** `Enter-WduInstallLockFair` first tries the lock at once. While it waits, it
  writes `state\install-lock.waiting\windowsUpdate.json` `{ owner, sinceUtc, bootTimeUtc }`, and
  deletes the file when it gets the lock or stops waiting. Lock-wait time is subtracted from the
  active runtime (`maxRuntimeHours`).
- **Tests:**

  | Suite | Result |
  | --- | --- |
  | `WindowsUpdateLifecycle.Tests.ps1` | 24/24, 6 new |
  | `Engine.Tests.ps1` | 67/67 |
  | `UpdateRetry.Tests.ps1` | 18/18 |
  | vitest `windows-update` and `windows-update-recovery` | passed |
