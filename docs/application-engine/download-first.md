# Application engine 1.8.0: download-first installation and runtime accounting

A physical deployment selected 133 applications. 82 were confirmed through WinGet. Then the 4-hour
application limit ran out, and the 47 packages still unfinished were reported as **failed**.

Two things caused this:

- The limit was measured as wall-clock time from the moment the Windows Update gate opened. Lock
  waits, restarts, WinGet repair and retry pauses all used it up.
- Every package ran `winget show`, `winget list`, `winget install` and `winget list` again, one
  after another, with the download inside the install.

Engine 1.8.0 changes both.

Status: tested with simulated adapters only (`tests/powershell/Applications.Tests.ps1`). Nothing
is installed on the development computer. This has not yet been validated on a Windows
installation.

## Runtime accounting (`state.runtime`)

`maxRuntimeHours` (1–48, clamped by the engine) is now a budget of **active work**:

| Phase | Counts against the limit | When |
| --- | --- | --- |
| `downloading` | yes | waiting for this package's own download |
| `installing` | yes | the installer or `winget install` runs |
| `verifying` | yes | the pre-installation check and the evidence check afterwards |
| `retryWait` | yes | the pause before an automatic retry |
| `waiting` | no | install lock, network, other stages, between packages |
| `restarting` | no | from the restart request until the engine runs again |

- **Starting the clock.** The clock starts when the first package is actually processed. It never
  starts while the stage waits for Windows Update, the drivers or the network.
- **Surviving crashes and restarts.** The used time is written into `state.json` at every save. A
  crash therefore loses at most the time since the last save. On every start,
  `Open-WdaRuntimeSession` closes any segment left open and books the downtime since the restart
  request as `restarting`.
- **Reporting.** `status.json` and `result.json` carry `runtime`: `startedUtc`, `usedMinutes`,
  `limitMinutes`, `remainingMinutes`, `phase`, `phasesMinutes`, `sessions`,
  `deadlineReachedUtc` and `migrated`.
- **Older state.** A state written by engine 1.7.0 starts at 0 active minutes (`migrated: true`).
- **Checking the budget.** The engine checks it before every package, not only once per pass.

### At the limit

What the limit leaves is never called a failure:

| Situation when the limit is reached | Status | `deadlineState` | Outcome |
| --- | --- | --- | --- |
| never started | `NotAttempted` | `notStarted` | `NotAttemptedDeadline` |
| downloaded and verified, not installed | `NotAttempted` | `downloaded` | `NotAttemptedDeadline` |
| attempt interrupted (crash, restart) | `NotAttempted` | `interrupted` | `InterruptedRetryable` |
| waiting for an automatic retry | `NotAttempted` | `retry` | `InterruptedRetryable` |
| installed, waiting for its post-restart verification | verified now (`Succeeded`), or `Succeeded` with a pending verification | – | unchanged |
| `RequiresRestart`, `Failed`, … | unchanged | – | unchanged |

- **What every NotAttempted package carries.** `failureClass: Deadline`, `retryable: true`,
  lifecycle `NotAttempted` and `counts.notAttempted`.
- **The stage's final status.** NotAttempted on its own gives `CompletedWithFollowUp`, never
  `CompletedWithFailures`.
- **Finishing the rest.** The deployment recovery tool's `RetryFailed` (`-AllFailed`) and `Resume`
  (`-PendingOnly`) reopen these packages with a fresh budget. The previous accounting is kept in
  `recoveries[].previousRuntime`.

### Recommendation

`recommendedApplicationRuntimeHours(n)` (`src/engine/applications/index.ts`) gives
`ceil(1 h + n × 2.5 min)`, kept between 2 and 48 h. For example, 133 packages give 7 h.

The 2.5 minutes per package come from the deployment above: about 2.9 minutes of wall-clock time
per package, including waits that no longer count.

The settings page, the review summary and `applications-plan.txt` show this recommendation.
Validation warns when the limit is below it.

## Download-first (`downloadFirst` in the profile and `applications-config.json`)

| Setting | Default | Range |
| --- | --- | --- |
| `enabled` | true | |
| `prefetchDuringUpdates` | true | download (never install) while the Windows Update stage runs |
| `localInstall` | true | off: download ahead, install with `winget install` |
| `concurrentDownloads` | 3 | 1–6 |
| `maxCacheGB` | 20 | 1–500 |
| `reserveFreeGB` | 15 | 2–200 |
| `downloadTimeoutMinutes` | 30 | 5–180 |

Profiles written before this change have no `downloadFirst` block. The schema fills in the
defaults, so the profile schema stays at version 13. The engine clamps every value again.

### Eligibility (`Test-WdaDownloadEligible`)

A package is downloaded ahead only when all of these hold:

- its source is `winget`;
- it is not portable;
- its `interaction` is not `required`;
- WinGet is 1.8 or later;
- the cache path is a plain absolute path. WinGet arguments are validated tokens, so a path with
  spaces is refused.

**Microsoft Store packages always install online.** `winget download` of a Store ID fails
(-1978335114, because it needs Microsoft Entra ID).

### The pump (`Update-WdaDownloads`)

- **Where it runs.**
  - between packages;
  - at each package's turn;
  - every 5 seconds while `winget install` or a local installer runs (`Invoke-WdaBackgroundWork`);
  - during retry pauses;
  - with `prefetchDuringUpdates`, while the stage waits for Windows Update.
- **The download command.** `winget download --id <id> --exact --source winget [--version] [--scope]
  --download-directory <cache>\<key>.partial --skip-dependencies --accept-package-agreements
  --accept-source-agreements --disable-interactivity`.
  - It passes the same `--version`/`--scope` as `winget install`. WinGet selects the installer the
    same way for both, which matters because without `--scope` it chose Git's user-scope installer.
  - WinGet verifies the installer hash itself. No option that skips the hash check exists in the
    engine.
- **A finished download** must hold exactly one installer and its merged manifest. The engine reads
  the manifest (`Read-WdaInstallerManifest`), recomputes the SHA-256 and compares it with the
  manifest. Only then is the `.partial` folder moved into place.
  - On a mismatch the files are deleted and never run, and the package installs online.
  - The same applies to a timeout or a WinGet error.
- **Concurrency and space.** A new download starts only when all of these hold:
  - fewer than `concurrentDownloads` downloads are running;
  - the verified cache holds less than `maxCacheGB`;
  - the cache drive keeps `reserveFreeGB` free.

  Otherwise `downloadBlocked` records why, and the monitor shows it.
- **Batches.** Installed (or finished) packages leave the cache at once, so a selection larger than
  the cache is processed in batches.
- **Installations stay one at a time**, under the machine-wide install lock.

### Installing from the verified file

Before each use, the engine re-hashes the cached installer (`Test-WdaCachedInstaller`). A changed
file is deleted, and the package installs with `winget install`.

`Get-WdaLocalInstallPlan` follows WinGet's own rules (`ShellExecuteInstallerHandler.cpp`,
`ManifestCommon.cpp`, `MsiInstallFlow.cpp`):

- **Installer types** that run locally:
  - msi, wix: `msiexec.exe /i "<file>" <switches>` (WinGet calls `MsiInstallProduct` with the same
    switches);
  - burn, inno, nullsoft;
  - exe, only when the manifest gives a Silent or SilentWithProgress switch.
- **Switches**, in WinGet's order:
  1. the experience switch: the manifest's `Silent` replaces the type default; if there is none,
     `SilentWithProgress`;
  2. `Log`, with `<LOGPATH>` set to `logs\packages\<key>.installer.log`;
  3. `Custom`.
  - **Root-level and installer-level switches** merge key by key: the root values are copied first
    and the installer's own values then replace them, as WinGet's populator does.
  - **Never added:** a scope switch (WinGet adds none) and the `InstallLocation` switch.
- **Type defaults:**
  - msi, wix, burn: `/quiet /norestart`, log `/log "<LOGPATH>"`;
  - inno: `/SP- /VERYSILENT /SUPPRESSMSGBOXES /NORESTART`, log `/LOG="<LOGPATH>"`;
  - nullsoft: `/S`.
- **Installed online instead:**
  - MSIX, zip and other archives (nested installers);
  - packages with `Dependencies`;
  - `elevationProhibited` installers;
  - `InstallLocationRequired`;
  - a manifest with more than one installer;
  - switches with control characters or an unfilled `<INSTALLPATH>`.
- **Reading the result** (`ConvertFrom-WdaInstallerResult`), in this order: `0` and the manifest's
  `InstallerSuccessCodes`; then its `ExpectedReturnCodes`; then WinGet's defaults:
  - msi, wix, burn: 3010 restart to finish, 1641 restart initiated, 1602 cancelled, 1618 install in
    progress;
  - inno: 2 and 5 cancelled, 8 restart before installing.

  Codes above 2^31 (MSIX HRESULTs) are read correctly.
- **An undocumented exit code** (class `Installer`) makes the same attempt continue with
  `winget install`. `localFallback` records why, and `installMethod` records which method was used.
  The existing timeout, elevation fallback, hash-mismatch and network-deferral handling still
  applies to the online path.

### Fewer WinGet calls

- **One export.** One `winget export` per engine start (`Get-WdaInstalledIndex`) replaces the
  per-package `winget list` in the **pre-installation check** of packages never attempted. The other
  evidence probes still run.
- **Unchanged.** Verification after an installation still runs a real `winget list`.
- **No wasted downloads.** Packages the export already lists are not downloaded.

### Cache life cycle

- **At every start** (`Initialize-WdaDownloadCache`):
  - `.partial` folders are removed;
  - a download recorded as running starts again;
  - a verified download whose files are gone is forgotten;
  - folders no package refers to are removed.

  Verified downloads of packages still to install are kept, and re-hashed before use.
- **At engine exit**, running downloads are stopped and their partial folders removed.
- **At the end of the stage**, cache folders of finished packages are removed. Those of
  `NotAttempted` packages stay for the recovery tool.
- **Removal is bounded.** It only ever deletes a direct child folder of the cache, never a link and
  never anything outside it.

## Status and monitor

- **`status.json`** gains:
  - `notAttempted`;
  - `runtime`;
  - `pipeline`: selected, alreadyInstalled, downloaded, downloading, installing, verified,
    pendingRestart, skipped, failed, needsPerson, notAttempted, interrupted, downloadedBytes,
    remainingDownloadBytes, local, online and downloadBlocked;
  - `breakdown.notAttempted`, `breakdown.downloading` and `breakdown.downloaded`.

  `remainingDownloadBytes` stays `null`, because WinGet reports no sizes before a download.
- **`result.json`** adds:
  - `runtime`, `pipeline` and `counts.notAttempted`;
  - per package: `download` (status, plan, reason, type, version, bytes, seconds, attempts; no local
    paths), `installMethod`, `deadlineState` and `localFallback`.
- **The LAN monitor and the progress window** show:
  - downloads apart from installations;
  - the download pause reason;
  - local versus online installs;
  - runtime used against the limit;
  - not-attempted applications;
  - the current package with its elapsed time.

## Consumers

- **Completion report:** NotAttempted counts as *Incomplete*, is listed as remaining, and says how
  to finish it.
- **Deployment recovery:** lifecycle `NotAttempted` appears in pending actions and is counted as
  retryable. `RetryFailed` and `Resume` reopen it.
- **Health audit:** result `NotAttemptedRuntimeLimit` gives status `Warning` (needs attention) with
  recovery `RetryFailed`, and verification `NotAttempted` (new in `APP_VERIFICATION_STATES`).

## Tests

`tests/powershell/Applications.Tests.ps1` simulates `winget download`, disk space, the export index
and the local installer. It writes small files and real manifest text into the test's temporary
data root, and runs nothing.

The manifest parser is also tested against real manifests that `winget download` 1.30 wrote:
7-Zip and Notepad++ (wix), Git (inno), VC++ (burn) and Windows Terminal (msix with dependencies).
They are in `tests/powershell/fixtures/winget-manifests`.

The scenarios cover:

- the clock starting at the first package;
- the clock surviving a restart;
- deadline classification;
- the exact local switches;
- the tampered-cache fallback;
- an undocumented exit code falling back online;
- Microsoft Store packages installing online;
- concurrency and one installation at a time;
- prefetch and cache reuse across a restart;
- low-disk batching;
- interrupted downloads;
- recovery reusing the cache;
- the export index.
