# Deployment 6: checklist

**Computer:** spare i7-7700K / GTX 1080 desktop. **About 80 applications.** **Target:** under
4 hours in good conditions. This target is not guaranteed; the application limit is 8 h of active
installation time.

## Prepare (on the development PC)

1. [ ] Open https://deploy.88pockets.app in a **fresh Chrome Guest window**, so no saved profile is
   loaded.
2. [ ] **Quick Deployment:**
   1. Enter the local account name.
   2. Choose **Wi-Fi**, then enter the SSID, the password and the **confirmation** (they must match).
   3. Check that the **Windows settings** show:
      - drive "Windows SSD";
      - **Drivers: Resolve missing and necessary drivers**;
      - **Start menu cleanup: Clean and flatten**;
      - **Disable nonessential startup applications** ticked.
3. [ ] **Applications:**
   1. Select the ~80 apps.
   2. Leave **Microsoft Defender only** selected. Bitdefender Free is installed by hand later.
   3. Select Office (OneNote excluded).
4. [ ] **Final Review** shows:
   - update lifecycle "Kept open …" and display 125 %;
   - Start Menu Organizer "Clean and flatten";
   - Startup applications "On";
   - runtime 8 h;
   - the note that the website has not tested the computer.
5. [ ] Generate the ZIP and build the USB media (Media Creation Tool, then extract the ZIP to the USB
   root). Run `setup.ps1 -Verify` if you like.

## Run (on the test PC)

6. [ ] Boot from USB, **choose the partition yourself**, and leave the computer.
7. [ ] OOBE needs no clicks: Wi-Fi connects, the local account signs in.
8. [ ] Optional: watch the monitor. Closing it stops nothing.

## Check afterwards

9. [ ] **Windows Update:**
   - search records show initial, after-restart, scheduled (about 3 h) and final searches;
   - optional drivers installed;
   - whether Windows Update offered the **NVIDIA driver**. Record it: deployment 4 did not get one.
10. [ ] **Device Manager / health report:** "No device problems detected", or every device listed
    with its code and hardware ID.
11. [ ] **Display:** native resolution and **125 %**. If the GPU was still on the Basic Display
    Adapter, scaling is reported as deferred.
12. [ ] **Applications:** Everyday Essentials installed first, fewer failures than deployment 5, no
    `systemprofile` paths.
13. [ ] **Start menu:** uninstallers, manuals and publisher links gone, single-app folders flattened,
    collections kept. Restore with the **WDB Start Menu Organizer** tool if needed.
14. [ ] **Startup:**
    - Task Manager › Startup apps shows the ordinary apps **Disabled** (Discord, Steam, OneDrive …);
    - Windows Security is still enabled;
    - the report is in `C:\Users\Public\Documents\WDB Reports\<id>\startup-cleanup.txt`.
15. [ ] **Reports in `C:\Users\Public\Documents\WDB Reports\<id>`:**
    - the primary report;
    - the final report;
    - the health reports;
    - the application audit;
    - the Start menu and startup reports.
16. [ ] **Defender on:** Windows Security shows protection active.
17. [ ] **Then by hand:** install **Bitdefender Antivirus Free** from
    https://www.bitdefender.com/en-us/consumer/free-antivirus with your own account, and check that
    Windows Security registers it.
18. [ ] **Finally:**
    - power plan back to normal;
    - automatic sign-in off;
    - no leftover WDB scheduled tasks besides the tools.
19. [ ] **Collect evidence** with the recovery tool's *Export diagnostics*. Keep it private; never
    commit it.

Simulated tests cannot prove any of this on hardware. Report what you see.
