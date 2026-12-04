# Security products: research findings (post-deployment 5)

Researched by Agent 3 on 2026-12-03, read-only. Nothing was installed or run. The proposed catalog
changes are in `security-products.json` (the catalog entry shape); Agent 2 or the lead applies them,
because `src/data/apps/catalog.json` is Agent 2's file.

## Evidence used

- **WinGet** (`winget search`, `winget show --id <id> --exact`, sources winget and msstore), run on
  2026-12-03.
- **winget-pkgs** at `b8ee5a3c` (2026-12-03), via `gh api`. These installer manifests were read:
  - `Bitdefender.Bitdefender` 26.0.1.233, last changed by `19a7314a` on 2022-11-18;
  - `ESET.Nod32` 19.2.10.0;
  - `Malwarebytes.Malwarebytes` 5.8.2.430;
  - `SUPERAntiSpyware.SUPERAntiSpyware` 27.0.0.1292.
- **Vendor pages**, read on 2026-12-03:
  - bitdefender.com/en-us/consumer/free-antivirus;
  - malwarebytes.com/mwb-download.
  - avira.com/en/free-antivirus-windows refused automated access (HTTP 403). Avira's account
    requirement is therefore **not verified**.
- **Deployment 5** (i7-7700K, Gigabyte Z170, GTX 1080, Windows 11 Pro). The owner reported two
  things:
  - Avira quarantined WDB components;
  - SASKUTIL and SASDIFSV failed signature verification (code 52).

  These reports were not re-verified from logs: the deployment-5 diagnostics are not on the
  development computer.

## Findings

| Product | Package | Edition / pricing | Installer | Account | Unattended | Real-time |
| --- | --- | --- | --- | --- | --- | --- |
| Microsoft Defender | part of Windows | free | none | none | n/a | yes, on by default |
| Bitdefender Antivirus Free | `Bitdefender.Bitdefender` (winget) | free | **online agent** `bitdefender_online.exe` (manifest from 2022) | **Bitdefender Central account** (vendor page) | **no**: no InstallModes or InstallerSwitches, and the online agent URL is mutable | yes (vendor page) |
| Bitdefender Total Security | `XP9K931FWBP5V5` (msstore) | **trial** for new users (listing text) | Store package | account | — | yes |
| ESET NOD32 Antivirus | `ESET.Nod32` (winget), `XP9KF40VGV9PWM` (msstore) | **paid subscription**; the Store lists "Free Trial: Yes" | full product `eav_nt64.exe`; silent `--silent --accepteula`, machine scope | ESET HOME account or licence | installs silently, but as a trial or unlicensed | yes |
| AVG AntiVirus Free | `XP8BX2DWV7TF50` (msstore) | Freemium, "Free Trial: No" | offline setup `avg_antivirus_free_offline_setup.exe` 26.1.10738.3403 | not stated in the listing | Store switches; confirmed only after installation | yes |
| Avast Free Antivirus | `XPDNZJFNCR1B07` (msstore) | Freemium, "Free Trial: No" | offline setup `avast_free_antivirus_offline_setup.exe` 26.11.11250.3915 | not stated in the listing | Store switches; confirmed only after installation | yes |
| Avira Security | `XPFD23M0L795KD` (msstore) | Freemium, "Free Trial: No" | **bootstrapper** `avira_____winstore_1.0.54.913.exe` (downloads the product); version "Unknown" | not verified (vendor page 403) | Store switches; the download happens during installation | yes |
| Malwarebytes | `Malwarebytes.Malwarebytes` (winget) | free = on-demand cleanup; real-time is Premium (vendor page) | offline `mb5-setup-consumer-5.8.2.430…exe`; silent `/VERYSILENT /NORESTART`, machine scope | no | yes | Premium only. Whether a fresh install starts a Premium trial is not stated on the page; the catalog's existing warning stays. |
| SUPERAntiSpyware | `SUPERAntiSpyware.SUPERAntiSpyware` (winget) | free on-demand; real-time is paid | exe, silent `/SILENT`, machine scope | no | yes | paid only |

## Decisions (proposed)

1. **Bitdefender Antivirus Free cannot be installed reliably unattended.** WDB keeps Microsoft Defender.
   - The only WinGet package is Bitdefender's online agent. Its manifest is from 2022 and documents
     no silent mode, and the free edition needs a Bitdefender Central account.
   - The Store listing is a different edition, Total Security, which is a trial. It is never
     installed in place of the free edition.
   - `security-products.json` lists Bitdefender Free for information only, with
     `availability.status = unavailableUnattended` and `bulkExcluded`. It is not part of Install All.
2. **ESET NOD32 is not added.** It is a paid subscription and installing it silently would start a
   trial. WDB never installs a trial or another edition silently.
3. **Avira Security stays selectable, with a compatibility warning, and is excluded from Install
   All.**
   - On deployment 5 the owner reported that Avira quarantined WDB components. This interfered with
     recovery and access to the reports.
   - WDB now writes its primary report (and a copy in Public Documents\WDB Reports) before the
     security stage, so the completed reports survive.
   - WDB never adds exclusions, evades detection or obfuscates anything.
4. **SUPERAntiSpyware stays selectable, with a warning, and is excluded from Install All**
   (`bulkExcluded`).
   - Its kernel drivers SASKUTIL and SASDIFSV reported code 52 (signature not verified) on
     deployment 5.
   - The device readiness check now reports that as a *signature* problem, not as a missing driver.
   - Nothing is ever bypassed: no test signing, and no disabling of driver signature enforcement,
     Secure Boot or memory integrity.
5. **Avast and AVG keep their entries.**
   - The Avast Store listing is now named "Avast Free Antivirus", so the display name is updated.
   - The descriptions now say "free edition".
6. **Malwarebytes keeps its entry** and its existing real-time and trial warning. The validation is
   updated to 5.8.2.430.

## How the result is verified after installation

`Complete-Deployment.ps1` reads the security stage's result and Windows Security Center
(`root\SecurityCenter2 AntiVirusProduct`), then writes `reports\security-result.json`. The product
states are:

- **`protectionActive`**: Windows Security reports the product's protection on. Bits 12–15 of
  `productState` read 1. Snoozed and expired do **not** count; the earlier decode counted "expired"
  as on.
- **`installedPendingSetup`**: one of these:
  - registered, but protection is not on;
  - the vendor requires an account or activation (Bitdefender, ESET);
  - the product finishes after a restart (a restart request is written; see the handoff).
- **`installedNotRegistered`**: the engine reports it installed, but Windows Security does not list it.
- **`failed`**, **`notSelected`**, **`pending`** (no outcome yet) and **`unverifiable`** (Windows
  Security could not be read).

`productState` is not documented by Microsoft. The decode is the widely used one, and the report says
that Windows Security itself is the authority.
