# Handoff: application engine, catalog, tiers and scheduling (Agent 2)

Branch `feature/pd5-application-engine` (from `054694a`). Deployment-5 figures are reported by the owner,
not re-verified from logs; deployment-4 figures come from its report (read-only). Nothing was installed.

## Commits

| Commit | What |
| --- | --- |
| `29b3dcc` | `scripts/verify-winget-ids.ts`: only a 404 means "not found"; throttled/failed requests are retried and reported as `ERR` |
| `b241863` | .NET Framework 3.5 as the Windows optional feature NetFx3 (`system.optionalFeatures.netFx3`, default unchanged) |
| `6c5a959` | Catalog: removals, PowerISO availability, SUPERAntiSpyware bulkExcluded, schema-16 metadata, installation tiers, verification evidence, coordination setting |
| `7596bc4` | Application engine 1.11.0 source (+ TS config, result schema, Pester scenarios) |
| `1531135` | Signed release app-engine-1.11.0 (source `7596bc4`) |
| `4a4f40b` | EngineRelease/Deployment Pester tests expect 1.11.0 |
| (last) | Docs: catalog audit, bundled-software audit, this handoff, regenerated application samples and settings mapping |

Signed engine **1.11.0**, release manifest `release/application-engine/wdb-engine-release.json`
(SHA-256 `3CD329E5F1B67847A8857D125B4FA2A44B4A4F1A2E006F820631896460DE0574`), key
`SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs`; ApplicationEngine.ps1 SHA-256
`AA6C5067AF9C0196A946D638FE9B32D00A712F540757FAE5A816B9FF12AE6935`. `release-engine.ts check` and
`verify` pass. Not tagged, no GitHub release (lead). **Any later change to ApplicationEngine.ps1,
WinGetBootstrap.ps1, Install-ApplicationEngine.ps1 or WdbMigration.ps1 needs re-signing.**

## Catalog

- **278 entries** (254 WinGet, 12 Store, 4 portable, 8 manual); **Install All eligible: 254** (was 288 / 264).
- Removed to `excluded` with `removed.date = 2026-12-03`: PlayStation Plus, Windsurf, Blender, Amazon Kindle,
  Glary Utilities, GeForce NOW, NZXT CAM, Logitech G HUB, AOMEI Backupper Standard (owner decision with
  the reported failure; the WinGet packages still exist), Termius (installer failure, hash verified OK, no
  verified fix), .NET Framework 3.5 (now NetFx3).
- PowerISO: `availability.status = unavailableUnattended` (publisher 9.5 vs manifest 9.4.0.0, PR open).
- SUPERAntiSpyware: `bulkExcluded` + `selectionWarning` (code 52 drivers SASKUTIL/SASDIFSV).
- Profiles: revisions 1 and 2 frozen and still name removed apps (resolved as removed, never recommended);
  revision 3 (current) only lost **optional** references (kindle, geforce-now, psplus, blender, windsurf,
  termius, logitech-ghub, nzxt-cam); defaults unchanged, so **no revision bump**.
- Security products (Agent 3's security-products.json, applied at the lead's request): Avira/Avast/AVG/Malwarebytes/SUPERAntiSpyware descriptions, warnings, availability records and `securityCenterName`; `bulkExcluded` for Avira (quarantined WDB components) and SUPERAntiSpyware. **Bitdefender Antivirus Free** added as a **manual** entry with `conflictGroup: 'realtime-antivirus'` (no package; never the Store Total Security trial XP9K931FWBP5V5). ESET NOD32 not added (paid/trial). New optional field `securityCenterName` (catalog.ts). Install All honours `bulkExcluded` and never selects a primary real-time antivirus.
- Ubuntu 24.04 is `silent` (first-start user name/password is setup, never a failure; never auto-started).
- Evidence: see [catalog-audit.md](catalog-audit.md); bundled software: [bundled-software-audit.md](bundled-software-audit.md).

## Metadata the lead's UI must render (catalog.ts / priority.ts)

| Field | Where | Render |
| --- | --- | --- |
| `recommended?: { by: 'wdb', note }` | `CatalogEntry.recommended` | creator recommendation badge + note. **No entry carries one yet** (no owner list was given) |
| `availability?: { status, reason, checkedAt }` | `CatalogEntry.availability`; helper `unavailableUnattended(entry)` | when `unavailableUnattended`: visible, not installable unattended, show reason + date (PowerISO) |
| `bulkExcluded?: string` | `CatalogEntry.bulkExcluded` | "Not included in Install All" with the reason (SUPERAntiSpyware) |
| `tags?: ['essential']` | `CatalogEntry.tags` | optional "Everyday Essential" marker |
| `securityCenterName?: string` | `CatalogEntry.securityCenterName` | security panel / verification: the brand word Windows Security shows (Avira, Avast, AVG, Malwarebytes, Bitdefender) |
| Install tier | `installTier(entry)` → `0..6 \| 'security'`; `TIER_LABELS`, `TIER_ORDER`, `ESSENTIAL_ORDER`; `PlannedPackage.tier` | tier label in plan/review; never a selection |
| Install All held reasons | `bulk.ts` `HeldReason` adds `'unavailable'` and `'excluded'`; `HELD_LABEL` has their labels | the held list must show both new reasons |
| Planned package | `PlannedPackage.unavailable?: { reason, checkedAt }` | resolution is `unresolved`; reported as Skipped |

`installPriority()`/`PRIORITY_LABELS` (1–5) still exist as a derived compatibility view.

## Import notice API (removed apps)

- Per package: `resolveSelection(sel)` → the removed app is a `PlannedPackage` with `resolution: 'unresolved'`,
  `excludedFromCatalog.removed`, `reason` = "X is no longer in the WDB catalog: it was removed from the
  automated catalog on D. <reason> It stays in this profile for reference and is not installed; remove it or
  choose another application. Nothing replaces it automatically."; a `warning` notice with the same text.
- Summary for an import dialog: `catalogRemovals(result)` (selection.ts) → `{ names, keys, message }`,
  message "No longer in the WDB catalog: A, B. They are kept in the saved selection for reference, never
  installed, and nothing replaces them." (`''` when none).
- Generation: warnings only (never errors); `applicationsConfig().unresolved[]` has `removed: true` →
  engine status Skipped. PowerISO-like `unavailable` entries use the same `removed: true` flag.

## Engine 1.11.0 (contracts §3/§4)

- Config (TS `applicationsConfig`): `coordination.windowsUpdate.readyMarker`
  (`C:\ProgramData\WindowsDeploymentBuilder\state\windows-update.ready.json`), `restartOwner: 'orchestrator'`
  (`APP_RESTART_OWNER`), `restartRequestsDir` (`...\state\restart-requests`, also for the security run),
  per package `tier` and `iconId` (= catalog id).
- `concurrent` gate: ready marker, or WU final/result/Offline (`phase` or `lifecycle`), or
  `waitForUpdatesHours`; also opens the driver-stage gate. Downloads/hash checks start at once even with
  `prefetchDuringUpdates` off. `updatesFirst` unchanged.
- Restart: with `restartOwner = orchestrator` → `restart-requests\applications.json` (security run:
  `securitySoftware.json`) `{ owner, reason, requestedUtc, bootTimeUtc, resume: 'install' }`, phase/return
  `WaitingForRestart`, reboots counted; no installs while its request of the current boot exists. The
  engine does **not** delete old requests (orchestrator does, contracts §4).
- status.json adds `currentPackage {id,name,iconId,tier,operation,startedUtc}` (operation: `waitingForLock`,
  `check`, `download`, `install`, `verify`; `null` when idle), `counts {processed,verified,failed,unverified,pending}`,
  `downloads {active,verifiedCached}`, `lastProgressUtc`, `heartbeatUtc` (every write), `stageElapsedSeconds`.
- result.json: `timing.breakdownSeconds {wingetInit,resolution,download,hash,waitingForDownload,staging,waitingForLock,install,verification,retryDelay,gapBetweenInstalls}`,
  `timing.cacheMissReasons`, per package `timing.*Seconds` and `cacheMissReason` (schema updated in results.ts).
- Re-downloads: a cached install is pinned to the downloaded version (`--version`); if that version left the
  source it installs online at once (`versionLeftSource`). Deployment 4 reported "43 installed with their
  verified download, 53 downloaded again by WinGet", with downloads that ran exactly 1800 s (= the 30 min
  download time limit, e.g. VS Code, Epic): many misses were timed-out prefetches; the reason is now recorded.
- Per-user verification: 3 × 20 s re-checks, then an end-of-queue check, then Failed (never exit code alone).
- Runtime limit default stays 4 h (status `runtime.limitMinutes`, plan text); unattempted = NotAttempted.

## Lead-owned files touched (minimal)

- `src/engine/schema/profile.ts` (`optionalFeatures.netFx3`), `src/engine/profiles/migrations.ts` (15→16 adds
  `netFx3: 'unchanged'`), `profiles/owner-default.json` (`netFx3: unchanged`), `src/ui/layout.ts` (path added).
- Tests: `tests/unit/helpers.ts`, `generate.test.ts` (netFx3 in old-default helpers), `final-refinements.test.ts`
  (queue order: runtimes now precede Chrome), `final-defaults.test.ts` (held reasons), `consolidated-release.test.ts`
  (engine 1.11.0), `tests/powershell/Deployment.Tests.ps1` (engine 1.11.0), `applications-generate.test.ts`
  (owner default `concurrent`; Phase-2 profile keeps `singleRun`).
- Not touched, lead must update: e2e constants (`tests/e2e/final-defaults.spec.ts` ELIGIBLE 264 → **254**,
  `quick.spec.ts` and `unified-catalog.spec.ts` 288 → **278**); snapshots `generate`/`components`
  (engine text, release pin 1.11.0); `tests/unit/profiles.test.ts` expects `coordination: 'updatesFirst'`
  for owner defaults (now `concurrent`). The lead's manifest should carry
  `failureHandling.orchestrator.restartOwner = 'orchestrator'` and the coordinator must honour
  `restart-requests\applications.json` / `securitySoftware.json`.
- For Agent 3: `DeploymentInventory.ps1` resolves the profile of the running account when no SID is given
  and expands Run commands in its own context; as SYSTEM this yields `systemprofile` paths (catalog-audit.md).

## Tests run

| Suite | Result |
| --- | --- |
| Pester `tests/powershell/Applications.Tests.ps1` | **160 passed, 0 failed** (9 new 1.11.0 scenarios: concurrent gate + timeout/offline, restart request, tier queue, prefetch order, per-user registration, telemetry, version pin/cacheMissReason, timing) |
| Pester `tests/powershell/EngineRelease.Tests.ps1` (fixture) | **16 passed** |
| vitest (`--maxWorkers=1`): applications-pd5 (new), app-profiles, applications-generate, applications-model, catalog-audit, catalog-compat, unified-catalog, download-first, engine-release, live-profile-selection, catalog-phase10, app-preview, quick, manager, manager-fixes, fresh-install-package, migration, recovery | pass |
| Remaining failures seen in shared files (not mine) | final-defaults / consolidated-release / registry / profiles: schema-16 history and Windows Update defaults (`windowsUpdate.drivers`, `lifecycle`, display) and generate/components snapshots — lead / Agent 1 / Agent 3 |

## Limitations

- No deployment-5 logs: the 11 failures and 7 unverified apps were analysed from manifests and code only.
- Corsair iCUE 5 has no evidence-backed verification name/path; it may stay unverified.
- The per-user registration wait adds at most 60 s per affected package (only when the first check finds nothing).
- The restart-request path relies on the lead's coordinator; without it the stage stays `WaitingForRestart`.
- Download time-outs during prefetch (deployment 4) were not reproduced; only their reason is now recorded.
