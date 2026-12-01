import type { GenerateResult } from '../engine/pipeline';
import type { Profile } from '../engine/schema/profile';
import { DATA_ROOT, RECOVERY_KIT_FILE } from '../engine/windows-update';
import { PACKAGE_DIR, PACKAGE_ROOT, PROFILE_FILE_NAME, RESUME_SCRIPT, STATUS_SCRIPT, buildDeploymentPackage, type DeploymentPackage } from '../engine/deployment';
import { USB_SECTION_TITLE } from '../engine/usb';
import { settingsRestoreActive } from '../engine/migration/plan';
import { driverMediaBlock } from '../engine/drivers';
import { clear, download, h } from './dom';
import { icon, type IconName } from './icons';
import { usbInstructionsBody } from './usb-instructions';
import { engineReleaseCard, reviewInstallCard } from './review-install';

/** The standalone Windows Update recovery download (scripts/build-update-recovery-kit.ts). */
const RECOVERY_KIT_URL = `downloads/${RECOVERY_KIT_FILE}`;

/** The ZIP for the current configuration, built on demand (in the browser, offline). */
export function currentPackage(p: Profile, result: GenerateResult): DeploymentPackage | null {
  return result.ok ? buildDeploymentPackage(p, result) : null;
}

export function downloadPackage(pkg: DeploymentPackage): void {
  download(pkg.fileName, pkg.zip, 'application/zip');
}

const kb = (n: number) => (n < 1024 ? `${n} B` : `${Math.ceil(n / 1024)} KB`);
const ROLE_LABELS: Record<string, string> = {
  'answer-file': 'answer file',
  manifest: 'manifest',
  entry: 'entry point',
  orchestrator: 'orchestrator',
  engine: 'engine',
  configuration: 'configuration',
  profile: 'profile',
  documentation: 'documentation',
  release: 'signed release',
};

export interface DeploymentPageHandle {
  el: HTMLElement;
  update(p: Profile, result: GenerateResult): void;
}

const card = (cls: string, ...children: (Node | null)[]) => h('section', { class: `card ${cls}` }, ...children);
const head = (title: string, ico: IconName, desc?: string) => h('div', { class: 'card-head' }, h('div', { class: 'card-title' }, icon(ico), h('h3', {}, title)), desc ? h('p', { class: 'card-desc' }, desc) : null);

export function renderDeploymentPage(): DeploymentPageHandle {
  let pkg: DeploymentPackage | null = null;
  let profileRef: Profile | undefined;
  let resultRef: GenerateResult | undefined;
  const ensure = () => (pkg ??= profileRef && resultRef ? currentPackage(profileRef, resultRef) : null);

  const status = h('div', { class: 'status-card', 'data-testid': 'package-status', 'aria-live': 'polite' });
  const sizeLabel = h('span', { class: 'btn-sub' });
  const downloadBtn = h(
    'button',
    { type: 'button', class: 'btn primary hero', 'data-action': 'download-package', onclick: () => { const x = ensure(); if (x) downloadPackage(x); } },
    icon('archive'),
    h('span', { class: 'btn-stack' }, h('span', { class: 'btn-label' }, 'Download deployment package'), sizeLabel),
  );
  const xmlOnly = h('button', { type: 'button', class: 'btn wide', 'data-action': 'download-xml-only', onclick: () => resultRef?.ok && resultRef.xml && download(resultRef.fileName, resultRef.xml, 'application/xml') }, icon('fileCode'), h('span', { class: 'btn-label' }, 'Download autounattend.xml only'));
  const contents = h('ul', { class: 'pkg-tree', 'data-testid': 'package-contents' });
  const stages = h('ol', { class: 'pkg-stages', 'data-testid': 'package-stages' });
  const usbBody = h('div', { class: 'usb-body', 'data-testid': 'usb-instructions' });
  // Engine 1.9.0: Review Install, rebuilt from the current selection on every change.
  const reviewSlot = h('div', { class: 'review-install-slot' });
  let usbAnswerFile = '';
  const usbBackup = h('p', { class: 'desc', 'data-testid': 'usb-backup-note' });
  const usbDrivers = h('p', { class: 'desc', 'data-testid': 'usb-drivers-note' });

  const el = h(
    'section',
    { class: 'page deployment', id: 'section-deployment', 'data-page': 'deployment', 'aria-labelledby': 'title-deployment', hidden: true },
    h(
      'header',
      { class: 'page-head' },
      h('div', { class: 'page-icon' }, icon('usb')),
      h(
        'div',
        {},
        h('h2', { id: 'title-deployment', tabindex: -1 }, 'Deployment package'),
        h('p', { class: 'intro' }, 'One ZIP for a USB installation: the answer file plus every script, setting and check the installed computer needs. Built in this browser; nothing is uploaded.'),
      ),
    ),
    h(
      'div',
      { class: 'review-grid' },
      h(
        'div',
        { class: 'review-main' },
        status,
        reviewSlot,
        card(
          'choices-card',
          head('What to download', 'download', 'Three ways to take the configuration with you.'),
          h(
            'div',
            { class: 'dl-options' },
            h('div', { class: 'dl-option recommended' }, h('strong', {}, 'Complete deployment package (recommended)'), h('p', {}, `${PACKAGE_DIR}\\ plus the answer file, ready to extract to the root of a Windows 11 installation USB drive. Verifies itself; works after the USB drive is removed.`)),
            h('div', { class: 'dl-option' }, h('strong', {}, 'Answer file only'), h('p', {}, 'autounattend.xml by itself. It already embeds the Windows Update and application engines and the orchestrator, but it has no manual entry point, documentation or verification tools.')),
            h('div', { class: 'dl-option' }, h('strong', {}, 'Individual scripts'), h('p', {}, 'Single engine files for inspection or troubleshooting: ', h('a', { href: '#deployment-assets' }, 'Deployment assets'), ' on the Review page.')),
            h(
              'div',
              { class: 'dl-option', 'data-testid': 'update-recovery-download' },
              h('strong', {}, 'Windows Update recovery and health audit (computers already installed)'),
              h('p', {}, 'Retry Windows Update with the current engine on a computer that is already installed (also one deployed before engine 2.0.0, whose updates failed with 0x80131508), and the read-only health audit. Status, check for updates, retry, diagnostics; the original Windows Update results and report are never changed, and nothing runs by itself. Packages built now already include both (Deployment Recovery, menu U). ', h('a', { href: RECOVERY_KIT_URL, download: '' }, 'Download (ZIP)')),
            ),
          ),
        ),
        card(
          'contents-card',
          head('Package contents', 'list', 'Every file, its size and its role. The manifest lists the SHA-256 of each one; setup.ps1 and the orchestrator check them before running anything.'),
          contents,
          h(
            'p',
            { class: 'desc' },
            'How the files reach the installed system: Windows Setup copies the answer file to C:\\Windows\\Panther and, during the specialize pass, the answer file extracts its embedded scripts to C:\\Windows\\Setup\\Scripts (Administrators only). At the first sign-in the orchestrator verifies them against the manifest and copies them to ',
            h('code', {}, PACKAGE_ROOT),
            '. No drive letter is assumed and the USB drive is not needed after Setup.',
          ),
        ),
        engineReleaseCard(),
        card(
          'usb-prep-card',
          h(
            'div',
            { class: 'card-head', id: 'usb-prep' },
            h('div', { class: 'card-title' }, icon('usb'), h('h3', {}, USB_SECTION_TITLE)),
            h('p', { class: 'card-desc' }, "Microsoft's Media Creation Tool makes the Windows installation USB drive. WDB only provides the deployment files you copy onto it: this website never creates, formats or changes a drive."),
          ),
          usbBody,
          usbBackup,
          usbDrivers,
        ),
      ),
      h(
        'aside',
        { class: 'review-side' },
        card('actions-card', head('Download', 'archive', 'Built in this browser from the current configuration.'), h('div', { class: 'action-stack' }, downloadBtn, xmlOnly)),
        card('stages-card', head('Stage order', 'layers', 'What runs after installation, in which context.'), stages),
        card(
          'after-card',
          head('After installing Windows', 'check'),
          h(
            'p',
            { class: 'desc', 'data-testid': 'after-install' },
            'At the first sign-in the deployment starts by itself and opens a progress window; "Deployment report" appears on the desktop when it has finished. Then remove the answer file from the USB drive, or keep the drive private: another computer started from it would be installed with the same settings, and the file can contain passwords.',
          ),
        ),
        card(
          'recovery-card',
          head('Manual recovery', 'terminal', 'On the installed computer, in an elevated PowerShell window.'),
          h(
            'dl',
            { class: 'recovery' },
            h('dt', {}, 'Show progress'),
            h('dd', {}, h('code', {}, `powershell -ExecutionPolicy Bypass -File "${PACKAGE_ROOT}\\${STATUS_SCRIPT.replace(/\//g, '\\')}"`)),
            h('dt', {}, 'Resume after a problem'),
            h('dd', {}, h('code', {}, `powershell -ExecutionPolicy Bypass -File "${PACKAGE_ROOT}\\${RESUME_SCRIPT.replace(/\//g, '\\')}"`)),
            h('dt', {}, 'Restart one stage'),
            h('dd', {}, h('code', {}, '… Resume-Deployment.ps1 -RestartStage applications')),
            h('dt', {}, 'Run on another installation'),
            h('dd', {}, 'Right-click ', h('code', {}, `${PACKAGE_DIR}\\setup.cmd`), ' › Run as administrator'),
            h('dt', {}, 'Logs and report'),
            h('dd', {}, h('code', {}, `${DATA_ROOT}\\Deployment\\logs`), ' · ', h('code', {}, `${DATA_ROOT}\\reports`)),
          ),
        ),
      ),
    ),
  );

  return {
    el,
    update(p, result) {
      profileRef = p;
      resultRef = result;
      pkg = null;
      clear(reviewSlot);
      reviewSlot.append(reviewInstallCard(p));
      if (usbAnswerFile !== p.output.answerFileName) {
        usbAnswerFile = p.output.answerFileName;
        clear(usbBody);
        usbBody.append(...usbInstructionsBody({ answerFile: usbAnswerFile, packageDir: PACKAGE_DIR, profileFile: PROFILE_FILE_NAME }));
      }
      // Advanced features whose files stay outside the ZIP: copied by hand after step 5.
      usbBackup.hidden = !settingsRestoreActive(p);
      usbBackup.textContent = settingsRestoreActive(p)
        ? `This deployment also restores application settings: after extracting the ZIP, copy the backup folder ${p.migration.backup!.folderName} to the USB drive as WindowsDeployment\\backups\\${p.migration.backup!.folderName}. The deployment accepts only that backup (checked against its pinned SHA-256). The drive then holds personal configuration data: keep it private.`
        : '';
      const dm = driverMediaBlock(p);
      usbDrivers.hidden = !dm;
      usbDrivers.textContent = dm
        ? `This deployment also uses the offline driver bundle ${dm.bundle.folderName}: after extracting the ZIP, copy that folder to the USB drive as WindowsDeployment\\drivers\\${dm.bundle.folderName}. The deployment accepts only that bundle (checked against its pinned SHA-256).${dm.setupCritical ? ` Required for this computer: copy its ${dm.setupCritical.packages.length} storage driver package(s) also to $WinPEDriver$\\${dm.bundle.folderName} at the root of the drive, so Windows Setup can see the disk (WindowsDeployment\\docs\\INSTALLATION.txt lists them).` : ''}`
        : '';
      const errors = result.issues.filter((i) => i.severity === 'error');
      clear(status);
      clear(contents);
      clear(stages);
      downloadBtn.disabled = !result.ok;
      xmlOnly.disabled = !result.ok;
      if (!result.ok) {
        status.className = 'status-card error';
        status.append(
          h('div', { class: 'status-icon' }, icon('x')),
          h('div', { class: 'status-body' }, h('div', { class: 'status-title' }, h('strong', {}, `Package blocked: ${errors.length} problem(s) to fix`)), h('p', {}, 'The package is built from a valid answer file only. See Review & download for the list.'), h('a', { href: '#section-review' }, 'Go to Review & download')),
        );
        sizeLabel.textContent = 'unavailable';
        contents.append(h('li', { class: 'empty' }, 'Available once the errors are fixed.'));
        return;
      }
      const x = ensure()!;
      const warnings = x.warnings;
      status.className = `status-card ${warnings.length ? 'warn' : 'ok'}`;
      status.append(
        h('div', { class: 'status-icon' }, icon('check')),
        h(
          'div',
          { class: 'status-body' },
          h('div', { class: 'status-title' }, h('strong', {}, `Ready: ${x.fileName}`), warnings.length ? h('span', { class: 'pill warn' }, icon('alert'), `${warnings.length} warning${warnings.length === 1 ? '' : 's'}`) : null),
          h('p', {}, `${x.entries.length} files, ${kb(x.zip.length)}. Package ${x.manifest.packageId}.`),
          warnings.length ? h('ul', { class: 'status-list' }, warnings.map((w) => h('li', { class: 'warning' }, icon('alert'), h('span', {}, w)))) : null,
        ),
      );
      sizeLabel.textContent = `${x.fileName} · ${kb(x.zip.length)}`;
      for (const e of x.entries) {
        // Indentation by data attribute, not a style attribute: the Content-Security-Policy allows no inline styles.
        const depth = Math.min(e.path.split('/').length - 1, 6);
        contents.append(
          h(
            'li',
            { 'data-file': e.path, 'data-depth': depth },
            icon(e.path.endsWith('.ps1') || e.path.endsWith('.cmd') ? 'terminal' : e.path.endsWith('.json') ? 'code' : 'file'),
            h('code', {}, e.path),
            h('span', { class: `badge role-${e.role}` }, ROLE_LABELS[e.role] ?? e.role),
            h('span', { class: 'asset-size' }, kb(e.size)),
            h('span', { class: 'choice-desc' }, e.description),
          ),
        );
      }
      for (const s of [...x.manifest.stages].sort((a, b) => a.order - b.order)) {
        const state = !s.implemented ? ['Not implemented', 'muted'] : s.enabled ? ['On', 'ok'] : ['Off', 'muted'];
        const where = s.id === 'drivers' && s.enabled ? ' · offline drivers from the bundle; downloads only verified packages' : '';
        stages.append(
          h(
            'li',
            { 'data-stage': s.id },
            h('span', { class: 'step-num' }, String(s.order)),
            h(
              'div',
              {},
              h('strong', {}, s.name, ' ', h('span', { class: `pill ${state[1]}` }, state[0]!)),
              h('span', {}, `${s.context === 'SYSTEM' ? 'Runs as SYSTEM' : 'Runs as the signed-in user (elevated)'}${s.requiresInternet ? ' · needs Internet' : ' · works offline'}${where}`),
            ),
          ),
        );
      }
    },
  };
}
