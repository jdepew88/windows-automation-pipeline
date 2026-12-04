import type { GenContext } from '../../engine/context';
import type { FeatureAction, Profile } from '../../engine/schema/profile';
import type { SettingDef } from '../../engine/settings/types';
import type { Issue } from '../../engine/validation/issues';

/**
 * Schema 15: Windows optional features, optional Print and Document Services components, the
 * Microsoft XPS Document Writer and the system drive label.
 *
 * Every change goes through Windows servicing (Enable-/Disable-WindowsOptionalFeature, or
 * Remove-WindowsCapability where a build ships a component as a capability) and is verified; nothing
 * deletes Windows files. A feature a build does not have is reported as not present, never as a
 * failure. With a deployment the optional features are changed at the first sign-in before the
 * stages start (Windows Update's restarts finish them) and verified at the end; the printer
 * components are changed at the end, after Office and the applications.
 */

export type OptionalFeatureKey = keyof Profile['system']['optionalFeatures'];
export type PrintFeatureKey = keyof Profile['system']['printFeatures'];

export interface FeatureInfo {
  featureName: string;
  /** Windows capability that replaces the feature on some builds (Windows Fax and Scan on 24H2). */
  capabilityName?: string;
  label: string;
  /** What the feature is for, shown under the control. */
  about: string;
  /** Actions offered (unchanged always is). */
  actions: FeatureAction[];
}

export const OPTIONAL_FEATURES: Record<OptionalFeatureKey, FeatureInfo> = {
  virtualMachinePlatform: {
    featureName: 'VirtualMachinePlatform',
    label: 'Virtual Machine Platform',
    about:
      'The virtualization platform WSL 2, Docker Desktop and Windows Subsystem for Android use. Needs hardware virtualization (Intel VT-x / AMD-V) turned on in the firmware to run virtual machines; the feature itself installs either way and the health report says when virtualization is off in the firmware. Finished by a restart.',
    actions: ['enable', 'disable'],
  },
  windowsSubsystemForLinux: {
    featureName: 'Microsoft-Windows-Subsystem-Linux',
    label: 'Windows Subsystem for Linux',
    about:
      'Turns on WSL only: no Linux distribution is installed. A distribution (for example Ubuntu) is installed only when it is selected in the application catalog, or later with "wsl --install -d <name>". The first "wsl" command may update the WSL package from Microsoft. Finished by a restart.',
    actions: ['enable', 'disable'],
  },
  remoteDifferentialCompression: {
    featureName: 'MSRDC-Infrastructure',
    label: 'Remote Differential Compression API Support',
    about:
      'Lets compatible software synchronize files by sending only the changed parts instead of whole files. Windows Update and WinGet do not need it; some synchronization and enterprise applications do. Left unchanged by default.',
    actions: ['disable', 'enable'],
  },
  smbDirect: {
    featureName: 'SmbDirect',
    label: 'SMB Direct',
    about: 'SMB file sharing over RDMA network adapters (high-end server networking). Its existing state is kept by default.',
    actions: ['enable', 'disable'],
  },
  workFoldersClient: {
    featureName: 'WorkFolders-Client',
    label: 'Work Folders Client',
    about: 'Synchronizes files with a Work Folders file server (organizations only). Its existing state is kept by default.',
    actions: ['enable', 'disable'],
  },
  // Schema 16 (post-deployment 5): .NET Framework 3.5 left the application catalog; it is this
  // Windows feature (Feature on Demand), enabled by Windows servicing with its files from Windows Update.
  netFx3: {
    featureName: 'NetFx3',
    label: '.NET Framework 3.5 (includes .NET 2.0 and 3.0)',
    about:
      'Older programs written for .NET 2.0, 3.0 or 3.5 need it (Windows offers to add it when such a program starts). Turning it on downloads its files from Windows Update, so it needs the network; on a computer managed by WSUS or a policy that blocks that download, it is reported as not changed. Left unchanged by default.',
    actions: ['enable', 'disable'],
  },
};

export const PRINT_FEATURES: Record<PrintFeatureKey, FeatureInfo> = {
  internetPrinting: {
    featureName: 'Printing-Foundation-InternetPrinting-Client',
    label: 'Internet Printing Client',
    about:
      'Prints to printers shared over HTTP/IPP URLs (http://server/printers/...). Ordinary USB and network printers do not use it, but some print servers do, so it is left unchanged by default.',
    actions: ['disable', 'enable'],
  },
  lpdService: {
    featureName: 'Printing-Foundation-LPDPrintService',
    label: 'LPD Print Service',
    about: 'Lets UNIX computers print to printers shared by this PC (LPD server). Off in Windows by default; the default keeps it off.',
    actions: ['disable', 'enable'],
  },
  lprPortMonitor: {
    featureName: 'Printing-Foundation-LPRPortMonitor',
    label: 'LPR Port Monitor',
    about: 'Prints to UNIX (LPD) print servers. Off in Windows by default; ordinary network printers use the Standard TCP/IP or WSD port instead.',
    actions: ['disable', 'enable'],
  },
  faxAndScan: {
    featureName: 'FaxServicesClientPackage',
    capabilityName: 'Print.Fax.Scan~~~~0.0.1.0',
    label: 'Windows Fax and Scan',
    about:
      'The legacy fax and scanning program. Scanning keeps working through the Windows Scan app, Paint, the printer vendor software and the "Scan" button of Printers & scanners. Removed by default; it can be added again under Settings > System > Optional features.',
    actions: ['disable', 'enable'],
  },
};

export const XPS_FEATURE = 'Printing-XPSServices-Features';
export const PRINT_TO_PDF_FEATURE = 'Printing-PrintToPDFServices-Features';
/** Never changed: Printing-Foundation-Features (the parent of the components above) and the Print Spooler. */
export const NEVER_CHANGED = ['Printing-Foundation-Features', 'the Print Spooler service'];

export interface FeatureChange {
  key: string;
  featureName: string;
  capabilityName?: string;
  label: string;
  action: 'enable' | 'disable';
  group: 'printing' | 'optional';
}

/** The changes a profile asks for (unchanged features are absent). */
export function featureChanges(p: Profile): FeatureChange[] {
  const out: FeatureChange[] = [];
  const add = (group: FeatureChange['group'], table: Record<string, FeatureInfo>, values: Record<string, FeatureAction>) => {
    for (const [key, info] of Object.entries(table)) {
      const action = values[key];
      if (!action || action === 'unchanged') continue;
      out.push({ key, featureName: info.featureName, ...(info.capabilityName ? { capabilityName: info.capabilityName } : {}), label: info.label, action, group });
    }
  };
  add('optional', OPTIONAL_FEATURES, p.system.optionalFeatures);
  add('printing', PRINT_FEATURES, p.system.printFeatures);
  return out;
}

/**
 * NTFS volume labels: at most 32 characters, none of \ / : * ? " < > | or control characters. The
 * typographic single quotes U+2018-U+201B are refused too: PowerShell treats them as quote characters,
 * so a label with an autocorrected apostrophe would end the quoted string in a generated command.
 */
// eslint-disable-next-line no-control-regex -- control characters are exactly what a volume label must not contain
export const DRIVE_LABEL_INVALID = /[\\/:*?"<>|\u0000-\u001f‘-‛]/;
export const DRIVE_LABEL_SUGGESTIONS = ['Windows SSD', 'Windows HD'];

export function driveLabel(p: Profile): string | null {
  const l = p.system.systemDriveLabel.trim();
  return l ? l : null;
}

const ACTION_LABEL: Record<FeatureAction, string> = { unchanged: 'Leave unchanged', enable: 'Turn on', disable: 'Turn off' };

function featureSetting(path: string, info: FeatureInfo, defaultText: string, section: 'system'): SettingDef {
  return {
    path,
    section,
    label: info.label,
    control: 'select',
    choices: (['unchanged', ...info.actions] as FeatureAction[]).map((v) => ({ value: v, label: ACTION_LABEL[v] })),
    description: `${info.about} ${defaultText}`,
    applicability: `Windows 10/11 builds that include the optional feature ${info.featureName}${info.capabilityName ? ` (or the capability ${info.capabilityName})` : ''}; a build without it reports "not present"`,
    stages: ['firstLogon'],
    mapping: `${info.capabilityName ? `${info.featureName} (feature) or ${info.capabilityName} (capability): ` : ''}Enable-/Disable-WindowsOptionalFeature -Online -FeatureName ${info.featureName} -NoRestart${info.capabilityName ? ' / Remove-WindowsCapability -Online' : ''}, verified with Get-WindowsOptionalFeature`,
    advanced: true,
    verification: 'documented',
  };
}

export const settings: SettingDef[] = [
  {
    path: 'system.removeXpsWriter',
    section: 'system',
    label: 'Remove the Microsoft XPS Document Writer virtual printer',
    control: 'checkbox',
    description:
      'On (default): turns off the Windows optional feature "Microsoft XPS Document Writer" at the end of the deployment (Windows servicing, no files deleted, no restart forced) and verifies that the feature is off and its print queue is gone. XPS files can still be opened with the XPS Viewer if it is installed. It can be turned back on in Windows Features.',
    applicability: 'Windows 10/11 builds that include Printing-XPSServices-Features',
    stages: ['firstLogon'],
    mapping: `WindowsExperience.ps1 (finalization, SYSTEM): Disable-WindowsOptionalFeature -Online -FeatureName ${XPS_FEATURE} -NoRestart; Get-WindowsOptionalFeature and Get-Printer 'Microsoft XPS Document Writer'`,
    advanced: false,
    verification: 'documented',
  },
  ...(Object.entries(PRINT_FEATURES) as [PrintFeatureKey, FeatureInfo][]).map(([k, info]) =>
    featureSetting(`system.printFeatures.${k}`, info, 'Changed at the end of the deployment, after Office and the applications. The Print Spooler and Printing-Foundation-Features (which USB and network printers need) are never changed.', 'system'),
  ),
  ...(Object.entries(OPTIONAL_FEATURES) as [OptionalFeatureKey, FeatureInfo][]).map(([k, info]) =>
    featureSetting(`system.optionalFeatures.${k}`, info, 'With a deployment it is changed at the first sign-in, before Windows Update (whose restarts finish it), and verified at the end; the report says when a restart is still needed.', 'system'),
  ),
  {
    path: 'system.systemDriveLabel',
    section: 'setup',
    label: 'Windows system drive label',
    control: 'text',
    placeholder: 'Windows SSD',
    description:
      'The name File Explorer shows for the drive Windows is installed on (owner default "Windows SSD"; "Windows HD" for a hard disk, or any label up to 32 characters). Empty = leave the label unchanged. Only the label of the installed Windows volume changes: no formatting, drive letter, partition or encryption change, and no other drive or the installation USB is touched. The label is a name, not a statement about the hardware; when the system disk is a hard disk the report suggests "Windows HD" without changing the chosen label.',
    applicability: 'Windows 10/11 (NTFS system volume)',
    stages: ['firstLogon'],
    mapping: 'WindowsExperience.ps1 (finalization, SYSTEM): the volume of %SystemDrive% (Get-Volume), Set-Volume -NewFileSystemLabel, read back',
    advanced: false,
    verification: 'documented',
  },
];

export function validate(p: Profile, issues: Issue[]): void {
  const l = p.system.systemDriveLabel;
  if (l.trim().length > 32) issues.push({ path: 'system.systemDriveLabel', severity: 'error', message: 'A volume label can have at most 32 characters.' });
  if (DRIVE_LABEL_INVALID.test(l)) issues.push({ path: 'system.systemDriveLabel', severity: 'error', message: 'A volume label cannot contain \\ / : * ? " < > |, typographic quotes (‘ ’) or control characters.' });
  const f = p.system.optionalFeatures;
  if (f.windowsSubsystemForLinux === 'enable' && f.virtualMachinePlatform === 'disable') {
    issues.push({ path: 'system.optionalFeatures.virtualMachinePlatform', severity: 'warning', message: 'WSL 2 (the default WSL version) needs Virtual Machine Platform; with it turned off only WSL 1 works.' });
  }
}

/** PowerShell for a FirstLogon command (used only when no deployment stage runs). */
function featureCommand(c: FeatureChange): string {
  const verb = c.action === 'enable' ? 'Enable-WindowsOptionalFeature' : 'Disable-WindowsOptionalFeature';
  const extra = c.action === 'enable' ? ' -All' : '';
  const cap = c.capabilityName && c.action === 'disable' ? ` if ($null -eq $f) { $c = Get-WindowsCapability -Online -Name '${c.capabilityName}' -ErrorAction SilentlyContinue; if ($c -and $c.State -eq 'Installed') { Remove-WindowsCapability -Online -Name '${c.capabilityName}' | Out-Null; } }` : '';
  return `try { $f = Get-WindowsOptionalFeature -Online -FeatureName '${c.featureName}' -ErrorAction SilentlyContinue; if ($f) { ${verb} -Online -FeatureName '${c.featureName}'${extra} -NoRestart -ErrorAction 'Stop' | Out-Null; }${cap} } catch { Write-Warning "${c.label}: $_"; }`;
}

/** Without a deployment (nothing runs at its end), the changes are made at the first sign-in instead. */
export function modify(ctx: GenContext, deploymentRuns: boolean): void {
  if (deploymentRuns) return;
  const p = ctx.profile;
  for (const c of featureChanges(p)) ctx.seq.firstLogon.append(featureCommand(c));
  if (p.system.removeXpsWriter) ctx.seq.firstLogon.append(featureCommand({ key: 'xps', featureName: XPS_FEATURE, label: 'Microsoft XPS Document Writer', action: 'disable', group: 'printing' }));
  const label = driveLabel(p);
  if (label) ctx.seq.firstLogon.append(`try { Set-Volume -DriveLetter $env:SystemDrive.Substring(0, 1) -NewFileSystemLabel '${label.replace(/['‘-‛]/g, "''")}' -ErrorAction 'Stop'; } catch { Write-Warning "System drive label: $_"; }`);
}
