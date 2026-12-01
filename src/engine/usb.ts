/**
 * Preparing the Windows installation USB drive: the one set of instructions every surface uses
 * (the Deployment package page, Quick Deployment, the review steps, and README.txt and
 * INSTALLATION.txt inside the ZIP).
 *
 * Microsoft's Media Creation Tool creates the bootable Windows USB drive. WDB does not create,
 * format, partition or erase drives: it only provides the deployment files the user extracts onto
 * the finished drive. (The former USB Preparation Assistant was retired on 2026-11-30.)
 *
 * No imports: the deployment package builder imports this module, so names it owns (the package
 * folder, the reusable profile file) are passed in.
 */

export const USB_SECTION_TITLE = 'Prepare Your Windows Installation USB';
/** Microsoft's official Windows 11 download page (Media Creation Tool). Keep it official and direct. */
export const MEDIA_CREATION_TOOL_URL = 'https://www.microsoft.com/software-download/windows11';
export const MEDIA_CREATION_TOOL_LINK = "Download Microsoft's Windows 11 Media Creation Tool";

export interface UsbStep {
  title: string;
  text: string;
}

/** Exactly five steps. Booting and installing Windows are separate instructions, never part of these. */
export const USB_STEPS: readonly UsbStep[] = [
  { title: 'Download the installer.', text: "Download Microsoft's Windows 11 Media Creation Tool from the official Microsoft website." },
  { title: 'Insert a USB drive.', text: "Use an empty USB flash drive with more than 16 GB of capacity. Microsoft's tool may erase everything on it, so copy anything you want to keep somewhere else first." },
  { title: 'Run the tool.', text: "Open Microsoft's Media Creation Tool and follow its prompts to create Windows installation media." },
  { title: 'Select your USB drive.', text: "Choose the correct USB device and allow Microsoft's tool to finish preparing it." },
  { title: 'Copy your WDB deployment.', text: 'Extract the contents of the WDB deployment ZIP directly to the root of the finished Windows USB drive.' },
];

export interface UsbNames {
  /** The answer file at the drive root (autounattend.xml for a USB installation). */
  answerFile: string;
  /** The deployment folder (WindowsDeployment). */
  packageDir: string;
  /** The reusable profile (Windows-Deployment-Builder.json). */
  profileFile: string;
}

/** The three WDB items at the root of the USB drive, in the order shown. */
export const usbRootItems = (n: UsbNames): [string, string, string] => [n.answerFile, `${n.packageDir}\\`, n.profileFile];

/**
 * The example drive layout (WDB's items only; Microsoft's files are on the drive too). The website
 * draws the tree with box-drawing characters; README.txt and INSTALLATION.txt stay plain ASCII
 * (Notepad and Windows PowerShell 5.1 read them in the system code page).
 */
export function usbLayout(n: UsbNames, ascii = false): string {
  const [a, b, c] = usbRootItems(n);
  const [mid, last] = ascii ? ['+--', '\\--'] : ['├──', '└──'];
  return `USB Drive\\\n${mid} ${a}\n${mid} ${b}\n${last} ${c}`;
}

/** What the layout shows, what to keep, and how to extract (plain sentences, shown below the steps). */
export function usbCopyNotes(n: UsbNames): string[] {
  return [
    `These are the three items WDB adds to the root of the drive: ${n.answerFile}, the ${n.packageDir} folder and ${n.profileFile}. They are not the whole drive: Microsoft's Media Creation Tool has already put the Windows installation files and folders there (such as setup.exe, sources, boot and efi). Keep Microsoft's files exactly as they are: do not delete, rename or replace them, and do not format the drive again.`,
    `Extract the ZIP, do not just copy it: copying the .zip file itself onto the drive does not work. In File Explorer, right-click the ZIP, choose "Extract All...", click Browse and pick the USB drive itself (for example E:\\), so the three items land at the top level of the drive and not inside a new folder. If ${n.answerFile} ends up in a folder, Windows Setup will not find it.`,
    `${n.profileFile} is your reusable configuration: import it into Windows Deployment Builder later to change a setting and build this deployment again. Passwords are only in it if you chose that under Output.`,
  ];
}

/** Replacing an earlier WDB deployment on the same drive. */
export function usbExistingNotes(n: UsbNames): string[] {
  return [
    `Using a drive that already has a WDB deployment? If ${n.answerFile} or the ${n.packageDir} folder is already on it, extracting the new ZIP replaces the older deployment's files with the same names (Windows asks first), but files only the older deployment had stay behind, such as its drivers or settings backup.`,
    `Extracting does not keep a backup. Before you extract, move the older deployment's WDB items (${n.answerFile}, ${n.packageDir} and ${n.profileFile}, and a $WinPEDriver$ folder if an earlier deployment added one) from the USB drive to a folder on your computer, where they stay as a backup. Move only those WDB items: never delete Microsoft's installation files.`,
  ];
}

/** The optional read-only check (E: stands for the USB drive's letter). */
export const usbVerifyCommand = (n: UsbNames): string => `powershell -ExecutionPolicy Bypass -File E:\\${n.packageDir}\\setup.ps1 -Verify`;

/** Optional and read-only: checking the copied files. Never needed for the basic steps. */
export function usbVerifyParts(n: UsbNames): [string, string, string] {
  return [
    'Optional, for advanced users: to check the copied files, open PowerShell and run ',
    usbVerifyCommand(n),
    ` (use your USB drive's letter instead of E). It only reads files: it compares every deployment file and ${n.answerFile} with the package's checksums and changes nothing on the drive.`,
  ];
}

/** The same instructions as plain text (README.txt and INSTALLATION.txt in the ZIP). */
export function usbInstructionsText(n: UsbNames): string {
  const wrap = (text: string, indent: string) => {
    const words = text.split(' ');
    const lines: string[] = [];
    let line = '';
    for (const w of words) {
      if (line && indent.length + line.length + 1 + w.length > 96) {
        lines.push(line);
        line = w;
      } else line = line ? `${line} ${w}` : w;
    }
    if (line) lines.push(line);
    return lines.map((l) => indent + l).join('\n');
  };
  const steps = USB_STEPS.map((s, i) => wrap(`${i + 1}. ${s.title} ${s.text}`, '').replace(/\n/g, '\n   ')).join('\n');
  return `${USB_SECTION_TITLE}
${'='.repeat(USB_SECTION_TITLE.length)}

${MEDIA_CREATION_TOOL_LINK}: ${MEDIA_CREATION_TOOL_URL}

${steps}

WDB files added to the USB drive:

${usbLayout(n, true)
  .split('\n')
  .map((l) => `  ${l}`)
  .join('\n')}

${usbCopyNotes(n)
  .map((t) => wrap(t, ''))
  .join('\n\n')}

${usbExistingNotes(n)
  .map((t) => wrap(t, ''))
  .join('\n\n')}

${wrap('Optional, for advanced users: to check the copied files, open PowerShell and run', '')}

    ${usbVerifyCommand(n)}

${wrap(usbVerifyParts(n)[2].replace(/^ \((.*?)\)\. /, (_m, letter: string) => `${letter[0]!.toUpperCase()}${letter.slice(1)}. `), '')}
`;
}
