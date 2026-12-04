# Post-deployment 5 engineering pass (profile schema 16)

These are the lessons from physical deployments 4 and 5, applied to prepare deployment 6.

- **Evidence:**
  - The deployment-5 diagnostics were **not available** on the development computer, so its figures
    are as reported by the owner.
  - Deployment 4's report was read only as supporting evidence; nothing from it is in the
    repository.
- **Testing:** everything was tested on simulated computers. Nothing is physically validated.

| Component | Before | After |
| --- | --- | --- |
| Profile schema | 15 | **16** |
| Windows Update engine | 2.3.0 | **2.4.0** (Retry Windows Update 1.2.0) |
| Application engine (signed) | 1.10.0 | **1.11.0**, release `app-engine-1.11.0` |
| Health engine | 1.4.0 | **1.5.0** |
| Display scaling | 1.0.0 | **1.1.0** |
| Catalog | 288 entries (264 in Install All) | **278** entries (254 in Install All) |

## Documents

| File | Contents |
| --- | --- |
| [contracts.md](contracts.md) | Shared contracts: the schema, Windows Update lifecycle states, ready marker, finalize signal, restart requests, telemetry, file ownership |
| [windows-update.md](windows-update.md) | The update lifecycle, driver policies, exact recovery commands |
| [catalog-audit.md](catalog-audit.md) | Removals, PowerISO and Termius investigations, the availability audit, the unverified applications |
| [bundled-software-audit.md](bundled-software-audit.md) | Preliminary Ninite-style cleanliness audit, with evidence and confidence |
| [security-products.md](security-products.md) | Defender, Bitdefender Free, ESET, AVG, Avira, Avast and Malwarebytes findings |
| [deployment-6-checklist.md](deployment-6-checklist.md) | Owner test profile and the physical-run checklist |
| handoff-*.md | The specialists' detailed hand-offs (signatures, tests, limitations) |

## Behaviour in one page

1. **Windows Update stays open for the whole deployment** (`lifecycle: untilFinalization`).
   - Its first pass handles the servicing prerequisites and the **missing drivers**: network,
     display, chipset, audio, then the rest. Storage controllers that still have a working inbox
     driver are never replaced.
   - It then writes `state\windows-update.ready.json`.
   - From there it searches again:
     - after installations and restarts;
     - every `recheckIntervalHours` (3);
     - a final time when the orchestrator writes `state\finalize-requested.json` (once the
       applications, Office and settings are final, or at the deadline).
   - An empty search is recorded as "no additional applicable updates were found during this
     search".
2. **Driver policy `resolveMissing`** (the new default) installs Windows Update drivers, optional
   ones included, for devices that:
   - have a problem code;
   - are unknown;
   - or run on a generic fallback driver.

   Drivers for absent hardware are never installed. The independent driver engine stays an
   explicit opt-in.
3. **Applications start once the ready marker exists** (`coordination: concurrent`). Metadata and
   verified downloads start at once.
   - Installers and Windows servicing share one install lock, which is never held during searches
     or downloads.
   - A waiter announces itself, so Windows Update is not starved.
   - The install order follows the tiers: runtimes, Everyday Essentials (Chrome, 7-Zip, SumatraPDF,
     Notepad++, TeraCopy, Everything, Bitwarden), productivity, development, media, gaming, heavy
     software, then security (a separate final stage).
4. **One restart authority.** The engines write `state\restart-requests\<owner>.json` and stop at a
   safe point. The orchestrator restarts when nothing installs, under its own bounds. At the limit it
   writes `state\restart-declined.json`, and the engines continue and report the restart as a
   follow-up.
5. **Readiness before the security software.** Before any third-party antivirus runs, WDB checks:
   - Device Manager: the problem class and hardware IDs of each device;
   - the graphics driver;
   - the display scaling (125 % by default, deferred while on the Basic Display Adapter).

   Then the **primary report** is written once (`reports\deployment-report-primary.*`, also copied to
   Public Documents). The third-party antivirus comes after that.
6. **Security.** Microsoft Defender is the WDB recommendation, and at most one primary real-time
   antivirus can be selected.
   - Bitdefender Antivirus Free **cannot be installed unattended**, so it is offered as a manual
     follow-up.
   - Avira carries a compatibility warning.
   - SUPERAntiSpyware is excluded from Install All (driver code 52).
   - Protection is reported active only when Windows Security confirms it.
7. **Website:**
   - the security choice comes first;
   - the WDB recommendations are shown;
   - Everyday Essentials are shown first, in a display order independent of the install order;
   - "Regarding your peripherals" gives official support links and a DuckDuckGo helper;
   - the driver policy is available in Quick Deployment;
   - the review shows the update lifecycle, driver policy, first-launch tasks and installer
     limitations.

Older profiles (schema 15 and earlier) migrate without changing behaviour: single Windows Update
run, the same driver choice, and applications after Windows Update.

## Deferred

- The Start Menu Organizer and startup-application cleanup. There are hooks before the security
  stage, but they do nothing yet.
- A curated (Ninite-style) package engine, private package import, PlayStation recipes.
- Hardware-aware peripheral detection, parallel installer execution, the Deployment Monitor &
  Reporting 2.0 redesign, technician fleet management.
