import type { Profile } from '../schema/profile';
import { settingsRestoreActive } from '../migration/plan';
import { sha256 } from '../deployment/sha256';
import { MEDIA_DRIVERS_DIR, MEDIA_WINPE_DRIVERS_DIR, driverMediaBlock } from '../drivers';

/**
 * The deployment package's `media` block: where the package's items go on the Windows installation
 * USB drive and the SHA-256 of the answer file that belongs next to WindowsDeployment (setup.ps1
 * -Verify checks it, read-only).
 *
 * Microsoft's Media Creation Tool makes the Windows USB drive; the user extracts the ZIP onto it
 * (src/engine/usb.ts). Contract 2 (2026-11-30): the USB Preparation Assistant that created, erased
 * and updated drives was retired, together with the media requirements (edition, build) only it
 * read. Nothing in WDB creates, formats or partitions a drive.
 */

export const MEDIA_CONTRACT_VERSION = 2;

/** The installation media layout the Phase 4-6 engines rely on (relative to the drive root). */
export const MEDIA_LAYOUT = {
  answerFile: 'autounattend.xml',
  packageDir: 'WindowsDeployment',
  backupsDir: 'WindowsDeployment/backups',
  /** Phase 8: the pinned offline driver bundle and the Setup-critical drivers Windows Setup loads. */
  driversDir: MEDIA_DRIVERS_DIR,
  setupDriversDir: MEDIA_WINPE_DRIVERS_DIR,
} as const;

/**
 * The manifest's `media` block (package scope only: the copy embedded in the answer file does not
 * have it). The answer file's SHA-256 cannot be inside the answer file itself, so it is here.
 */
export function mediaBlock(p: Profile, answerFileName: string, answerFileBytes: Uint8Array) {
  const m = p.migration;
  return {
    contractVersion: MEDIA_CONTRACT_VERSION,
    layout: { ...MEDIA_LAYOUT },
    answerFile: { fileName: answerFileName, size: answerFileBytes.length, sha256: sha256(answerFileBytes) },
    backup: settingsRestoreActive(p) ? { backupId: m.backup!.backupId, manifestSha256: m.backup!.manifestSha256, folderName: m.backup!.folderName, location: `${MEDIA_LAYOUT.backupsDir}/${m.backup!.folderName}` } : null,
    ...(driverMediaBlock(p) ? { drivers: driverMediaBlock(p) } : {}),
    usbRequiredAfterSetup: false,
  };
}
