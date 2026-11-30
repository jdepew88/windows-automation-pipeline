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
| `installFromCache` | true | off: download ahead, but `winget install` downloads again |
| `concurrentDownloads` | 3 | 1–6 |
| `maxCacheGB` | 20 | 1–500 |
| `reserveFreeGB` | 15 | 2–200 |
| `downloadTimeoutMinutes` | 30 | 5–180 |

Profiles written before this change have no `downloadFirst` block. The schema fills in the
defaults, so the profile schema stays at version 13. The engine clamps every value again.

### The engine never runs an installer itself

Every installation is an ordinary `winget install`. What download-first changes is only where
WinGet gets the installer file from.

WinGet's install flow (`InstallSinglePackage` in `InstallFlow.cpp`) first looks for an installer
that was downloaded separately (`CheckForExistingInstaller` in `DownloadFlow.cpp`), and only then
downloads:

- **Where it looks.** `%TEMP%\WinGet\<PackageId>.<Version>\<SHA-256 in lower case>`
  (`GetInstallerBaseDownloadPath`, `GetPathPart`, `GetInstallerPreHashValidationFileName`).
- **What it checks.** It recomputes the file's SHA-256 against its manifest. A file that matches is
  used ("Existing installer file hash matches. Will use existing installer."). A file that does not
  match is deleted, and WinGet downloads instead.
- **After the installation.** It renames the file and runs it with its normal flow:
  - its own switch template;
  - `MsiInstallProduct` for msi/wix;
  - dependencies;
  - expected return codes and success codes;
  - its installation records.

  It removes the file after a successful installation and keeps it after a failed one.

So before `winget install`, the engine:

1. re-hashes the cached installer (`Test-WdaCachedInstaller`). A changed file is deleted and never
   used, and WinGet downloads the installer itself;
2. copies the verified file to that path (`Copy-WdaToWinGetStage`). Only identifiers and versions
   that WinGet keeps unchanged as a folder name are used, and links are never followed;
3. runs the usual `winget install` with the usual arguments. Every existing rule still applies:
   timeout, elevation fallback, hash mismatch, network deferral and verification;
4. checks afterwards whether WinGet took the file. If the staged copy is still there, WinGet resolved
   another version or installer, for example because the source changed in the meantime, and
   downloaded it itself. The copy is removed, and `installMethod` is `online` with a
   `cacheFallback` reason.

**How this was established**

- **From WinGet's source.** I read the relevant files at winget-cli master 79d6f19:
  `DownloadFlow.cpp`, `InstallFlow.cpp`, `ShellExecuteInstallerHandler.cpp`, `MsiInstallFlow.cpp`,
  `MsiExecArguments.cpp`, `ManifestCommon.cpp`, `ManifestYamlPopulator.cpp` and `Runtime.cpp`.
- **On the development computer, with WinGet 1.30.310.** `winget download` runs the same
  `CheckForExistingInstaller` step. With 7-Zip's verified installer staged under its SHA-256,
  WinGet logged the reuse and took the file in 0 s. Nothing was installed.
- **Why not run installers directly.** An earlier draft did, approximating WinGet's rules. That was
  dropped because exact equivalence could not be shown for every type. For example, WinGet installs
  silent msi/wix packages with `MsiInstallProduct` and its own argument parser, not `msiexec`.

### Eligibility (`Test-WdaDownloadEligible`)

The installer type no longer decides anything, because WinGet installs every type the same way
with or without a prepared file. msi, wix, burn, inno, nullsoft, exe, MSIX, zip and portable are all
eligible.

A package is downloaded ahead only when all of these hold:

- its source is `winget`;
- its `interaction` is not `required` (such packages are never installed automatically);
- WinGet is 1.8 or later;
- the cache path is a plain absolute path. WinGet arguments are validated tokens, so a path with
  spaces is refused.

These conditions are known from the configuration before anything is downloaded, so nothing is
fetched that must install online anyway.

**Microsoft Store packages always install online.** `winget download` of a Store ID fails
(-1978335114, because it needs Microsoft Entra ID).

### When downloads start

Downloads start as soon as the network and WinGet are ready, before the `winget show` availability
check of every package, which takes several minutes for a large selection. They continue while the
stage waits for Windows Update and the driver stage; Windows Update is never held up by them.

- Downloads take no install lock.
- At most `concurrentDownloads` run at once.
- The cache keeps its size limit and free-space reserve.

Installation still waits for the gate (Windows Update, drivers and their restarts). After the gate
it begins at once with the verified downloads, which survive restarts.

### Timing for a physical test

`result.json` → `timing` records measurements only, never estimates. Every time is in UTC.

**When things happened**

- the stage start and end, and its total minutes;
- the first download start and the last download end;
- the first installation start and the last installation end;
- the wait for Windows Update and drivers: when it began, when the gate opened, and how many
  minutes it lasted;
- restart downtime and active minutes.

**Downloads and cache**

- packages downloaded, bytes, and seconds spent downloading;
- seconds spent in `winget install`;
- cache hits (installed with the verified download) and cache misses (WinGet downloaded again);
- packages not downloaded ahead.

**Outcome counts:** verified, need a person, not attempted, failed.

**Per package:** each package also carries `timing.downloadSeconds` and `timing.installSeconds`.

The completion report adds a **Performance** section. It shows the Windows Update start and end
from that engine's result, the application timing, and the 15 slowest installations.

### The pump (`Update-WdaDownloads`)

- **Where it runs.**
  - between packages;
  - at each package's turn;
  - every 5 seconds while `winget install` runs (`Invoke-WdaBackgroundWork`);
  - during retry pauses;
  - with `prefetchDuringUpdates`, while the stage waits for Windows Update.
- **The download command.** `winget download --id <id> --exact --source winget [--version] [--scope]
  --download-directory <cache>\<key>.partial --skip-dependencies --accept-package-agreements
  --accept-source-agreements --disable-interactivity`.
  - It passes the same `--version`/`--scope` as `winget install`, so WinGet selects the same
    installer. Without `--scope` it chose Git's user-scope installer.
  - WinGet verifies the installer hash itself. No option that skips the hash check exists in the
    engine.
  - `winget install` still installs dependencies itself.
- **A finished download** must hold exactly one installer and its merged manifest, for the same
  package. The engine reads the manifest (`Read-WdaInstallerManifest`: identity, version, type,
  SHA-256, scope, dependencies), recomputes the SHA-256 and compares it with the manifest. Only then
  is the `.partial` folder moved into place.
  - On a mismatch the files are deleted and never used, and WinGet downloads the installer itself
    during `winget install`.
  - The same applies to a timeout or a WinGet error.
- **Concurrency and space.** A new download starts only when all of these hold:
  - fewer than `concurrentDownloads` downloads are running;
  - the verified cache holds less than `maxCacheGB`;
  - the cache drive keeps `reserveFreeGB` free.

  Otherwise `downloadBlocked` records why, and the monitor shows it.
- **Batches.** Finished packages leave the cache at once, so a selection larger than the cache is
  processed in batches.
- **Installations stay one at a time**, under the machine-wide install lock.

### Fewer WinGet calls

- **One export.** One `winget export` per engine start (`Get-WdaInstalledIndex`) replaces the
  per-package `winget list` in the **pre-installation check** of packages never attempted. The other
  evidence probes still run.
- **Unchanged.** Verification after an installation still runs a real `winget list`.
- **No wasted downloads.** Packages the export already lists are not downloaded.

### Cleanup and recovery

- **At every start** (`Initialize-WdaDownloadCache`):
  - `.partial` folders are removed;
  - a download recorded as running starts again;
  - a verified download whose files are gone is forgotten;
  - cache folders no package refers to are removed.

  Verified downloads of packages still to install are kept, and re-hashed before use.
- **During the run:**
  - a finished package (installed, already installed, unavailable, failed or needing a person)
    leaves the cache at once;
  - a package waiting for an automatic retry keeps its download, so the retry reuses it;
  - WinGet removes the file it took after a successful installation.
- **At engine exit**, running downloads are stopped and their partial folders removed.
- **At the end of the stage:**
  - cache folders of finished packages are removed;
  - WinGet's own `%TEMP%\WinGet\<Id>.<Version>` folder of each version the engine handed to WinGet
    is removed, using exact folder names only and never a link (`Remove-WdaStaleDownload`). That is
    where WinGet keeps the file after a failed installation.
- **Kept for the recovery tool:** the downloads of `NotAttempted` and `Pending` packages, and their
  WinGet folders.
- **Removal is bounded.** It only ever deletes a direct child folder of the cache or of
  `%TEMP%\WinGet`, never a link and never anything outside.

## Status and monitor

- **`status.json`** gains:
  - `notAttempted`;
  - `runtime`;
  - `pipeline`: selected, alreadyInstalled, downloaded, downloading, installing, verified,
    pendingRestart, skipped, failed, needsPerson, notAttempted, interrupted, downloadedBytes,
    remainingDownloadBytes, fromCache, online and downloadBlocked;
  - `breakdown.notAttempted`, `breakdown.downloading` and `breakdown.downloaded`.

  `remainingDownloadBytes` stays `null`, because WinGet reports no sizes before a download.
- **`result.json`** adds:
  - `runtime`, `pipeline` and `counts.notAttempted`;
  - per package: `download` (status, plan, reason, type, version, bytes, seconds, attempts; no local
    paths), `installMethod` (`cache` or `online`), `deadlineState` and `cacheFallback`.
- **The LAN monitor and the progress window** show:
  - downloads apart from installations;
  - the download pause reason;
  - installations that used the verified download versus those WinGet downloaded;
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

`tests/powershell/Applications.Tests.ps1` simulates:

- `winget download`;
- disk space;
- the export index;
- WinGet's reuse of a staged file, which takes the file only at its exact path.

It writes small files and real manifest text into the test's temporary folders, and runs nothing.

The manifest reader and WinGet's folder names are tested against real manifests that
`winget download` 1.30 wrote: 7-Zip and Notepad++ (wix), Git (inno), VC++ (burn) and Windows
Terminal (msix with dependencies). They are in `tests/powershell/fixtures/winget-manifests`.

The scenarios cover:

- the clock starting at the first package;
- the clock surviving a restart;
- deadline classification;
- every installer type going through `winget install` with its verified download;
- the tampered-cache fallback;
- a source that has moved on;
- a failed attempt reusing the download;
- Microsoft Store packages never being downloaded;
- concurrency and one installation at a time;
- prefetch and cache reuse across a restart;
- low-disk batching;
- interrupted downloads;
- recovery reusing the cache;
- the export index;
- staging refusing a link.
