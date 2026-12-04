# Handoff: system readiness, security and final reporting (Agent 3)

This is branch `feature/pd5-system-readiness`, based on `054694a`. It was not pushed or merged.

Everything was tested with simulated computers only. The deployment-5 devices and events come from
the owner's description; they were not re-verified from logs, because the diagnostics are not on the
development computer.

The deployment-4 report (`WDB attempt 4 results\deployment-report.txt`) was read only. It supports two
findings: a code-43 USB descriptor failure, and an "Unknown device" with no hardware ID. Nothing from
it was copied into the repository.

## Versions

| Component | Before | After | Where |
| --- | --- | --- | --- |
| Health engine | 1.4.0 | **1.5.0** | `DeploymentHealth.ps1`, `src/engine/health/index.ts` |
| Display step | 1.0.0 | **1.1.0** | `DisplayScaling.ps1`, `src/engine/display/index.ts` |

## Functions the lead calls (from `DeploymentOrchestrator.ps1`)

All of them live in `Complete-Deployment.ps1`, which the orchestrator already dot-sources. None of
them throws.

### 1. `Write-WddPrimaryReport $Manifest $Paths $State $Snapshot`

**When:** call it in `Step-WddSecurityRelease`, after `reports\main-deployment.json` is written and
**before** `Set-WddTaskEnabled`. Then save the state, because the function records
`State.primaryReport` and `State.preSecurityHooks`.

**What it does:**
- runs the integration hooks once (`Invoke-WddPreSecurityHooks`; see below);
- collects the Start menu and startup inventories if the snapshot has none (`Invoke-WdiInventory`
  into `reports\`);
- calls `Get-WddDeviceReadiness`;
- writes `reports\deployment-report-primary.json` and `reports\deployment-report-primary.txt`
  **once**, with `FileMode.CreateNew`. It is never overwritten;
- copies both, the inventories and `main-deployment.json` to
  `Public Documents\WDB Reports\<packageId>\`, through `Get-WddReportExportRoot`. This is the
  existing public report folder; an existing primary copy there is kept.

**Returns:** `[ordered]@{ status = 'Written' | 'AlreadyWritten' | 'Failed'; json; text; exported; message }`.

**Content of the JSON** (the same fields as the final report, plus these):
- `reportKind = 'primary'`, `final = $false`, `mainDeploymentOverall`;
- `overall = 'SecurityInstallationPending'` and `outcome = 'InProgress'` when a security stage exists;
- `deviceReadiness`, `securityResult` (state `pending`), `officeDetails`, `integrationHooks`, `inventory`;
- a remaining task: "Security software: final installation pending …".

The text starts with:

> PRIMARY deployment report … THE DEPLOYMENT IS NOT COMPLETE: the final security installation is pending.

Suggested call:

```powershell
$p = Write-WddPrimaryReport $Manifest $Paths $State $Snapshot
if ($p.status -eq 'Failed') { Write-WddLog "Primary report: $($p.message)" 'WARN' }   # do not block the release on it
```

### 2. `Get-WddDeviceReadiness [-Paths $Paths]`

Read-only (contract §5). `-Paths` is optional; with it, the function can tell where the graphics
driver came from.

It returns `[ordered]@{ … }` with these fields:

- **Inventory:** `checkedUtc`, `inventory` (`'ok'` or `'failed'`), `error`.
- **Counts:** `devices`; `ok` (devices without problems, generic ones included); `counts`
  (`missingDriver`, `hardwareFailure`, `signature`, `disabled`, `other`, `pendingRestart`,
  `generic`); `problemCodes` (`{ '28': n, … }`).
- **`problems[]`:** each entry has `name`, `class`, `problemCode`, `problem`, `hardwareIds`, `kind`,
  `detail`, `vendor`, `guidance` and `driverSource`.
  - `kind` is one of `missingDriver | hardwareFailure | signature | disabled | other`.
  - `detail` is one of `noDriver | unknownDevice | usbEnumeration | deviceReportedProblem |
    firmwareOrResources | signatureNotVerified | disabledByUser | driverProblem | code<N>`.
- **`generic[]`:** devices on a generic driver; `detail` is `basicDisplay` or `genericAudio`.
- **`signatureFailures[]`**.
- **`pendingRestart[]`** (code 14) and **`restartPending`** (bool). **Contract deviation:**
  `pendingRestart` is a list, not a bool; use `restartPending` for the bool.
- **`graphics`:** `checked`, `state` (`ready | basicDisplay | noAdapter | unknown`), `adapter`,
  `provider`, `version`, `vendorId`, `basicDisplay` (bool or `$null`), `adapters[]`, `monitors`,
  `resolution` (current mode), `recommended` (EDID preferred mode, only when reported),
  `recommendedSource`, `driverSource`, `driverSourceText`, `guidance` and `errors[]`.
  - `driverSource` is one of `windowsUpdate | notByDeployment | outsideDeployment | none | unknown`.
    `windowsUpdate` is used only when `Updates\result.json` `drivers[]` lists a display driver.
    `outsideDeployment` is used when the primary report still showed the Basic Display Adapter.
- **`summary`:** says "No device problems detected (N devices)." only when `inventory = 'ok'` and
  both `problems` and `pendingRestart` are empty. With only devices waiting for a restart it says
  "No device problems other than …".

**New read-only adapters:**
- `Get-WddGraphicsAdapters`: Win32_VideoController plus Win32_PnPSignedDriver for the display class.
- `Get-WddMonitors`: root\wmi.

Both refuse to run under `WDB_NO_SYSTEM_CHANGES`. `Get-WddPnpDevices` now also returns `service`,
`manufacturer` and `deviceId`. `deviceId` is reported only for `ROOT\` software devices such as
`ROOT\LEGACY_SASKUTIL\0000`, never for hardware.

### 3. `Invoke-WddSecurityVerification $Manifest $Paths $State $Snapshot [-RequestRestart]`

**What it does:** writes `reports\security-result.json` and sets `State.security`. It returns the
result: `format`, `state`, `message`, `stage`, `products[]`, `securityCenter`, `activeProtection[]`,
`restartRequested` and `notes`. Each product has `name`, `packageIdentifier`, `installStatus`,
`state`, `registeredAs`, `scanner` and `message`.

**States:**
- `protectionActive`
- `installedPendingSetup`
- `installedNotRegistered`
- `failed`
- `notSelected`
- **`pending`** — the stage has no outcome yet. Contract addition: it is needed for the primary report.
- **`unverifiable`** — Windows Security could not be read. Contract addition: WDB never claims
  protection it cannot see.

**With `-RequestRestart`:** when a product reports `RequiresRestart`, the function writes
`state\restart-requests\security.json`:

```json
{ "owner": "security", "reason": "...", "requestedUtc": "...", "bootTimeUtc": "<this boot>", "resume": "verify" }
```

It writes this at most once per boot (contract §4) and never restarts the computer itself.

**Who calls it:**
- `Complete-WddDeployment` already calls it, without `-RequestRestart`, whenever the manifest has a
  security stage.
- The lead may also call it with `-RequestRestart` from the monitor when the security stage becomes
  final, before finalizing. `Step-WddRestartCoordinator` must count `security.json` as a restart
  reason.

**Read-only helpers:** `Get-WddSecurityResult` (the same, but writes nothing) and
`ConvertFrom-WddProductState`.

`Get-WddAntivirusProducts` now decodes with `ConvertFrom-WddProductState`, so "expired" no longer
counts as on, and it returns a `scanner` field.

### 4. Integration hooks (no-op placeholders)

- `Invoke-WddStartMenuOrganizerHook`
- `Invoke-WddStartupCleanupHook`

Both are run by `Invoke-WddPreSecurityHooks $Manifest $Paths $State`, which `Write-WddPrimaryReport`
already calls. Each returns `{ id, status = 'notImplemented', changed = $false, input, message }`.
The future stages replace the bodies; the call site stays the same.

### 5. Finalization (`Complete-WddDeployment`; no new call is needed)

The new order is:

1. Overall result and device report (as before).
2. **Security verification.** If the stage has no outcome, the reason says "…the deployment is not
   complete" and `Get-WddOverall` already gives `Incomplete`. If the outcome is anything other than
   `protectionActive`, a `Succeeded` result becomes `CompletedWithFollowUp`.
3. Overrides restored.
4. **`Get-WddDeviceReadiness $Paths`.**
5. **`Invoke-WddDisplayScaling $Manifest $Paths $State $readiness.graphics`**: the display step
   runs after the graphics readiness check, re-applied idempotently.
6. Report.

The final report adds:
- `reportKind = 'final'`, `deviceReadiness`, `securityResult`, `officeDetails`, `integrationHooks`
  and `logs.primaryReport`;
- text sections "Device readiness", "Security (verified with Windows Security)" and "Stages before
  the security software";
- the line "THE DEPLOYMENT IS NOT COMPLETE: the final security installation has not reached an
  outcome." whenever the security result is still `pending`.

`Export-WddReportFiles` also copies:
- `deployment-report-primary.txt` and `deployment-report-primary.json`;
- `security-result.json`;
- `display-scaling.json`.

### 6. Display (`DisplayScaling.ps1` 1.1.0)

The signature is now `Invoke-WddDisplayScaling $Manifest $Paths $State [$Graphics]`. `$Graphics`
is optional; without it the adapters are read as before.

**New status `Deferred`** while Windows uses the Microsoft Basic Display Adapter. Nothing is written,
`deferredReason` says why (with the current mode), and the result is a remaining task. It is not a
failure.

**New fields:**
- `requested`: the profile's fixed value, or the rule result;
- `actual`: read back from LogPixels;
- `verified`;
- `signOutRequired`: true after a write, and kept by `AlreadySet` in the same boot;
- `deferredReason`, `graphicsState`, `currentResolution`, `recommendedResolution`;
- `resolutionChanged` (always `$false`).

**Other rules:**
- A fixed value no longer needs the EDID resolution.
- The owner default (fixed 125%) is applied as it is. 150% is never substituted; only a value that
  is not a Windows step falls back to 125%, and the result says so in `detail`.

### 7. Health engine 1.5.0 (`DeploymentHealth.ps1`)

- `deployment-health.json` gains a **`systemReadiness`** section (`SystemReadinessSchema` in
  `contract.ts`) for the future monitor:
  - device problems by kind, with hardware IDs and problem codes;
  - `missingDrivers[]`;
  - graphics (`state`, `adapter`, `provider`, `version`, `basicDisplay`, `resolution`);
  - display (status, requested, actual, verified, sign-out, deferred reason);
  - security (recorded state beside Windows Security now);
  - `restartPending` and `outstandingTasks`.

  It holds counts and states only: no percentages and no ETAs.
- Code 52 has its own diagnosis kind, `signatureFailure`, added to `DEVICE_PROBLEM_KINDS`, with
  SUPERAntiSpyware guidance for SASKUTIL and SASDIFSV. It is never a "missing driver" and is never
  bypassed.
- A new finding, `security.thirdParty`, compares `reports\security-result.json` with Windows
  Security now. It appears only when the manifest has a security stage.
- The driver policy `resolveMissing` is now described in words (update scope and driver policy
  findings).
- The display finding shows requested, actual, verified and sign-out, and the reason for a deferral.

## Report file paths

| File | Written by | Overwritten |
| --- | --- | --- |
| `<dataRoot>\reports\deployment-report-primary.txt` / `.json` | `Write-WddPrimaryReport` | never |
| `<dataRoot>\reports\security-result.json` | `Invoke-WddSecurityVerification` | yes (newest verification) |
| `<dataRoot>\reports\deployment-report.txt` / `.json` | `Complete-WddDeployment` | as before |
| `<dataRoot>\reports\display-scaling.json` | `Invoke-WddDisplayScaling` | yes |
| `<dataRoot>\state\restart-requests\security.json` | `Invoke-WddSecurityVerification -RequestRestart` | once per boot |
| `Public Documents\WDB Reports\<packageId>\…` | `Export-WddPrimaryReport`, `Export-WddReportFiles` | the primary copy is kept |

## Security products

- `docs/post-deployment-5/security-products.md`: findings with their evidence and dates.
- `docs/post-deployment-5/security-products.json`: proposed catalog entries for the lead or Agent 2
  to apply.
  - Bitdefender Free: `unavailableUnattended`; Microsoft Defender is kept.
  - ESET NOD32: not added (paid, and a silent install would start a trial).
  - Avira: compatibility warning plus `bulkExcluded`.
  - SUPERAntiSpyware: warning plus `bulkExcluded`.
  - Avast: renamed to "Avast Free Antivirus".
  - Proposed optional field: `securityCenterName`.

## Files touched

**Owned by Agent 3:**
- `src/engine/deployment/scripts/Complete-Deployment.ps1`
- `src/engine/deployment/scripts/DisplayScaling.ps1`
- `src/engine/health/scripts/DeploymentHealth.ps1`
- `src/engine/health/contract.ts` and `src/engine/health/index.ts`
- `src/engine/display/index.ts` (version and `when` text)
- `tests/powershell/Health.Tests.ps1`, `HealthSim.ps1`, `HealthReadiness.Tests.ps1` (new) and
  `Display.Tests.ps1`
- `tests/unit/health.test.ts`

**Not owned by Agent 3:** none. `DeploymentOrchestrator.ps1` and `ProvisioningSim.ps1` were read only.

`HealthSim.ps1` now simulates `Get-WddGraphicsAdapters` and `Get-WddMonitors` for every suite that
loads it. It deliberately does **not** override `Get-WddAntivirusProducts`: the Refinements safety
test expects that one from `ProvisioningSim.ps1`.

## Lead actions

1. In `Step-WddSecurityRelease`, call `Write-WddPrimaryReport` before `Set-WddTaskEnabled`, then
   `Save-WddState`.
2. Make `Step-WddRestartCoordinator` honour `state\restart-requests\security.json` (owner
   `security`, valid only in its boot). Optionally call
   `Invoke-WddSecurityVerification … -RequestRestart` when the security stage turns final.
3. Apply `security-products.json` to the catalog, or hand it to Agent 2. For the Install All
   exclusions, the bulk-selection code must honour `bulkExcluded`.
4. Contract §5: accept two additions and one deviation.
   - the security states `pending` and `unverifiable`;
   - `pendingRestart` as a list plus a `restartPending` bool.
5. Regenerate the snapshots after integration: `tests/unit/__snapshots__/generate.test.ts.snap`
   embeds the changed scripts and health engine 1.5.0.
6. Optional: add `deployment-report-primary.txt` and `security-result.json` to the LAN monitor's
   final file list (`DeploymentStatusServer.ps1`).
7. Add `tests/powershell/HealthReadiness.Tests.ps1 -Fixture <dir>` to `npm run test:ps`. It uses the
   main fixture and `<fixture>\security`.

## Tests run

Each PowerShell suite ran on its own, one at a time, against a fixture generated from this branch's
final scripts (`vite-node tests/powershell/make-deployment-fixture.ts <dir>`).

| Suite | Result |
| --- | --- |
| `tests/powershell/HealthReadiness.Tests.ps1` (new) | 13 passed, 0 failed |
| `tests/powershell/Display.Tests.ps1` | 21 passed, 0 failed |
| `tests/powershell/Health.Tests.ps1 -Out <dir>` | 55 passed, 0 failed |
| `tests/powershell/Deployment.Tests.ps1` | 82 passed, 0 failed |
| `tests/powershell/Refinements.Tests.ps1` (lead's suite; touches the security finalization) | 16 passed, 0 failed |
| `npx vitest run tests/unit/health.test.ts --maxWorkers=1` | 28 passed |

**Health report schema.** The six `-Out` reports (A, B, E, F, K, W) were validated against
`HealthReportSchema`, including the new `systemReadiness` section. All passed.

**Baseline before the changes.** `Display.Tests` failed 10 of 19, because the schema-16 owner
default is a fixed 125%. These are fixed.

**Not run:**
- the other PowerShell suites (Monitor, Experience, Power, Drivers, Office);
- the full vitest suite;
- `generate.test.ts`, whose snapshots will need `-u`.

## Limitations

- Everything is simulated: the WMI classes, Windows Security Center and the user registry. Nothing
  was run on real hardware.
- The `productState` decode is undocumented by Microsoft (the widely used layout).
- Brand matching uses the first word of the product name to find the Windows Security registration.
  A product that registers under another brand name is reported as `installedNotRegistered`, which
  is conservative; a catalog `securityCenterName` field is proposed for this.
- The graphics driver source is reported as `windowsUpdate` only when the update engine's
  `result.json` `drivers[]` lists a display driver. Agent 1's result format must keep `drivers[]`
  with `device.class` and `device.hardwareID`.
- The "recommended" resolution is the monitor's EDID preferred mode. The resolution is never changed.
- Avira's account requirement could not be verified, because the vendor page refused automated
  access.
