# Final defaults, application profiles and USB workflow cleanup (2026-11-30)

A focused cleanup on top of application engine 1.8.0 and Windows Update engine 2.2.0, which are
unchanged. The larger Application Manager redesign stays postponed until after the next physical
installation test.

## Everyday / Home: TeraCopy and HWMonitor

Built-in application profiles **revision 3** (`src/data/apps/profiles.json`). The Everyday / Home
profile (`everyday`, called "Everyday Essentials" in the schema 3 profiles) now selects:

Zoom Workplace, Microsoft Teams, LibreOffice, Everything, **TeraCopy**, **CPUID HWMonitor**,
Revo Uninstaller.

| App | WinGet id | Verified (winget-pkgs, `winget show`, 2026-11-30) | Install | Verification evidence |
|---|---|---|---|---|
| TeraCopy | `CodeSector.TeraCopy` | 4.0.5, publisher Code Sector, exe, Scope machine, silent `/exenoupdates /exenoui /quiet /norestart` | WinGet download-first | WinGet record + Apps & Features prefix "TeraCopy" |
| HWMonitor | `CPUID.HWMonitor` | 1.68, publisher CPUID, Inc., inno (WinGet supplies the silent switches), Scope machine, x86, ProductCode `CPUID HWMonitor_is1` | WinGet download-first | WinGet record + Apps & Features prefix "CPUID HWMonitor" |

The Apps & Features names come from a computer where WinGet had installed both (`winget list`:
"TeraCopy", "CPUID HWMonitor 1.55"); neither manifest lists AppsAndFeaturesEntries. They were added
to `catalog.json` and to the audit overrides in `scripts/audit-catalog.ts`. Both are `upgrade:
winget` in the Application Manager policy.

HWiNFO (`REALiX.HWiNFO`) was never a default of Everyday / Home in revision 2; it stays in the
catalog and remains a default of IT Technician / Network Engineer. TeraCopy is still a Core
Essentials recommendation; ticking several profiles selects each app once.

Saved configurations are never changed silently: revision 2 is frozen in `profiles-v2.json`
(revision 1 in `profiles-v1.json`). A deployment or saved custom profile keeps the revision it was
created with; "Use the new profile defaults" adopts revision 3 explicitly and keeps the ticked
profiles and individual additions and removals.

## Windows defaults for new profiles

| Setting | New default | Effect when on | Notes |
|---|---|---|---|
| Hide recently opened files (Start, Jump Lists and File Explorer) | **On** | `Start_TrackDocs = 0` for every new user (default user hive) | Each user can turn it back on in Settings. |
| Hide the "Recently added" list in Start | **On** (now shown in Basic) | Policy `HideRecentlyAddedApps = 1` (Remove "Recently added" list from Start Menu) | Microsoft documents it for Windows 10 1703 and later; Windows 11 is not listed separately, so a Start design that ignores it can still show new apps. |
| Prevent Windows Insider enrollment | **Off: not configured** | When on: `AllowBuildPreview = 0` ("Toggle user control over Insider builds") | Off writes nothing. Microsoft documents this policy only up to Windows 10 1703, so on Windows 11 it may have no effect. Optional Windows Update previews (cumulative and .NET) are separate and unchanged. |

Only `profiles/owner-default.json` changed. Imports keep every explicit value; only fields missing
from a file are filled from the defaults, and older schema migrations set the earlier values
explicitly.

## USB preparation

The USB Preparation Assistant was removed (see `../phase-7-usb-media-preparation/README.md`). Every
surface shows the same section, **Prepare Your Windows Installation USB**, from
`src/engine/usb.ts`: the official link, five steps, the three WDB root items, extract-don't-copy,
keeping Microsoft's files, replacing an earlier deployment (no automatic backup), and the optional
read-only check `setup.ps1 -Verify`, which now also verifies the answer file next to
`WindowsDeployment` against the manifest.

Surfaces: Deployment package page (and its sidebar entry), Quick Deployment review, the Review
page's next steps, `README.txt` and `docs\INSTALLATION.txt` in the ZIP, the driver and backup notes,
`docs/phase-4-usb-deployment/usb-preparation.md` and the project README.

## Tests

- `tests/unit/defaults-cleanup.test.ts`: profiles, de-duplication, saved and imported choices,
  privacy and Insider defaults, preview updates, profile round trip.
- `tests/unit/usb.test.ts`: the five steps and link, the retired assistant absent from every source
  file and the package, root items, manifest integrity, no Microsoft media paths in the ZIP, the
  `media` block, the read-only verify code.
- `tests/powershell/Deployment.Tests.ps1`: `setup.ps1 -Verify` on a simulated Media Creation Tool
  drive (answer file accepted, edited or missing; nothing on the drive changes).
- `tests/e2e/usb.spec.ts`, `deployment-experience.spec.ts`, `app-review.spec.ts`,
  `drivers.spec.ts`.
