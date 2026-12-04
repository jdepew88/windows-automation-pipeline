# Preliminary cleanliness audit (bundled software, trials, first-launch setup)

Agent 2, 2026-12-03. **Preliminary and read-only**: no installer was run, no custom engine was written,
and no switch was invented. Evidence is the WinGet community manifest (`gh api` on microsoft/winget-pkgs,
newest version folder) or the Microsoft Store manifest (`storeedgefd.dsx.mp.microsoft.com/v9.0/packageManifests`),
plus the catalog's own records. Reputation (what is commonly said about an installer) is labelled as such
and is never used as evidence for a catalog change.

Classes: **clean candidate** · **promotional risk** (an installer page may offer other software) ·
**legitimate extra component** (installs something beyond the app that the app needs or ships) ·
**trial** · **first-launch setup** (asks for something when the user first starts it) · **startup
registration** · **duplicate risk** (overlaps another catalog entry) · **custom-argument candidate** (a
documented switch could make it cleaner; would need a reviewed WinGet `--override`, which WDB does not
use today).

## Whole catalog (277 entries), briefly

| Group | Entries | Notes |
| --- | --- | --- |
| Silent, no known extras | about 240 automated entries with `interaction: silent` | clean candidates; installed with WinGet's manifest switches only |
| May prompt (catalog `mayPrompt`) | 13: Nmap, Malwarebytes, Avast, AVG, Avira, SUPERAntiSpyware, K-Lite Codec Pack, PostgreSQL 18, JDownloader 2, EaseUS Partition Master, ImgBurn, Exact Audio Copy, Speccy | the engine reports a time-out of these as "needs a person" instead of retrying |
| Trial or paid tiers | 13 recorded (TeraCopy Pro, Apple Music, iCloud, ChatGPT, Sublime Text, Avast, AVG, Avira, SUPERAntiSpyware, PowerISO, Mullvad VPN, Plex, WinRAR) | nothing is activated or purchased |
| Account sign-in after installation | 63 entries (`accountSignIn`) | first-launch setup; never a failure |
| Real-time security (security stage) | Avast, AVG, Avira (conflict group), Malwarebytes | installed last, at most one antivirus |
| Manual | 7 | never installed by the deployment |

## Detail

| App | Evidence (manifest) | Classification | Confidence |
| --- | --- | --- | --- |
| Adobe Acrobat Reader (64-bit) | `Adobe.Acrobat.Reader.64-bit` 26.003.22182, exe, machine, `Silent: -sfx_nu /sAll /rs /msi`, URL ardownload2.adobe.com (versioned) | legitimate extra component (Adobe update service, a scheduled task); startup registration; clean of third-party offers in the silent path. Reputation: the web installer from adobe.com offers McAfee/Chrome; WinGet uses the offline MSI-based package, not that page | medium |
| JDownloader 2 | `AppWork.JDownloader` "2.0", exe, scope user, `Silent: -q`, dated URLs on installer.jdownloader.org/winget/ | promotional risk (catalog note: the official installer may offer additional software; the WinGet-specific build path suggests a winget build, not verified); first-launch setup (Java-based, update on first start); custom-argument candidate: none documented | medium |
| ImgBurn | `LIGHTNINGUK.ImgBurn` 2.5.8.0, nullsoft, machine, no explicit switches (NSIS `/S` by WinGet), download.imgburn.com (versioned) | clean candidate in this manifest. Reputation: older mirrors bundled OpenCandy; the manifest points at the author's own host | medium |
| EaseUS Partition Master | `EaseUS.PartitionMaster` 2080, inno, machine, `elevatesSelf`, d1.easeus.com/epm/free/... | trial / upsell (free edition with paid features); promotional risk (the vendor's installers commonly offer other EaseUS products; not visible in the manifest); safety warning kept (a partition tool) | medium |
| PowerISO | 9.4.0.0 manifest vs 9.5 file (see catalog-audit.md) | trial (unregistered version prompts to register, 300 MB limit per the manifest's installation notes); **unavailable unattended** (hash mismatch) | high |
| Speccy | `Piriform.Speccy` 1.34.84, nullsoft, machine, `elevatesSelf`, download.ccleaner.com/spsetup134.exe | promotional risk (catalog note: may offer other Piriform/Gen Digital software, e.g. CCleaner); custom-argument candidate: none documented for declining offers | medium |
| PotPlayer | `Daum.PotPlayer` 26.10.21.0, nullsoft, machine, install modes interactive and silentWithProgress only, URL `.../Version/Latest/PotPlayerSetup64.exe` (unversioned) | hash-mismatch risk (unversioned URL); legitimate extra component (codec/OpenCodec prompts at first start are reported by users: reputation only) | low |
| Exact Audio Copy | `AndreWiethoff.ExactAudioCopy` 1.8, nullsoft, machine, exactaudiocopy.de (versioned) | first-launch setup (configuration wizard on first start, per the catalog's mayPrompt review); clean candidate otherwise | medium |
| Opera | `Opera.Opera` 141.0.6089.33, exe, user and machine installers (`Custom: /allusers=0/1`), `Silent: /silent`, get.geo.opera.com (versioned) | startup registration (Opera browser assistant / auto-update task are installed by the official setup: reputation, not in the manifest); first-launch setup (import/default-browser prompts); duplicate risk (another browser) | low |
| K-Lite Codec Pack (Full) | `CodecGuide.K-LiteCodecPack.Full` 20.2.0, inno, machine, `elevatesSelf`, files2.codecguide.com | legitimate extra component (system-wide codecs, MPC-HC player, file associations: the catalog's selection warning); custom-argument candidate (the vendor documents unattended installs with a saved `.ini`, which WDB does not ship) | high |
| SUPERAntiSpyware | `SUPERAntiSpyware.SUPERAntiSpyware` 27.0.0.1292, exe, machine, `Silent: /SILENT`, unversioned URL | trial (real-time protection is paid); legitimate extra component (kernel drivers SASKUTIL/SASDIFSV, reported code 52 on deployment 5); hash-mismatch risk; **out of Install All** | high |
| Avira Security | Store XPFD23M0L795KD, exe (bootstrapper), machine, switches `Silent=true AcceptEula=true LaunchUi=true` | first-launch setup (**the Store's own silent switches launch the UI**: evidence); trial/upsell; security stage | high |
| AVG AntiVirus Free | Store XP8BX2DWV7TF50, exe, machine, `/silent`, Store CDN | trial/upsell; startup registration (real-time service); promotional risk (Gen Digital installers commonly offer a browser: reputation); security stage | medium |
| Avast Free Antivirus | Store XPDNZJFNCR1B07, exe, machine, `/silent`, download.avcdn.net/avstore/... (versioned) | as AVG (same vendor); the `avstore` offline build is the Store channel | medium |
| Malwarebytes | `Malwarebytes.Malwarebytes` 5.8.2.430, exe, machine, `Silent: /VERYSILENT /NORESTART`, versioned offline URL | trial (Premium trial turns on real-time protection: catalog warning); startup registration (service, tray); security stage | high |

## Installer warnings (task 7)

- No generic warnings were added. Changes made from evidence: Ubuntu 24.04 (AppX) is `silent` now; its
  first start asks for a Linux user name and password, which is setup (never an installer failure) and
  the deployment never starts it. SUPERAntiSpyware gained a selection warning (reported code 52).
- The existing distinctions stay: `interaction` (installer may prompt / needs a person), `accountSignIn`
  (first-launch sign-in), `selectionWarning` (a fact to know before choosing), `notes`.

## Follow-ups (not done)

- Decide per app whether a reviewed `--override` is acceptable (K-Lite `.ini`); none is used today.
- Re-check Avira's `LaunchUi=true` behaviour in the security stage on a physical deployment.
