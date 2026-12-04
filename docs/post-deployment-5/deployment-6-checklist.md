> **Superseded:** the current checklist is [docs/deployment-6/checklist.md](../deployment-6/checklist.md) (schema 18, startup cleanup, Wi-Fi confirmation).

# Physical deployment 6: checklist

- **Computer:** the owner's spare desktop (Intel Core i7-7700K, NVIDIA GeForce GTX 1080, Gigabyte
  Z170-series board, Windows 11 Pro).
- **Built from:** the production website (https://deploy.88pockets.app, fallback
  https://deploy-wdb.pages.dev) after the post-deployment 5 release:
  - profile schema 16;
  - Windows Update engine 2.4.0;
  - signed application engine 1.11.0;
  - health 1.5.0;
  - display scaling 1.1.0.
- **Released as:** PR #13, merge `f0fba65`, Cloudflare Pages production deployment `3092d24d`.

**Production package verified on 2026-12-03.** A ZIP generated on the live site with these choices
(owner defaults, Bitdefender Free selected) was checked file by file:

- every manifest hash matches;
- the signed engine files match release `app-engine-1.11.0`;
- Windows Update config: `resolveMissing`, `untilFinalization`, every 3 h,
  `restartOwner=orchestrator`;
- applications: `concurrent`, ordered by tier (runtimes, then Chrome, 7-Zip, SumatraPDF, Notepad++,
  Bitwarden ...);
- Bitdefender Free is listed as a manual follow-up;
- display fixed at 125 %;
- the reusable profile is schema 16 and contains no passwords.

> **Start Menu Organizer 1.0 is integrated (schema 17).** It runs before the security stage. The owner
> default is clean and flatten, and everything is backed up first; see
> docs/start-menu-organizer/README.md.
>
> - **Validate it on the deployment-5 computer before deployment 6:** run the preview there with
>   docs/start-menu-organizer/physical-test.md, and check how Windows 11 shows category folders before
>   choosing "Organize into folders".
> - **Startup cleanup is not integrated yet:** its hook runs but changes nothing.
>
> Do not reinstall Windows only to test unfinished code.

## 1. Configuration to generate (owner test profile)

Start from the owner defaults, which are the new-profile defaults in schema 16. Check each item in
Quick Deployment or in Advanced, which edit the same configuration:

| Setting | Value | Where |
| --- | --- | --- |
| Connection | Wi-Fi: SSID and password **entered locally** (never in a shared profile); Ethernet as a fallback | Quick › Device & connection |
| Account | Local account, unattended OOBE, automatic sign-in for the deployment only | Quick › Computer & local account |
| System drive label | Windows SSD | Quick › Windows settings |
| Windows Update during the deployment | On; **lifecycle: kept open until finalization**; re-search every **3 h** | Advanced › Update automation |
| Drivers during the deployment | **Resolve missing and necessary drivers (recommended)** | Quick › Windows settings, or Advanced › Update automation |
| Optional updates | Install (optional hardware drivers are considered by the driver policy) | Advanced › Update automation |
| Preview updates (Windows and .NET) | On | Advanced › Update automation |
| Microsoft Update (other products) | Off | Advanced › Update automation |
| Feature upgrades | Skip | Advanced › Update automation |
| Insider builds | Never enrolled | (fixed) |
| Display scaling | On, **fixed 125 %**, after the graphics driver | Advanced › Hardware & drivers |
| Applications | Updated catalog; Everyday Essentials first (Chrome, 7-Zip, SumatraPDF, Notepad++, TeraCopy, Everything, Bitwarden when selected) | Applications |
| Application coordination | **Install while Windows Update continues** (concurrent) | Advanced › Applications |
| Application runtime allowance | **8 h** for a full catalog (the 4 h default is a safeguard, not a target; the review shows the recommendation for the selection) | Advanced › Applications |
| Microsoft Office | As before, **OneNote excluded** | Office |
| Security | **Bitdefender Antivirus Free selected as a manual follow-up** (see the note below); no other primary antivirus; Microsoft Defender stays on | Applications › Security protection |
| Deployment monitor | On (this computer only) | Advanced › Deployment |
| Reports | Detailed technician report on | Advanced › Verification |

**Before generating, check the review page:**

- Update lifecycle: "Kept open for the whole deployment ...".
- Drivers: "Resolve missing and necessary drivers ...".
- Everyday Essentials first: the selected essentials.
- Security software: Bitdefender, installed last.
- Runtime: 8 h, not below the recommendation.
- The note that the website has **not** tested the target computer.

> **Bitdefender Antivirus Free cannot be installed unattended** (research 2026-12-03,
> docs/post-deployment-5/security-products.md):
>
> - The only WinGet package is a 2022 manifest of the online agent `bitdefender_online.exe`, which
>   has no silent mode.
> - The free edition is installed through a Bitdefender Central account.
> - The Microsoft Store listing is Bitdefender Total Security (a trial), a different edition, which
>   WDB never installs in its place.
>
> WDB therefore lists Bitdefender Free as a **manual follow-up**. It appears in the final report, and
> Microsoft Defender protects the computer until you install Bitdefender by hand, after the
> deployment. The automated "antivirus installed last" stage still applies to the products that do
> install unattended (AVG, Avast, Malwarebytes, Avira with its warning). To exercise that stage in
> this run, select one of them instead and note which.

> **Graphics driver:** in deployment 4 the Windows Update search offered Intel chipset, network and
> WLAN drivers, but **no NVIDIA display driver**. If that happens again:
>
> - the GTX 1080 stays on the Microsoft Basic Display Adapter;
> - the report says `DevicesStillNeedDrivers`;
> - display scaling is **deferred** (not applied at 1024 × 768);
> - `Invoke-WindowsUpdateRetry.ps1 -Mode Status` points to RetryDrivers.
>
> Record whether Windows Update offered the NVIDIA driver at all.

## 2. The physical run: what to observe

Record a timestamp for each step. Photos of the monitor page are enough.

1. [ ] **Windows Setup:** select the partition, then leave the computer.
2. [ ] Wi-Fi connects without any manual OOBE page.
3. [ ] The local account is created and the desktop is reached automatically.
4. [ ] **Early Windows Update:** the monitor shows Windows Update searching within minutes of the
   first sign-in.
5. [ ] **Missing drivers early:**
   - the graphics driver (GTX 1080) installs from Windows Update before the ordinary applications;
   - the SM Bus and PCI Memory Controller devices (Intel chipset) resolve, or are reported with
     their hardware IDs.
6. [ ] The ready marker is written (`C:\ProgramData\WindowsDeploymentBuilder\state\windows-update.ready.json`).
7. [ ] **Everyday Essentials first:** Chrome, 7-Zip, SumatraPDF and Notepad++ install before any
   game launcher or heavy suite.
8. [ ] Background prefetch: the applications status shows verified cached installers ahead of the
   install queue.
9. [ ] Windows Update and the applications both make progress; they never install at the same
   moment (shared install lock).
10. [ ] **Periodic re-check:** after about 3 hours, a scheduled search appears in the Windows Update
    search records (`Updates\result.json`/`state.json`, `searches[]`).
11. [ ] Restarts are done by the deployment (activity feed: "Windows restarted (scheduled by ...)"),
    and the deployment resumes after each one.
12. [ ] Application failures are fewer than the 11 of deployment 5. Every failure has a specific
    category (hash mismatch, HTTP error, installer exit code ...).
13. [ ] Per-user applications are verified for the desktop user (no `systemprofile` paths in the
    report).
14. [ ] Microsoft Office installs. Activation is reported separately (installation is not
    activation).
15. [ ] **Finalization:** the activity feed shows "The deployment is entering finalization"; Windows
    Update runs its final search; optional drivers install; restart if needed.
16. [ ] **Final Device Manager check:** "No device problems detected", or every remaining device is
    listed with its problem code and hardware IDs.
17. [ ] **Display:** recommended resolution (not 1024 × 768) and **125 %** scaling (a sign-out may
    be required, as reported).
18. [ ] **Primary report** written before the antivirus:
    - `C:\ProgramData\WindowsDeploymentBuilder\reports\deployment-report-primary.txt`;
    - it says the final security installation is pending.
19. [ ] **Security:**
    - Bitdefender Free is listed as a manual follow-up and Microsoft Defender is reported active.
    - If an unattended antivirus was selected instead, it installs at the very end (security stage).
      Its result is in `reports\security-result.json`.
    - Protection is reported active only when Windows Security confirms it.
    - Pending account setup is reported as such.
20. [ ] The power plan is restored, the final report is written, and the deployment tasks are
    removed.
21. [ ] Reports and the recovery tool remain available after Bitdefender. If anything is
    quarantined, record the detection names; do not restore files blindly.

## 3. Afterwards

- **Collect evidence:** export diagnostics with the recovery tool, then copy the reports folder,
  the health report, and the Start menu and startup inventories.
- **Recovery check:** `Invoke-WindowsUpdateRetry.ps1 -Mode Status`. Then `-Mode RetryDrivers` if any
  device is still missing a driver (see `docs/post-deployment-5/windows-update.md`).
- **Privacy:** never commit diagnostics to the repository. They contain the computer name, the user
  name and device instance IDs.
