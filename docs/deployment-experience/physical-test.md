# Physical acceptance test: deployment experience (schema 12)

Simulated tests cannot prove Windows Setup or OOBE behaviour. Run this on a spare computer that can be wiped, or on a Hyper-V Generation 2 VM where noted. Note the time before every step that changes something. Use an elevated Windows PowerShell for the checks.

## Before you start

1. Write down the spare computer's current power plan: `powercfg /getactivescheme`. Also note its sleep timeouts (Settings > System > Power).
2. Generate packages on `https://deploy-wdb.pages.dev`, owner defaults, with your name as the account:
   - **A:** Desktop, Ethernet, no password, Office LTSC 2024 Pro Plus, LAN monitoring on.
   - **B:** Laptop, touchscreen yes, "No network / configure later", account password set.
   - **C (VM only):** Wi-Fi with your network's SSID and password, and "Use this package for several computers" on.
3. Check that each ZIP has exactly three items at its root: `autounattend.xml`, `WindowsDeployment\` and `Windows-Deployment-Builder.json`.

## Checklist

1. **Local account without Microsoft account prompts.**
   - Install package A with Ethernet connected. Record every OOBE screen that appears.
   - Expected: no Microsoft account page and no account-creation page; the computer signs in to your local account.
   - Repeat with package B and no network at all. Same expected result. If a "Let's connect you to a network" page appears and cannot be skipped, record the Windows build: that is the documented limitation, and the fallback is Shift+F10, `OOBE\BYPASSNRO`.
2. **OOBE with and without connectivity.**
   - Package A: no Wi-Fi page.
   - Package B: no Wi-Fi page. The review in the website showed "Offline / manual connection required".
   - Package C (VM with a virtual Wi-Fi adapter, or a laptop): the computer joins the network during setup. `C:\ProgramData\WindowsDeploymentBuilder\Network\wifi-result.json` records it, without the key.
3. **Hostname.**
   - Package A: `hostname` returns `<Name>-Desktop`.
   - Package B: `<Name>-Laptop`.
   - Package C: `<Name>-LT-XXXX` (or `-DT-`) where XXXX is the end of the BIOS serial number (`(Get-CimInstance Win32_BIOS).SerialNumber`). It may take effect only after the deployment's first restart. Record when it appeared.
4. **No idle sleep during the deployment.**
   - While Windows Update and the applications install, leave the computer untouched for longer than its normal sleep timeout.
   - Expected: it does not sleep. `powercfg /getactivescheme` shows "WDB Deployment (temporary)", and the progress window shows "Deployment power mode active — automatic sleep temporarily disabled."
   - On a laptop, unplug it for part of this and record the battery behaviour. Critical-battery shutdown must still work.
5. **Power settings restored after completion.**
   - When the deployment report appears, check that `powercfg /getactivescheme` matches the plan noted in "Before you start".
   - `powercfg /list` no longer shows the temporary plan.
   - The report's Power section says the restoration succeeded and was verified.
   - `C:\ProgramData\WindowsDeploymentBuilder\Deployment\power.json` shows status `Restored`.
6. **Power restored after a simulated failure.**
   - During a second deployment (package B), switch the computer off at the wall while applications install.
   - Switch it on again, sign in, and let the deployment resume.
   - Then end it with `DeploymentRecovery.ps1`, or let it reach the deadline.
   - Expected: no restore during the resume. After the end, the original plan is active again (via Complete-Deployment or the PowerGuard task within an hour).
   - Also check that `Get-ScheduledTask -TaskPath '\WindowsDeploymentBuilder\'` no longer lists PowerGuard.
7. **Automatic sign-in switched off.**
   - After completion, restart. Windows must ask for the password (package B) or show the sign-in screen (package A).
   - `Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'` shows `AutoAdminLogon` 0, and no `DefaultPassword` or `AutoLogonCount`.
   - Record whether `DefaultPassword` existed during the deployment.
8. **Office.**
   - Package A installs Office LTSC 2024 Pro Plus once, after the applications.
   - The health report shows the edition, version and activation state.
   - Open Word to confirm it works.
9. **Reusable profile.**
   - On the website, import `Windows-Deployment-Builder.json` from package B's ZIP.
   - Expected: a notice asks for the local account password again, and Generate is blocked until it is entered.
   - Enter it, change one setting (for example the device type), and generate.
   - Compare the new ZIP's `autounattend.xml` with the old one: only the changed setting differs.
10. **Remote monitor on the LAN, and cleanup.**
    1. During package A's deployment, open the address from the progress window (`http://<ip>:8765/#t=…`) on another computer on the same network. It shows the stage, Windows Update, applications, Office, restarts, power and warnings, and has no controls.
    2. Run `DeploymentRecovery.ps1`, option L: within a minute the old address shows "not accepted", and the progress window shows a new address that works.
    3. Try the address from a guest Wi-Fi or another VLAN, and record the result. It is expected to fail.
    4. After completion and the final-results period, check that `Get-NetFirewallRule -Name WindowsDeploymentBuilder-Monitor` returns nothing and the StatusServer task is gone.

## Send back

Export the diagnostics (Deployment Recovery, option 6) after each package, then add:
- `power.json` and `autologon.json` from `C:\ProgramData\WindowsDeploymentBuilder\Deployment`;
- the OOBE screen notes;
- the hostnames.
