# Consolidated improvement release (schema 13)

This release builds on the deployment experience release (schema 12, PR #5), which already provides:
- device type and touchscreen;
- automatic computer naming;
- the local account and OOBE bypasses in Basic Setup;
- the Ethernet / Wi-Fi / offline choice and its warning;
- temporary sleep prevention with restoration;
- the Office page;
- the three-item ZIP with the reusable profile;
- LAN monitoring with token expiry and revocation;
- the PXE architecture note.

This release adds what was still missing and keeps everything else as it was.

## New in this release

| Area | Change |
|---|---|
| Display scaling | New `display` section (Hardware & Drivers page): **Automatically optimize display scaling** (on for new profiles), rule *Recommended* or *Fixed*. Runs at the end of the deployment, after Windows Update, the driver stage and their restarts. |
| Application progress | Application engine **1.7.0**. Every application is counted in exactly one group: installed (verified), installing, pending, waiting for another stage, after a restart, not verified yet, skipped, failed, need a person. The groups add up to the total. The status carries the running installer's start time and time limit, plus a heartbeat every minute while it runs. |
| Monitor | The LAN and local monitor show the groups, the installer start, the engine's last check-in and the device type. The progress window shows the groups too. |
| Stale detection | A slow installer that still sends heartbeats is *active*, not stalled. With no heartbeat and no status for longer than the limit, the stage is *blocked* (stale), as before. A user-context stage counts the heartbeat as running. |
| Taskbar | **Custom pinned icons**: a `TaskbarLayoutModification.xml` with a `CustomTaskbarLayoutCollection`, validated and embedded through the same mechanism as the empty layout. |
| Review | Basic review › Personalization now lists *Recent activity* and *Display scaling*. |
| Health | New informational finding `drivers.displayScaling`, read from `reports\display-scaling.json`. |

## Display scaling

**Detection** (as SYSTEM, read-only):
- each active display's native resolution: the EDID preferred mode, from `WmiMonitorListedSupportedSourceModes`;
- its physical size, from `WmiMonitorBasicDisplayParams`;
- the graphics adapters, from `Win32_VideoController`.

**Rules by resolution** (the shorter side):

| Native resolution | Scaling |
|---|---|
| 1280 × 720, 1366 × 768 | 100% |
| 1920 × 1080, 1920 × 1200 | 125% |
| 2560 × 1440, 2560 × 1600 | 125% |
| 3840 × 2160 | 150% |
| larger | 200% |

**Size adjustment**, by pixels per inch (ppi), when the display reports its size:
- below 105 ppi (for example a 24" or 21.5" 1080p monitor): 100%;
- 1080p at 160 ppi or more (13.3"): 150%;
- 1440p or 1600p at 180 ppi or more (14"): 150%;
- 4K at 200 ppi or more (15.6" and 17" laptops): 200%.

**Applying:**
- One display, or several displays that all need the same value above 100%: the deployment user gets Windows' documented custom scaling. That is `HKCU\Control Panel\Desktop`, `LogPixels = 96 × percent / 100` and `Win8DpiScaling = 1`. It takes effect at the next sign-in.
- Settings › Display then offers *Turn off custom scaling and sign out*, which returns to Windows' per-display choice.

**Not applied:**
- **100% expected:** Windows' own choice is kept, so no custom scaling is switched on.
- **Mixed displays** (for example a 150% laptop panel and a 100% monitor): each keeps Windows' per-display recommendation, because custom scaling would force one value on all of them.
- **Basic display driver only, no EDID, or the displays could not be read:** manual follow-up in the report and the health report.

**Never done:**
- changing the resolution;
- undocumented per-monitor `DpiValue` keys.

**Testing:** every Windows boundary goes through adapters (`Get-WdscDisplays`, `Get-WdscVideoControllers`, `Invoke-WdscUserRegistry`), which refuse to run when `WDB_NO_SYSTEM_CHANGES` is set.

**Limitations:**
- A display connected later, such as a docked monitor, gets the same custom value until custom scaling is turned off.
- The deployment cannot read Windows' own recommendation from its service context. The size-adjusted rules approximate it, and 100% is deliberately left to Windows.
- Only the deployment account gets the value; other accounts created later use Windows' default.

## Migration

Schema 12 → 13:
- `display` is added with `optimizeScaling: false`, so an older profile generates exactly what it generated before. The import notice says how to turn it on.
- `taskbar.customLayoutXml` is added empty.

New profiles get display scaling on.

The embedded manifest now records the device type (`windows.deviceType`, `windows.touchscreen`) for the monitor. A schema 12 profile that chose a device type therefore gets a slightly different answer file: one more manifest field, with no change in behaviour. The application engine 1.7.0 also changes the answer file of every package that installs applications. Profiles saved before schema 12 (device type unspecified) are unaffected by the device field.

## Unchanged and verified

These stay as they were, and the tests confirm it:
- Windows Update Engine 2.1.0 (preview updates on by default and independently switchable);
- the driver engine;
- Office LTSC;
- the power guard;
- monitor token authentication;
- the three-item ZIP.

The package folder keeps the name `WindowsDeployment/` (not `deployment/`): the answer file, the USB Preparation Assistant and the recovery tool use that path, and renaming it would break packages already on USB drives.

See `physical-test.md` for the hardware checklist.
