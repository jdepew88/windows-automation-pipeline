# Phase 7: USB Preparation Assistant (retired 2026-11-30)

The USB Preparation Assistant 1.0.0 (`usb-preparation-assistant.zip`: `WdbMediaAssistant.ps1`,
`Prepare-InstallationUSB.cmd`, `windows-releases.json`) has been removed. It created bootable
Windows USB drives from an ISO, erased and partitioned drives (FAT32/NTFS), split `install.wim`,
used per-drive confirmation codes and offered a Create/Update/Inspect menu. It was never run against
a real USB drive.

Microsoft's Media Creation Tool now makes the Windows USB drive, and WDB only provides the
deployment files the user extracts onto it: see
[`../phase-4-usb-deployment/usb-preparation.md`](../phase-4-usb-deployment/usb-preparation.md) and
[`../defaults-and-usb-cleanup/README.md`](../defaults-and-usb-cleanup/README.md).

What remains of the Phase 7 contract:

- The ZIP's `deployment-manifest.json` keeps a `media` block (contract 2): the drive layout and the
  SHA-256 of the answer file that belongs next to `WindowsDeployment`, plus the settings backup and
  offline driver bundle locations when a deployment pins them. The edition and build requirements
  only the assistant read were removed.
- `WindowsDeployment\setup.ps1 -Verify` is the optional read-only check of a prepared drive.

The removed files, their documentation (architecture, disk safety, media layout, Windows image
handling, security, testing, physical checklist, user guide) and their tests (`Media.Tests.ps1`,
`media.test.ts`) are in the git history up to commit `e82b5fc`.
