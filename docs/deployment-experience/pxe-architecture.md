# Future PXE / network deployment: architecture note

This release does **not** implement PXE or network boot. This note records where WDB already separates the pieces a network deployment would need, so that a later phase does not have to untangle USB assumptions.

## The six parts of a deployment

| Part | What it is today | USB-specific? |
| --- | --- | --- |
| **Windows installation media** | Microsoft's official media (Media Creation Tool USB or ISO). WDB never builds, modifies or hosts it. | Only in how it is delivered |
| **WDB answer file** | `autounattend.xml`, generated in the browser from the profile. | **No**: Windows Setup reads the same file from a WDS/PXE unattend location or `setup.exe /unattend:` |
| **WDB deployment assets** | The `WindowsDeployment/` folder: scripts, configuration, recovery and monitoring. The runtime copies it to `C:\ProgramData\WindowsDeploymentBuilder\Package` and verifies it against `deployment-manifest.json` (SHA-256 of every file). | **Mostly no**: the runtime finds the package from the script's own path, and the answer file embeds the files the first boot needs |
| **WDB profile** | `Windows-Deployment-Builder.json`: the reusable configuration, imported in the website. | **No** |
| **Monitoring services** | The read-only status server on the installed computer (localhost by default, LAN opt-in, token-protected). | **No** |
| **Deployment runtime** | The orchestrator, engines and recovery tool, running on the installed computer as scheduled tasks. | **No** |

## Where USB is still assumed

- **The USB folder name.** `WindowsDeployment` appears in about 30 places, among them:
  - the USB instructions and `setup.ps1 -Verify` (the USB Preparation Assistant was retired on 2026-11-30);
  - the offline driver bundle path (`MEDIA_DRIVERS_DIR`);
  - the Stage-Deployment search for the package beside the answer file;
  - help texts.

  A network source would need a "package root" resolved at staging time: a UNC path, or an HTTP download verified against the manifest, instead of "the drive the answer file came from".
- **Offline driver bundles and the settings backup** are found by drive-letter scanning. A network source would supply their location in the manifest.
- **Disk selection** stays interactive by design. Unattended disk preparation is a separate, unmerged feature (`feature/disk-preparation`), and it stays out of production until it is validated in a VM.

## Rules for later work

1. Keep the profile delivery-independent. Settings describe the computer, not the medium. Media-specific options belong in the package step, not in the profile schema.
2. Keep package integrity identical for every medium. The manifest's SHA-256 list is the contract, and a network transport must verify the same list before anything runs.
3. One deployment runtime. PXE changes how the answer file and the package reach the computer, not what runs after the first sign-in.
4. Multi-computer orchestration should build on the per-computer naming (`computerNameMode: serial`) and the read-only monitor API. It needs a list of monitors, not a second control channel. Remote control stays out of scope until it has its own security design.
