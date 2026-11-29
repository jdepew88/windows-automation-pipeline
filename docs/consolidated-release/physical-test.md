# Physical acceptance test (schema 13)

The automated suites simulate every Windows boundary: Setup, OOBE, powercfg, the registry, WMI, WinGet, Windows Update and the firewall. They cannot prove real Windows Setup behaviour. Run this checklist on a spare computer that can be wiped, or on a Hyper-V Generation 2 VM where noted.

Steps 1–7 and 16–18 overlap with `docs/deployment-experience/physical-test.md`; one run covers both.

## Before you start

1. Write down the spare computer's power plan (`powercfg /getactivescheme`) and its sleep timeouts.
2. Note its display or displays: model, size and native resolution (Settings › Display).
3. Generate the packages on `https://deploy-wdb.pages.dev` with the owner defaults and your name:
   - **A:** Desktop, Ethernet, Office LTSC 2024 Pro Plus, LAN monitoring on.
   - **B:** Laptop, touchscreen as appropriate, "No network / configure later", account password set.
   - **C:** Wi-Fi with SSID and password (laptop, or a VM with a Wi-Fi adapter).
4. Each ZIP has exactly three root items: `autounattend.xml`, `WindowsDeployment\` and `Windows-Deployment-Builder.json`.
5. Copy those three items to the root of a Microsoft Windows 11 installation USB drive. Do not delete or replace any existing files on the drive.

## Checklist

| # | Check | Expected |
|---|---|---|
| 1 | Local account without Microsoft account prompts (A with Ethernet, B with no network) | No Microsoft account or account-creation page; you are signed in to the local account. If a network page cannot be skipped, record the Windows build. |
| 2 | Setup with Ethernet (A) | No Wi-Fi page; the deployment starts after the first sign-in. |
| 3 | Setup with Wi-Fi (C) | The computer joins the network during setup. `C:\ProgramData\WindowsDeploymentBuilder\Network\wifi-result.json` records it, without the key. |
| 4 | Offline setup (B) | Setup completes. The website warned "No internet connection configured". Online stages wait for a network, then report Offline. |
| 5 | Automatic computer naming | `hostname` shows `<Name>-Desktop` (A) or `<Name>-Laptop` (B). |
| 6 | No sleep during long installations | Untouched for longer than the sleep timeout, it does not sleep. `powercfg /getactivescheme` shows "WDB Deployment (temporary)". |
| 7 | Power restored after success | The original plan is active again and the temporary plan is gone. The report's Power section says "succeeded (verified)". |
| 8 | Power restored after a simulated failure | Switch off at the wall during the applications, resume, then end with Deployment Recovery or at the deadline. The original plan comes back and the PowerGuard task is gone. |
| 9 | Windows Update and preview updates | The report lists the cumulative preview, .NET preview and optional drivers as installed. Afterwards, Settings › Windows Update offers nothing that the report claims is installed. Record any difference. |
| 10 | Display scaling after the graphics drivers | See "Display scaling" below. |
| 11 | Get Help and Get Started removed | Neither is in Start › All apps. `Get-AppxPackage *GetHelp*,*Getstarted*` returns nothing for the new user. |
| 12 | Empty Start and taskbar pins | No pinned apps in Start; the taskbar has no pinned icons (Start, search and File Explorer still work). |
| 13 | Recent activity cleanup | No recent files in Start, Jump Lists or File Explorer Home, and no "Recently added" list. After switching them back on in Settings › Personalization › Start, they appear. |
| 14 | Office (A) | Installed once, after the applications. Word opens. The health report shows the edition and activation state. |
| 15 | Accurate application progress | See "Application progress" below. |
| 16 | LAN monitoring from another computer (A) | The address from the progress window opens on another computer on the same network. It shows the device type, stage, application groups and power status, and has no controls. From a guest network or VLAN it is expected to fail. |
| 17 | Monitoring and firewall cleanup | After the final-results period, `Get-NetFirewallRule -Name WindowsDeploymentBuilder-Monitor` returns nothing and the StatusServer task is gone. Recovery option L revokes the old address within a minute. |
| 18 | Profile JSON reimport and regeneration | Import `Windows-Deployment-Builder.json` on the website and re-enter the password when asked. Change one setting and generate. Only that setting differs in the new `autounattend.xml`. |

### Display scaling

After the deployment report appears:
1. Read `C:\ProgramData\WindowsDeploymentBuilder\reports\display-scaling.json`. Note the status, each display's resolution, inches, ppi and percent.
2. Compare the native resolution with Settings › Display. The resolution must not have changed.
3. Sign out and back in:
   - **Applied:** Settings › Display shows custom scaling at the reported percent.
   - **KeptWindowsRecommendation:** Windows' own value is shown, and no custom scaling.
4. For each display, record whether the result is comfortable, and what you would have chosen.
5. Laptop only: connect an external monitor and note the result. A custom value applies to both until "Turn off custom scaling and sign out" is used.
6. Check the health report: the *Display scaling* finding under Hardware and drivers matches the JSON.

### Application progress

During the applications stage, open the progress window or the LAN monitor.
- While one large application (for example Visual Studio or Office) installs, the monitor shows "Installing <app> since <time>" and "Engine last checked in" within the last two minutes. It does not show "No progress detected".
- The groups (verified, installing, pending, after a restart, not verified yet, skipped, failed, need a person) add up to the selected total.
- If something stops (for example an installer waiting for input), record what the monitor showed and when.

## Send back

- The diagnostics ZIP (Deployment Recovery, option 6) for each package.
- `display-scaling.json`, `power.json` and `autologon.json`.
- Screenshots or notes for OOBE, display scaling and the monitor.
- The Windows build (`winver`).
