# Physical test: application engine 1.8.0 with 133 applications

The aim is to compare a fresh installation with the same saved profile against the earlier run.
That run hit the 4-hour wall-clock limit with 82 of 133 applications confirmed. **No speed
improvement is claimed until this test has measured one.**

## Before the installation

- Build the package from the saved `Windows-Deployment-Builder.json` on the live site.
- Check the review page:
  - the application count;
  - Office;
  - **Runtime limit** (the recommendation for 133 applications is 7 h);
  - Windows Update: optional updates, preview updates and drivers on, feature updates skipped.
- Modern .NET (8 and later) servicing comes through Windows Update only when **Microsoft Update**
  ("updates for other Microsoft products") is on. .NET Framework updates come either way.

## What to record

Everything below is written on the computer. Nothing needs a stopwatch.

| Measurement | Where |
| --- | --- |
| Windows Update start / end, restarts | Deployment report → *Performance*; `Updatesesult.json` `startedUtc` / `finishedUtc` |
| Windows Update by kind: discovered, attempted, installed (drivers / optional / previews), superseded, installed by Windows itself, excluded, failed, still applicable | Report → *Windows Update* → *Ledger*; `Updatesesult.json` `ledger` (`reconciled` must be true) |
| Application downloads: start / end, packages, MB | Report → *Performance*; `Applicationsesult.json` `timing` |
| Application installations: start / end, seconds in winget install | Same |
| Waiting for Windows Update and drivers | `timing.waitForServicingMinutes`, `servicingDoneUtc` |
| Total duration and active minutes | `timing.totalMinutes`, `timing.activeMinutes`, `runtime` |
| Per-application download and installation time | `packages[].timing`; the 15 slowest are listed in the report |
| Cache hits and misses | `timing.cacheHits`, `timing.cacheMisses`, `packages[].installMethod` |
| Verified / need a person / not attempted / failed | `timing` and `counts` |
| Restart downtime | `timing.restartDowntimeMinutes`, `runtime.phasesMinutes.restarting` |

## Watching it live

The **Deployment progress** window and the LAN monitor show the same **NOW** lines:

- a time stamp;
- the activity, for example "Windows Update - Installing ...",
  "WinGet - Downloads: 40 downloaded and verified, 3 downloading, 60 not downloaded yet",
  "WinGet - Installing application 12 of 133: ..." or "Office - Waiting for application installation";
- how long the current phase has lasted.

Windows Update and application downloads that run together each get their own line. A stage
without progress beyond its limit is marked **STALLED**. Windows servicing is never marked stalled.
