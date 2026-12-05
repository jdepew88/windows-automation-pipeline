# Deployment 6: Windows Update findings and engine 2.5.0

Source: the owner's sixth physical deployment (engine 2.4.0, profile schema 18, `untilFinalization`,
`resolveMissing`, `restartOwner = orchestrator`). Measured from the engine log, `result.json`, the
archived `result.json.*.bak`, the deployment log and both deployment reports. Times are minutes and
seconds of wall clock. The evidence stays private: nothing from it is in the repository. The test
fixtures are synthetic and only shaped like it.

Engine 2.5.0 and Retry Windows Update 1.3.0 are verified **by simulation only**
(`WindowsUpdateLifecycle.Tests.ps1`, `Engine.Tests.ps1`, `UpdateRetry.Tests.ps1`,
`Deployment.Tests.ps1`, `Lifecycle.Tests.ps1`). They have not run on hardware yet.

## 1. What happened (timeline)

| Phase | From → to | Duration |
| --- | --- | --- |
| Run 1, start → first restart (a restart was already pending) | start 1 → resume | 7.2 min |
| Pass M: 9 missing chipset drivers (download and install) | | 13 s |
| Restart 2 (requested → engine resumed) | | 14.4 min |
| Pass B: Windows Security platform, MSRT, Defender intelligence | | 27.4 min |
| Pass A: Defender antimalware platform | | 3.6 min |
| Idle monitoring (the applications install) | | 53.5 min |
| Finalization: final search, restart 3, confirmation, **Settings refresh**, verification | | 25.1 min |
| Security software (Malwarebytes) | | 14.3 min |
| **Run 2**: the orchestrator's re-check relaunched the whole stage for one newer KB2267602 | | **19.3 min** |

The whole deployment took 173.4 min. Windows Update was active or waiting for 151.8 min in total:
132.5 min in run 1 and 19.3 min in run 2.

## 2. Finding 1: the final report lost 13 of the 14 installed updates and all 3 restarts

- When the re-check started the stage again, `Install-UpdateEngine.ps1` archived `state.json`,
  `result.json` and `status.json` (`*.bak`). The engine then began a **new** record ("start 1,
  reboots so far: 0").
- The final `result.json` and the final deployment report showed:
  - `Installed: 1  Restarts: 0`
  - ledger `discovered 4`
  - passes `B (1), D (0)`
  - Windows Update timeline "19.3 min, restarts 0"
- The 9 drivers, KB5007651, KB890830, KB2267602 (1.463.606.0), KB4052623 and the three restarts
  survived in only two places:
  - the archived `result.json.*.bak`;
  - the *primary* report (written before the security software).
- The report also never listed the non-driver updates one by one. It listed only `DRIVER` lines.

**Root cause.** Every launch of the stage was treated as a new deployment run. The engine had no
notion of runs within one deployment.

**Fix (engine 2.5.0):**

- **The installer** still archives the files and also keeps `state.json` as
  `Updates\previous-state.json`.
- **At the first start of a run**, the engine reads the deployment identity from
  `state\deployment.json` (`packageId|initializedUtc`, read-only). When it matches the earlier
  state's identity, the run continues the record.
- **The record is cumulative.** These are carried over and tagged with their `run`:
  - `installed[]` (each update also keeps its `pass` and `search`);
  - `restarts[]`, `passes[]` and `searches[]` (search ids keep increasing);
  - the offered updates, which makes the ledger cumulative and reconciled;
  - `reboots` and `starts`, which are cumulative in `result.json` and `status.json`.
- **New `result.json` fields:**
  - `run` and `runStartedUtc`;
  - `runs[]`, one summary per run: status, trigger, installed updates, restarts, failures, Settings
    refresh and timings;
  - `counts.installedThisRun` and `counts.runs`;
  - `earlierRunFailures[]`, for failures of an earlier run that were not installed since.
- **What a continued run does not carry over:** attempts of failed updates (a new run tries them
  again), readiness, the reboot limit and engine exceptions. It also skips the 60 s initial delay.
- **When nothing is carried over:** no deployment identity (a manual installation), another
  deployment, or `carryOverRuns = false`.
- **The deployment report** (`Complete-Deployment.ps1`, Windows Update section) adds:
  - `Runs: 2 (run 1: ..., run 2: ..., started again)`;
  - one `INSTALLED  KB… title [run n, pass X, search k]` line per update, drivers included;
  - `EARLIER FAILURE` lines;
  - `Verification:` and `Time (min, all runs):`.
- **Retry Windows Update** runs stay separate by design. They have their own folder and never write
  `Updates\*`.

**Before → after (this deployment):** the final report changes from "Installed 1, restarts 0" to
"Installed 14, restarts 3", with every update listed with its run, pass and search. Without the
relaunch (finding 3), it shows 13 and 3.

## 3. Finding 2: the Settings refresh waited 12.9 and 15.0 minutes

| Deployment | Request → result | Outcome |
| --- | --- | --- |
| 5 (engine 2.3.0) | 15.0 min | timed out (completed False) |
| 6, run 1 | 12.9 min (requested 23:30:14, Windows' scan time 23:42:05, seen 23:43:05) | completed |
| 6, run 2 | 15.0 min (25 min after the previous successful scan) | timed out |

- In deployment 6 the Settings refresh took **27.9 min**, 18 % of all Windows Update time.
- It always ran **after** the confirmation search, as a blocking wait of up to 15 minutes. Windows
  itself needed about 12 minutes to report a completed orchestrator check, and did not report one
  for a request made 25 minutes after its previous check. The security software and the end of the
  deployment waited for it both times.

**Root cause:** a fixed, blocking wait of up to 15 min after the request. Nothing overlapped with it,
and there was no "already current" shortcut.

**Fix (engine 2.5.0):**

1. **Request without waiting.** The Update Orchestrator scan is requested at the first empty search
   of the final verification. It runs while the 60 s confirmation search runs.
2. **Bounded check.** Afterwards the engine polls every `settingsRefreshPollSeconds` (10) for at most
   `settingsRefreshMinutes`, which changes from 15 to **3**. It checks whether the orchestrator's last
   successful scan time advanced past the time before the request.
3. **AlreadyCurrent.** When the orchestrator's last scan is newer than the engine's last installation
   (all runs) and at most `settingsRefreshFreshMinutes` (180) old, nothing is requested and nothing
   is waited for.
4. **States.** `settingsRefresh.status` is one of:
   - `Confirmed`;
   - `AlreadyCurrent`;
   - `Unconfirmed` (with `waitedSeconds` and `boundSeconds`);
   - `Refused`;
   - `NotAvailable`.
5. **`result.json verificationStatus`** reports each part on its own:
   - `wuaVerification`: the engine's final search;
   - `settingsRefresh`;
   - `remainingApplicable`;
   - `pendingRestart`;
   - `fullyVerified`: true only when all four are good.

   An "up to date" `updateStateText` says when Settings did not confirm a check. The report prints
   `Verification:`.

The waiting for Windows' own installer after the check is now bounded by `servicingWaitMinutes`
(30) instead of 60 min.

**Before → after:**

- In the sixth deployment's run 1, the check would have ended after at most 3 min (instead of
  12.9 min) and reported `Unconfirmed`. Windows finished its check 11.9 min after the request.
- The WUA verification still succeeds, and the report no longer suggests more than was verified.
- When Windows answers within the confirmation search, the wait is 0 s.

## 4. Finding 3: a full update cycle after the security software for one definition update

- **What happened.** Malwarebytes finished at 00:04:16. The orchestrator's re-check
  (`Step-WddUpdateRecheck`) searched once, found **one** item and relaunched the whole Windows Update
  stage: the new revision 1.463.608.0 of KB2267602, the Defender security intelligence update.
  Revision 1.463.606.0 had been installed 1 h 43 min earlier.
- **Run 2 took 19.3 min:**

  | Step | Time |
  | --- | --- |
  | Initial delay | 61 s |
  | 5 searches | 60 s |
  | Download and installation | 10 s |
  | 2 confirmation waits | 120 s |
  | Settings refresh (timed out) | 15.0 min |

- **Effect.** The deployment finished at 00:24:40 instead of about 00:05, about 20 min later, and
  the record of run 1 was lost (finding 1).

**Root cause:**

- The re-check relaunched the stage for any offered update, including definition updates. Microsoft
  publishes these several times a day, and Windows installs them by itself.
- It also relaunched an `untilFinalization` stage whose final verification had already completed.

**Fix (orchestrator, minimal change to `Step-WddUpdateRecheck`, plus a `definition` flag from
`Get-WddOfferedUpdates`).** The re-check stays one read-only search:

- **Only definition updates offered** (category Definition Updates, or "Security Intelligence
  Update" / "Definition Update" in the title): status **`DefinitionUpdatesOnly`**. This status is
  informational and is not a follow-up. The stage is never relaunched.
- **`untilFinalization` result with `finalVerification = Completed`:** report only. The status is
  `Remaining`, which lists the other updates, not the definitions, and is a follow-up. The stage is
  never relaunched.
- **Otherwise** (an older `singleRun` result): one more run, as before, but only for non-definition
  updates.

If a relaunch still happens (an older package, or `Resume-Deployment -RestartStage`), finding 1's
fix keeps the report cumulative. The continued run also skips the initial delay and gets the
bounded Settings refresh.

**Before → after (this deployment):**

- `DefinitionUpdatesOnly`: no run 2.
- About 19.7 min less before the deployment finishes: one search of about 25 s instead of 19.3 min.

## 5. Finding 4: where the Windows Update time went (both runs, 151.8 min)

| Activity | Minutes | Share | Note |
| --- | --- | --- | --- |
| Idle monitoring (applications installing) | 53.5 | 35 % | not blocking: the applications ran in parallel |
| Restarts (request → engine resumed), 3 | 29.9 | 20 % | 16.2 min waiting for the orchestrator's restart, 13.7 min shutdown, boot and task start |
| Settings refresh, 2 | 27.9 | 18 % | finding 2 |
| Downloading | about 17 | 11 % | KB890830 (86.6 MB) 6.3 min; Defender intelligence about 8.5 min |
| Waiting for the install lock | about 9.5 to 12.5 | 7 % | a 23.5-min application installation held the lock; not recorded by engine 2.4.0 |
| Confirmation waits, 4 × 60 s | 4.0 | 3 % | |
| Installing | about 2.1 | 1 % | 9 drivers in 13 s; 3 updates in 84 s |
| Searching, 14 searches | 2.4 | 2 % | 6 to 25 s each |
| Initial delay and network wait | 2.6 | 2 % | 2 × 60 s and 32 s |

The download/lock split for pass B and pass A is approximate: engine 2.4.0 did not record the lock
wait. The status changed from Downloading to WaitingForLock between two monitor runs.

**Fix (engine 2.5.0): `result.json timings`, in seconds.**

- **Per run (`thisRun`, `perRun[]`) and in total**, by activity:
  - `searching`, `downloading`, `installing`;
  - `waitingForLock`, `waitingForServicing`;
  - `retryWait`, `confirmationWait`, `verification`, `settingsRefresh`;
  - `restarts`, measured from the request to the engine resuming;
  - `monitoringIdle`;
  - `initialDelay`, `networkWait`;
  - `wallClock` and `unaccounted`.
- **Per pass:** `perPass[]`, also stored in `passes[]` as `downloadSeconds`, `installSeconds`,
  `lockWaitSeconds` and `servicingWaitSeconds`.
- **Per search:** `searches[].durationSeconds`, and `searches` totals with the longest search.
- **Per restart:** `restarts[]` gets `resumedUtc` and `seconds`.
- **Engine log:** a `TIME (this run, s)` line and a `VERIFICATION` line.
- **Deployment report:** a `Time (min, all runs)` line.

Installer, download and lock timeouts are unchanged.

## 6. Expected effect on a deployment like this one

| | Engine 2.4.0 (measured) | Engine 2.5.0 (expected) |
| --- | --- | --- |
| Final report, Windows Update | installed 1, restarts 0 | installed 13, restarts 3, every update with run, pass and search |
| Finalization (final search → final result) | 25.1 min | ≤ 15.2 min (Settings refresh ≤ 3 min) |
| After the security software | 19.3-min relaunch | one read-only search, `DefinitionUpdatesOnly` |
| Deployment end | 00:24:40 | about 30 min earlier |
| Lock wait, restarts, Settings refresh | not separable | `timings` in `result.json` and the report |

## 7. For the lead (not changed here)

- **Restart latency (orchestrator).**
  - The three restarts waited 89 s, 592 s and 291 s from the engine's request to the orchestrator's
    restart, 16.2 min in total. Restart 2 was announced at one monitor run and carried out at the
    next, 5 min later, plus the warning.
  - Restarting in the same monitor run when nothing installs would save up to about 5 min per
    restart.
- **Monitor cadence.** The Windows Update final result (23:44:24) was noticed 4.9 min later
  (23:49:16). Starting the Deployment task when a stage writes its final result would remove that
  gap.
- **Integration.** The generated-package snapshots
  (`tests/unit/__snapshots__/generate.test.ts.snap`, `components.test.ts.snap`) embed the engine and
  the orchestrator scripts. They need `vitest -u`. `docs/deployment-6/README.md` still says engine
  2.4.0.
