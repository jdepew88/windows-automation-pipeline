import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { PACKAGE_DIR, PROFILE_FILE_NAME, buildDeploymentPackage, buildManifest } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { sha256, utf8 } from '../../src/engine/deployment/sha256';
import { MEDIA_CONTRACT_VERSION, MEDIA_LAYOUT, mediaBlock } from '../../src/engine/media';
import { MEDIA_CREATION_TOOL_LINK, MEDIA_CREATION_TOOL_URL, USB_SECTION_TITLE, USB_STEPS, usbExistingNotes, usbInstructionsText, usbLayout, usbRootItems, usbVerifyCommand } from '../../src/engine/usb';
import { NAV_GROUPS } from '../../src/ui/layout';
import engineSource from '../../src/engine/applications/scripts/ApplicationEngine.ps1?raw';
import setupSource from '../../src/engine/deployment/scripts/setup.ps1?raw';
import { generateOk, profile } from './helpers';

/**
 * 2026-11-30: Microsoft's Media Creation Tool makes the Windows USB drive; WDB only provides the
 * deployment files the user extracts onto it. The USB Preparation Assistant (drive creation,
 * erasing, partitioning, WIM splitting, confirmation codes, the Create/Update/Inspect menu) is gone.
 */

const NAMES = { answerFile: 'autounattend.xml', packageDir: PACKAGE_DIR, profileFile: PROFILE_FILE_NAME };
const text = (b: Uint8Array) => new TextDecoder().decode(b);
const pkgOf = (p = profile()) => buildDeploymentPackage(p, generateOk(p));
const fileOf = (zip: Uint8Array, path: string) => text(readZip(zip).find((e) => e.path === path)!.data);

/** The numbered lines ("1. ", "2. " ...) of a plain-text USB section. */
const numberedSteps = (section: string): string[] => section.split(/\r?\n/).filter((l) => /^\s*\d+\.\s/.test(l));

describe('Prepare Your Windows Installation USB: one set of instructions', () => {
  it('links directly to the official Microsoft download page', () => {
    expect(MEDIA_CREATION_TOOL_URL).toBe('https://www.microsoft.com/software-download/windows11');
    expect(MEDIA_CREATION_TOOL_LINK).toBe("Download Microsoft's Windows 11 Media Creation Tool");
    expect(USB_SECTION_TITLE).toBe('Prepare Your Windows Installation USB');
  });

  it('has exactly the five steps, in order, and none about booting or installing', () => {
    expect(USB_STEPS.map((s) => s.title)).toEqual(['Download the installer.', 'Insert a USB drive.', 'Run the tool.', 'Select your USB drive.', 'Copy your WDB deployment.']);
    expect(USB_STEPS[1]!.text).toMatch(/more than 16 GB/);
    expect(USB_STEPS[1]!.text).toMatch(/erase/);
    expect(USB_STEPS[4]!.text).toBe('Extract the contents of the WDB deployment ZIP directly to the root of the finished Windows USB drive.');
    const all = USB_STEPS.map((s) => `${s.title} ${s.text}`).join(' ');
    expect(all).not.toMatch(/\b(BIOS|UEFI|boot order|boot from|another computer|start Windows installation|Windows Setup)\b/i);
  });

  it('shows the three WDB root items, not the whole drive, and says to extract and keep Microsoft\'s files', () => {
    expect(usbRootItems(NAMES)).toEqual(['autounattend.xml', 'WindowsDeployment\\', 'Windows-Deployment-Builder.json']);
    expect(usbLayout(NAMES)).toBe('USB Drive\\\n├── autounattend.xml\n├── WindowsDeployment\\\n└── Windows-Deployment-Builder.json');
    expect(usbLayout(NAMES, true)).toBe('USB Drive\\\n+-- autounattend.xml\n+-- WindowsDeployment\\\n\\-- Windows-Deployment-Builder.json');
    const t = usbInstructionsText(NAMES);
    expect(t).toContain('These are the three items WDB adds');
    expect(t).toMatch(/Keep Microsoft's files exactly as they are/);
    expect(t).toMatch(/Extract the ZIP, do not just copy it/);
  });

  it('warns before replacing an earlier deployment and never claims extracting makes a backup', () => {
    const t = usbExistingNotes(NAMES).join(' ');
    expect(usbInstructionsText(NAMES)).not.toMatch(/WDB-previous|automatically (backs up|keeps)/);
    expect(t).toMatch(/already has a WDB deployment/);
    expect(t).toMatch(/replaces the older deployment/);
    expect(t).toMatch(/Extracting does not keep a backup/);
    expect(t).toMatch(/files only the older deployment had stay behind/);
    expect(t).toMatch(/Before you extract, move the older deployment's WDB items \(autounattend\.xml, WindowsDeployment and Windows-Deployment-Builder\.json, and a \$WinPEDriver\$ folder if an earlier deployment added one\) from the USB drive to a folder on your computer/);
    expect(t).toMatch(/never delete Microsoft's installation files/);
    expect(t).not.toMatch(/WDB-previous/);
  });

  it('offers the read-only check as optional only, and no command-line menu', () => {
    const t = usbInstructionsText(NAMES);
    expect(t).toMatch(/Optional, for advanced users/);
    expect(t).toContain('setup.ps1 -Verify');
    expect(t).not.toMatch(/Prepare-InstallationUSB|-Mode (Discover|Plan|Apply)|confirmation code|Workflow (Create|Update)/);
  });

  it('README.txt and docs/INSTALLATION.txt in the ZIP carry the same five steps and link', () => {
    const zip = pkgOf().zip;
    for (const path of [`${PACKAGE_DIR}/README.txt`, `${PACKAGE_DIR}/docs/INSTALLATION.txt`]) {
      const doc = fileOf(zip, path).replace(/\r\n/g, '\n');
      const section = usbInstructionsText(NAMES);
      expect(doc, path).toContain(section);
      expect(section).toContain(MEDIA_CREATION_TOOL_URL);
      expect(section).toContain(usbLayout(NAMES, true).split('\n').map((l) => `  ${l}`).join('\n'));
      // The USB section is plain ASCII (read in the system code page; the health shortcut's own name
      // elsewhere in the file has an em dash), and the optional command is on a line of its own.
      expect(/^[\x20-\x7e\n\t]*$/.test(section), 'USB section is ASCII').toBe(true);
      expect(doc.split('\n').map((l) => l.trim())).toContain(usbVerifyCommand(NAMES));
      const steps = numberedSteps(section);
      expect(steps.map((l) => l.replace(/^\s*(\d+)\.\s.*$/, '$1')), path).toEqual(['1', '2', '3', '4', '5']);
      USB_STEPS.forEach((s, i) => expect(steps[i], path).toContain(s.title));
    }
    // Installing Windows is a separate section of INSTALLATION.txt, after the USB steps.
    const install = fileOf(zip, `${PACKAGE_DIR}/docs/INSTALLATION.txt`);
    expect(install.indexOf('Installing Windows from the USB drive')).toBeGreaterThan(install.indexOf(USB_SECTION_TITLE));
    expect(install).not.toMatch(/Rufus|dism \/Split-Image|FAT32/);
  });

  it('the sidebar offers the instructions, not the old assistant', () => {
    const items = NAV_GROUPS.flatMap((g) => g.items);
    expect(items.find((i) => i.target === 'usb-prep')?.label).toBe(USB_SECTION_TITLE);
    expect(items.map((i) => i.label)).not.toContain('Prepare Installation USB');
  });
});

describe('the USB Preparation Assistant is retired', () => {
  /** Every file of the website and the generator (src, the HTML pages, public). */
  function sources(dir: string): string[] {
    return readdirSync(dir).flatMap((n) => {
      const p = join(dir, n);
      return statSync(p).isDirectory() ? sources(p) : [p];
    });
  }
  const root = fileURLToPath(new URL('../../', import.meta.url));

  it('no website or generator file offers or mentions it', () => {
    const files = [...sources(join(root, 'src')), ...sources(join(root, 'public')), join(root, 'index.html'), join(root, 'manager.html')].filter((f) => /\.(ts|html|ps1|cmd|json|css|txt)$/.test(f));
    expect(files.length).toBeGreaterThan(50);
    const offenders = files.filter((f) => /Prepare-InstallationUSB|usb-preparation-assistant|WdbMediaAssistant|README-USB-Assistant|download-usb-assistant/.test(readFileSync(f, 'utf8')));
    expect(offenders).toEqual([]);
  });

  it('the generated package names no USB creation, formatting or erasing tool', () => {
    for (const e of readZip(pkgOf().zip)) {
      if (!/\.(txt|json|cmd)$/.test(e.path)) continue;
      expect(text(e.data), e.path).not.toMatch(/USB Preparation Assistant|Prepare-InstallationUSB|usb-preparation-assistant/);
    }
  });
});

describe('deployment ZIP: root items, integrity and the Microsoft media', () => {
  it('has exactly the three WDB root items and nothing of the Windows installation media', () => {
    const paths = readZip(pkgOf().zip).map((e) => e.path);
    expect([...new Set(paths.map((x) => (x.includes('/') ? `${x.split('/')[0]}/` : x)))].sort()).toEqual(['Windows-Deployment-Builder.json', 'WindowsDeployment/', 'autounattend.xml'].sort());
    // Extracting the ZIP never replaces a Microsoft file or folder at the root of the drive.
    const microsoft = /^(setup\.exe|autorun\.inf|bootmgr|bootmgr\.efi|boot|efi|sources|support|\$WinPEDriver\$)(\/|$)/i;
    expect(paths.filter((x) => microsoft.test(x))).toEqual([]);
  });

  it('every manifest entry is in the ZIP at its path with its SHA-256, and every package file is in the manifest', () => {
    const pkg = pkgOf();
    const entries = new Map(readZip(pkg.zip).map((e) => [e.path, e.data]));
    for (const f of pkg.manifest.files) {
      expect(f.path, 'relative, forward slashes, no parent segments').toMatch(/^(?!\/)(?!.*\.\.)[A-Za-z0-9._\-/ ]+$/);
      const data = entries.get(`${PACKAGE_DIR}/${f.path}`);
      expect(data, f.path).toBeDefined();
      expect(sha256(data!), f.path).toBe(f.sha256);
    }
    const listed = new Set(pkg.manifest.files.map((f) => `${PACKAGE_DIR}/${f.path}`));
    const unlisted = [...entries.keys()].filter((x) => x.startsWith(`${PACKAGE_DIR}/`) && x !== `${PACKAGE_DIR}/deployment-manifest.json` && !listed.has(x));
    expect(unlisted).toEqual([]);
  });

  it('the media block pins the answer file next to the package folder (contract 2, no requirements of the retired assistant)', () => {
    const pkg = pkgOf();
    const entries = readZip(pkg.zip);
    const manifest = JSON.parse(fileOf(pkg.zip, `${PACKAGE_DIR}/deployment-manifest.json`));
    const answer = entries.find((e) => e.path === 'autounattend.xml')!;
    expect(manifest.media.answerFile).toEqual({ fileName: 'autounattend.xml', size: answer.data.length, sha256: sha256(answer.data) });
    expect(manifest.media.contractVersion).toBe(MEDIA_CONTRACT_VERSION);
    expect(MEDIA_CONTRACT_VERSION).toBe(2);
    expect(manifest.media.layout).toEqual({ answerFile: 'autounattend.xml', packageDir: 'WindowsDeployment', backupsDir: 'WindowsDeployment/backups', driversDir: 'WindowsDeployment/drivers', setupDriversDir: '$WinPEDriver$' });
    expect(manifest.media).not.toHaveProperty('requirements');
    expect(manifest.media.drivers).toBeUndefined();
    expect(manifest.media.backup).toBeNull();
    expect(manifest.media.usbRequiredAfterSetup).toBe(false);
  });

  it('the answer file and its embedded runtime manifest have no media block (package scope only)', () => {
    const p = profile();
    const r = generateOk(p);
    expect(r.xml).not.toMatch(/"media"\s*:\s*\{/); // no media block (the organizer's "media" category name is not one)
    expect('media' in buildManifest(p).manifest).toBe(false);
    expect(fileOf(pkgOf(p).zip, 'autounattend.xml')).toBe(r.xml);
  });

  it('a migration package names its pinned backup and where it goes on the drive', () => {
    const p = profile((x) => {
      x.migration = {
        enabled: true,
        source: null,
        decisions: [],
        backup: { backupId: 'a1b2c3d4e5f60718', manifestSha256: 'A'.repeat(64), folderName: 'WDB-AppBackup-1', createdUtc: '', adapters: [{ id: 'git', items: 1, excluded: 0 }] },
        settings: [{ adapterId: 'git', enabled: true, conflict: 'keepExisting', installExtensions: false }],
        followUps: [],
      };
    });
    expect(mediaBlock(p, 'autounattend.xml', utf8('<x/>')).backup).toEqual({ backupId: 'a1b2c3d4e5f60718', manifestSha256: 'A'.repeat(64), folderName: 'WDB-AppBackup-1', location: 'WindowsDeployment/backups/WDB-AppBackup-1' });
    // The application engine looks for the settings backup at exactly this place on every drive.
    expect(MEDIA_LAYOUT.backupsDir).toBe('WindowsDeployment/backups');
    expect(engineSource).toContain('"WindowsDeployment\\backups\\$FolderName"');
  });

  it('setup.ps1 -Verify checks the answer file next to the folder, read-only', () => {
    const verify = setupSource.slice(setupSource.indexOf('if ($Verify) {'), setupSource.indexOf('if ($Status)'));
    expect(verify).toContain("$manifest['media']");
    // Only a folder at the root of a drive must have the answer file beside it; a folder on a
    // Windows installation drive (the ZIP extracted into a folder) is refused.
    expect(verify).toContain('[IO.Path]::GetPathRoot($root)');
    expect(verify).toMatch(/not at the root of the Windows installation drive/);
    expect(verify).toContain('Get-WddRawHash $answerPath');
    expect(verify).not.toMatch(/Remove-Item|Set-Content|Out-File|Copy-Item|Move-Item|New-Item|Format-|Clear-Disk|diskpart/i);
  });
});
