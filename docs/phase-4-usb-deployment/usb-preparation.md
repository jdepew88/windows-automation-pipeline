# Preparing a USB deployment

Microsoft's Media Creation Tool makes the bootable Windows 11 USB drive. Windows Deployment Builder
(WDB) only provides the deployment files you copy onto it. Nothing in WDB creates, formats,
partitions or erases a drive. (The USB Preparation Assistant of Phase 7 was retired on 2026-11-30;
see `../phase-7-usb-media-preparation/README.md`.)

The website's **Deployment package › Prepare Your Windows Installation USB** section, the Quick
Deployment review, and `README.txt` / `docs\INSTALLATION.txt` inside the ZIP all show the same
steps; they come from one source, `src/engine/usb.ts`.

## 1. Prepare Your Windows Installation USB

[**Download Microsoft's Windows 11 Media Creation Tool**](https://www.microsoft.com/software-download/windows11)

1. **Download the installer.** Download Microsoft's Windows 11 Media Creation Tool from the official Microsoft website.
2. **Insert a USB drive.** Use an empty USB flash drive with more than 16 GB of capacity. Microsoft's tool may erase everything on it, so copy anything you want to keep somewhere else first.
3. **Run the tool.** Open Microsoft's Media Creation Tool and follow its prompts to create Windows installation media.
4. **Select your USB drive.** Choose the correct USB device and allow Microsoft's tool to finish preparing it.
5. **Copy your WDB deployment.** Extract the contents of the WDB deployment ZIP directly to the root of the finished Windows USB drive.

WDB files added to the USB drive:

```text
USB Drive\
├── autounattend.xml
├── WindowsDeployment\
└── Windows-Deployment-Builder.json
```

These are the three items WDB adds to the root of the drive. They are not the whole drive: the
Media Creation Tool has already put the Windows installation files and folders there (such as
`setup.exe`, `sources`, `boot` and `efi`). Keep Microsoft's files exactly as they are.

**Extract the ZIP, do not just copy it.** In File Explorer, right-click the ZIP, choose
**Extract All…**, click **Browse** and pick the USB drive itself (for example `E:\`), so the three
items land at the top level of the drive. If you see the ZIP's own folder on the drive (for example
`E:\Joe-Desktop-deployment-package\autounattend.xml`),
move the three items up one level: Windows Setup only finds `autounattend.xml` at the root of the
drive, and only by exactly that name (the **Output** setting "notautounattend.xml" is for archiving).

`Windows-Deployment-Builder.json` is the reusable configuration: import it on the website later to
change a setting and build the deployment again. Passwords are only in it if you chose that under
**Output**.

### A drive that already has a WDB deployment

If `autounattend.xml` or `WindowsDeployment` is already on the drive, extracting a new ZIP replaces
the older deployment's files with the same names (Windows asks first), but files only the older
deployment had stay behind, such as its drivers or settings backup. Extracting does not keep a
backup. Before you extract, move the older deployment's WDB items (`autounattend.xml`,
`WindowsDeployment`, `Windows-Deployment-Builder.json`, and a `$WinPEDriver$` folder if an earlier
deployment added one) to a folder on your computer, where they stay as a backup. Never delete
Microsoft's installation files.

`setup.ps1 -Verify` (below) also reports a deployment extracted into a folder on the drive instead of
its root.

### Optional: check the copied files (advanced, read-only)

```powershell
powershell -ExecutionPolicy Bypass -File E:\WindowsDeployment\setup.ps1 -Verify
```

Use your USB drive's letter. It compares every deployment file and `autounattend.xml` with the
package's checksums, notes when no Windows installation files are next to it, and changes nothing.
No administrator rights are needed. It is never required for the steps above.

### Settings backup and offline drivers (only when the deployment uses them)

These stay outside the ZIP; copy them after step 5. The Deployment package page and
`docs\INSTALLATION.txt` name the exact folders.

- Settings backup: copy the backup folder to `WindowsDeployment\backups\<folder>`.
- Offline driver bundle: copy the bundle folder to `WindowsDeployment\drivers\<folder>`. When the
  bundle carries storage drivers Windows Setup needs, copy those packages also to
  `$WinPEDriver$\<folder>\` at the root of the drive (Windows Setup loads drivers from there).

Other ways of making the Windows drive (third-party tools, copying an ISO by hand, multi-ISO boot
tools) are not covered by these instructions.

## 2. Install Windows from the USB drive

1. Boot the target computer from the USB drive (boot menu key or firmware setting).
2. Setup starts and applies the answer file (language, edition, account, privacy, …).
3. **Setup stops at "Where do you want to install Windows?". Select the disk yourself.** Check the
   size and model; delete or create partitions only if you mean to. Nothing in the answer file or
   the package selects, cleans or formats a disk, and the deployment scripts never touch other
   drives (they only write to `C:\ProgramData\WindowsDeploymentBuilder` on the installed Windows).
4. Windows installs and restarts (several times). You can remove the USB drive once Windows Setup
   has finished; the deployment does not need it.
5. The account is created and signs in (automatically with the owner defaults). The deployment
   starts by itself: a **Deployment progress** window opens and a shortcut is placed on the
   desktop.
6. Windows Update runs, restarting as needed; then the selected applications are installed. Leave
   the computer connected to the Internet and signed in.
7. When everything has finished, **Deployment report** appears on the desktop.

## Internet

| Stage | Needs Internet |
|---|---|
| Windows Setup, answer file, staging, report | No |
| Windows Update | Yes. Without a network it waits and retries within its runtime limit, then ends `Offline`. |
| Applications (WinGet) | Yes. It waits for Windows Update, then for a network within its limits, then ends `Offline`. |

An installation without Internet completes Windows Setup normally; the deployment ends as
`Incomplete` with the offline stages listed, and `Resume-Deployment.ps1 -RestartStage …` continues
them later (see `recovery.md`).

## After installing

- Remove `autounattend.xml` from the USB drive (or keep the drive safe): any computer booted from it
  is installed with the same settings, and the file contains the account and Wi-Fi passwords if
  you set any (the website warns before download). `profiles\windows-settings.json` never contains
  passwords.
- The answer file copy in `C:\Windows\Panther` is deleted at the first sign-in unless
  "Keep sensitive files" is on.

## Status of this procedure

The package format, staging, hashing and orchestration are covered by automated tests with
simulations, and the package's own verification ran on a real Windows PC (read-only). **Nothing in
this procedure has been run on physical hardware or in a VM yet**; see `testing.md` for the
validation checklist.
