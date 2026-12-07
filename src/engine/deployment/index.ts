import bitLockerGuide from '../../../docs/bitlocker-without-tpm.md?raw';
import commonSource from './scripts/DeploymentCommon.ps1?raw';
import stageSource from './scripts/Stage-Deployment.ps1?raw';
import initializeSource from './scripts/Initialize-Deployment.ps1?raw';
import orchestratorSource from './scripts/DeploymentOrchestrator.ps1?raw';
import showSource from './scripts/Show-DeploymentStatus.ps1?raw';
import resumeSource from './scripts/Resume-Deployment.ps1?raw';
import completeSource from './scripts/Complete-Deployment.ps1?raw';
import setupSource from './scripts/setup.ps1?raw';
import policySource from './scripts/Set-UpdatePolicy.ps1?raw';
import recoverySource from './scripts/DeploymentRecovery.ps1?raw';
import statusServerSource from './scripts/DeploymentStatusServer.ps1?raw';
import powerSource from './scripts/DeploymentPower.ps1?raw';
import displaySource from './scripts/DisplayScaling.ps1?raw';
import experienceSource from './scripts/WindowsExperience.ps1?raw';
import type { GenContext } from '../context';
import type { GenerateResult } from '../pipeline';
import type { Profile } from '../schema/profile';
import { lookup } from '../../data';
import { deploymentFileBase, deploymentName, resolveIdentity } from '../naming';
import { exportProfile, hasSecrets } from '../profiles';
import { orchestrationAsset } from '../orchestration';
import { DATA_ROOT, EMBEDDED_UPDATE_FILES, ENGINE_VERSION, POLICY_RESULT_FILE, TASK_NAME, TASK_PATH, ongoingPolicyDeferred, resolveDrivers, updateEngineAssets } from '../windows-update';
import { APP_ENGINE_FILE, APP_ENGINE_VERSION, APP_PROFILE_FILE, APP_TASK_NAME, RESTORATION_FILE, RETRY_TIMING, SECURITY_DIR, SECURITY_MARKER, SECURITY_RESULT, SECURITY_STATUS, SECURITY_TASK_NAME, applicationAssets, applicationsActive, embeddedAppFiles, securityActive, securityAssets, securityPackages } from '../applications';
import inventorySource from './scripts/DeploymentInventory.ps1?raw';
import { INVENTORY_SCRIPT } from '../experience';
import { STARTUP_BACKUP_ROOT, STARTUP_CONFIG, STARTUP_LAUNCHER, STARTUP_PACKAGE_DIR, STARTUP_REPORT_DIR, STARTUP_RULES, STARTUP_SCRIPT, STARTUP_SHORTCUT, STARTUP_VERSION, startupAssets, startupCleanupActive } from '../startup';
import { ORGANIZER_BACKUP_ROOT, ORGANIZER_CONFIG, ORGANIZER_LAUNCHER, ORGANIZER_PACKAGE_DIR, ORGANIZER_REPORT_DIR, ORGANIZER_RULES, ORGANIZER_SCRIPT, ORGANIZER_SHORTCUT, ORGANIZER_VERSION, organizerActive, organizerAssets, organizerConfig } from '../start-menu';
import { ALLOWED_SIGNERS_FILE, ENGINE_RELEASE, RELEASE_DIR, RELEASE_MANIFEST_FILE, RELEASE_NAMESPACE, RELEASE_PRINCIPAL, RELEASE_SIGNATURE_FILE, RELEASE_TEXT, REVOKED_KEYS_FILE, releaseLinks } from '../release';
import { verifyText } from '../release/verify-text';
import { migrationActive, settingsRestoreActive } from '../migration/plan';
import { adapterById } from '../migration/adapters';
import { allProfiles, effectiveDevices, manualItems, resolveSelection } from '../applications/selection';
import { DRIVER_STAGE, DRIVER_FINAL_STATUSES } from '../drivers/contract';
import { DRIVER_ENGINE_VERSION, DRIVER_TASK_NAME, EMBEDDED_DRIVER_FILES, MEDIA_DRIVERS_DIR, MEDIA_WINPE_DRIVERS_DIR, driverAssets, driverTiming, driversActive } from '../drivers';
import { isEffective, PHASES } from '../../features/scripts';
import { sha256, utf8 } from './sha256';
import { createZip } from './zip';
import { mediaBlock } from '../media';
import { usbInstructionsText, type UsbNames } from '../usb';
import { DISPLAY_SCRIPT, displayActive, displayManifest } from '../display';
import { EXPERIENCE_SCRIPT, experienceActive, experienceManifest } from '../experience';
import { EMBEDDED_HEALTH_FILES, HEALTH_DIR, HEALTH_ENGINE_VERSION, HEALTH_REPORT_DIR, HEALTH_REPORT_FILE, HEALTH_SHORTCUT, HEALTH_TOOL, healthActive, healthAssets } from '../health';
import { OFFICE_CATALOG, OFFICE_ENGINE_VERSION, OFFICE_FINAL_STATUSES, OFFICE_INSTALLER_FILE, OFFICE_REPOSITORY, OFFICE_SOURCES, OFFICE_STAGE, OFFICE_TASK_NAME, embeddedOfficeFile, officeActive, officeAssets, officeConfiguration, officeExcludedApps, officeProduct } from '../office';
import { activationActive, activationFiles, activationNeedsTechnician, activationPlan } from '../activation';

/**
 * Phase 4: the USB deployment package and the first-boot orchestrator.
 *
 * The answer file stays the carrier: everything the installed computer needs (both engines, the
 * orchestrator scripts and the manifest) is embedded in autounattend.xml and extracted during
 * specialize from Setup's own copy, so nothing depends on the USB drive's letter or on the drive
 * still being attached. The ZIP adds the same files as a WindowsDeployment folder for
 * verification, manual runs on other installations (setup.cmd) and recovery.
 */

export const DEPLOYMENT_VERSION = '1.3.0';
export const PACKAGE_DIR = 'WindowsDeployment';
export const PACKAGE_FILE_NAME = 'windows-deployment-package.zip';
/** 2026-12-06: the ZIP is named after the deployment (Joe-Desktop-deployment-package.zip); the files inside keep their fixed names. */
export const packageFileName = (p: Profile): string => `${deploymentFileBase(deploymentName(p))}-deployment-package.zip`;
/**
 * Schema 12: the reusable WDB profile at the root of every ZIP, beside the answer file and the
 * deployment folder. Not a Windows Setup answer file: import it on the website to edit and generate
 * the deployment again.
 */
export const PROFILE_FILE_NAME = 'Windows-Deployment-Builder.json';
export const MANIFEST_FILE = 'deployment-manifest.json';
export const MANIFEST_FORMAT = 'windows-deployment-builder/deployment-manifest';
/** Embedded files are extracted under this folder (Administrators-only by default). */
export const SETUP_SCRIPTS_DIR = 'C:\\Windows\\Setup\\Scripts';
export const DEPLOY_STAGING_DIR = `${SETUP_SCRIPTS_DIR}\\Deployment`;
export const MONITOR_TASK = { path: TASK_PATH, name: 'Deployment' } as const;
export const PACKAGE_ROOT = `${DATA_ROOT}\\Package`;
export const DEPLOYMENT_STATE = `${DATA_ROOT}\\state\\deployment.json`;
export const DEPLOYMENT_STATUS = `${DATA_ROOT}\\Deployment\\status.json`;
export const DEPLOYMENT_MARKER = `${DATA_ROOT}\\state\\deployment.done`;
export const DEPLOYMENT_REPORT = `${DATA_ROOT}\\reports\\deployment-report.txt`;
export const INITIALIZE_SCRIPT = 'scripts/bootstrap/Initialize-Deployment.ps1';
export const RESUME_SCRIPT = 'scripts/orchestrator/Resume-Deployment.ps1';
export const STATUS_SCRIPT = 'scripts/orchestrator/Show-DeploymentStatus.ps1';
/** Schema 12: temporary deployment settings (power plan, deployment-only automatic sign-in) and their guard task. */
export const POWER_SCRIPT = 'scripts/common/DeploymentPower.ps1';
export const POWER_GUARD_TASK = { path: TASK_PATH, name: 'PowerGuard' } as const;
/** Phase 5: the technician recovery tool (status, retry, resume, diagnostics). */
export const RECOVERY_SCRIPT = 'scripts/recovery/DeploymentRecovery.ps1';
export const RECOVERY_TOOL = `${PACKAGE_ROOT}\\scripts\\recovery\\DeploymentRecovery.ps1`;
/** Orchestrator 1.2.0: the read-only deployment monitor (HTTP) and the viewer tasks. */
export const STATUS_SERVER_SCRIPT = 'scripts/monitor/DeploymentStatusServer.ps1';
export const PROGRESS_TASK = { path: TASK_PATH, name: 'Progress' } as const;
export const STATUS_SERVER_TASK = { path: TASK_PATH, name: 'StatusServer' } as const;
/** The progress window and the monitor page refresh this often. */
export const PROGRESS_REFRESH_SECONDS = 7;
/** How long the monitor shows the final results after the deployment before it stops. */
export const MONITOR_FINAL_REPORT_HOURS = 24;
export const monitorActive = (p: Profile) => deploymentActive(p) && p.monitoring.enabled;
/** Machine-readable outcomes (status.json, the report and the recovery tool's exit code). */
export const OUTCOME_CODES = {
  Succeeded: 0,
  CompletedWithWarnings: 10,
  CompletedWithFailures: 20,
  Incomplete: 25,
  PausedAwaitingNetwork: 30,
  PausedAwaitingReboot: 31,
  PausedAwaitingUser: 32,
  InProgress: 40,
  FailedToInitialize: 50,
  Failed: 60,
} as const;
/** State and result schema versions written by this package (each engine reads older ones). */
export const STATE_SCHEMAS = { deploymentState: 2, applicationState: 2, applicationResult: 2, deploymentReport: 2 } as const;

/** True when the package carries the recovery tool. */
export const recoveryToolIncluded = (p: Profile) => p.applications.recovery.includeRecoveryTool || activationNeedsTechnician(p);

/** Orchestrator limits (in addition to each engine's own limits, which are unchanged). */
export const ORCHESTRATOR_LIMITS = {
  launchAttempts: 2,
  stalledAfterMinutes: 120,
  /** No-progress limit while Windows Update downloads or installs (and never while Windows is servicing). */
  longOperationMinutes: 240,
  /** Automatic recoveries of one stalled stage before a technician is needed. */
  autoRecoveries: 2,
  monitorIntervalMinutes: 5,
  graceHours: 24,
  /** Orchestrator 1.3.0: restarts the monitor itself does when Windows still needs one (restart-loop limit). */
  coordinatedRestarts: 3,
  /** Schema 16: restarts the engines requested (restartOwner = orchestrator); each engine also keeps its own maxReboots. */
  requestedRestarts: 15,
  /** Warning shown before such a restart. */
  restartWarningSeconds: 120,
  /** How long a needed restart may stay blocked before the deployment finishes and reports it. */
  restartWaitMinutes: 120,
  /** Extra Windows Update runs when it offers more updates after the stage finished (often after a restart). */
  updateRechecks: 1,
  /** Attempts to write the final report before a minimal one is written. */
  finalizeAttempts: 3,
} as const;

export type FileRole = 'entry' | 'orchestrator' | 'engine' | 'configuration' | 'profile' | 'documentation' | 'release';

export interface PackageFile {
  /** Path inside WindowsDeployment/ (forward slashes). */
  path: string;
  content: string;
  role: FileRole;
  description: string;
  /** Path relative to C:\Windows\Setup\Scripts when the file is also embedded in the answer file. */
  embedded: string | null;
}

const crlf = (s: string): string => s.replace(/\r?\n/g, '\r\n');

/** True when the answer file starts the post-installation deployment. */
export function deploymentActive(p: Profile): boolean {
  return p.windowsUpdate.enabled || applicationsActive(p) || driversActive(p) || officeActive(p) || activationActive(p);
}

const ORCHESTRATOR_SCRIPTS: { path: string; source: string; description: string }[] = [
  { path: 'scripts/common/DeploymentCommon.ps1', source: commonSource, description: 'Shared functions: manifest, integrity checks, state and stage snapshots' },
  { path: POWER_SCRIPT, source: powerSource, description: 'Temporary deployment settings: no automatic sleep while the deployment runs (original power plan restored), deployment-only automatic sign-in switched off at the end; crash-safe guard task' },
  { path: 'scripts/bootstrap/Stage-Deployment.ps1', source: stageSource, description: 'Verifies the package and copies it to the protected package folder' },
  { path: INITIALIZE_SCRIPT, source: initializeSource, description: 'First-sign-in entry: stages the package, launches each stage once, registers the monitor' },
  { path: 'scripts/orchestrator/DeploymentOrchestrator.ps1', source: orchestratorSource, description: 'Monitor task (SYSTEM): follows the stages, writes status.json, finishes the deployment' },
  { path: STATUS_SCRIPT, source: showSource, description: 'Progress in a console window (read-only)' },
  { path: RESUME_SCRIPT, source: resumeSource, description: 'Manual recovery: re-check, re-register the monitor, restart a stage on request' },
  { path: 'scripts/finalization/Complete-Deployment.ps1', source: completeSource, description: 'Final report, completion marker and cleanup' },
];

export const POLICY_SCRIPT = 'scripts/finalization/Set-UpdatePolicy.ps1';

/** Phase 4.3: the ongoing Windows Update policy the monitor applies after the initial update stage. */
export function updatePolicyPlan(p: Profile) {
  if (!ongoingPolicyDeferred(p)) return null;
  return {
    mode: p.updates.mode,
    applyAfter: 'windowsUpdate',
    context: 'SYSTEM',
    script: POLICY_SCRIPT,
    key: 'HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows\\WindowsUpdate\\AU',
    values: { NoAutoUpdate: 0, AUOptions: p.updates.mode === 'notifyInstall' ? 3 : 2 },
    result: POLICY_RESULT_FILE,
    finalStatuses: ['Applied', 'AlreadyApplied', 'Unsupported', 'ManagedByOrganization', 'Conflict', 'Failed'],
  };
}

/** The manifest's migration block (Phase 6): counts, the pinned backup and where to put it. */
function migrationManifest(p: Profile) {
  const m = p.migration;
  const count = (d: string) => m.decisions.filter((x) => x.decision === d).length;
  return {
    inventoryId: m.source?.inventoryId ?? null,
    decisions: { restore: count('restore'), manual: count('manual'), optional: count('optional'), exclude: count('exclude') },
    settingsRestore: settingsRestoreActive(p)
      ? {
          backupId: m.backup!.backupId,
          manifestSha256: m.backup!.manifestSha256,
          folderName: m.backup!.folderName,
          expectedLocation: `WindowsDeployment\\backups\\${m.backup!.folderName}`,
          adapters: m.settings.filter((s) => s.enabled && adapterById(s.adapterId)).map((s) => ({ id: s.adapterId, conflict: s.conflict })),
          includedInPackage: false,
        }
      : null,
    result: RESTORATION_FILE,
  };
}

const embeddedDeploymentPath = (path: string) => `Deployment\\${path.replace(/\//g, '\\')}`;

/** True when the package carries the application engine (and so its signed release). */
export const engineReleaseIncluded = (p: Profile): boolean => applicationAssets(p).some((a) => a.name === APP_ENGINE_FILE) && embeddedAppFiles(p).includes(APP_ENGINE_FILE);

/** The signed release files (WindowsDeployment\release\), exactly as signed and committed. */
function releaseFiles(): { name: string; content: string; description: string }[] {
  return [
    { name: RELEASE_MANIFEST_FILE, content: RELEASE_TEXT.manifest, description: `Signed manifest of application engine release ${ENGINE_RELEASE.releaseTag}: version, source commit and the SHA-256 of every engine file` },
    { name: RELEASE_SIGNATURE_FILE, content: RELEASE_TEXT.signature, description: 'Signature of the release manifest (ssh-keygen -Y sign, Ed25519, namespace wdb-engine-release)' },
    { name: ALLOWED_SIGNERS_FILE, content: RELEASE_TEXT.allowedSigners, description: `The WDB release public key (${ENGINE_RELEASE.signer.keyFingerprint}); compare it with the key published with the release` },
    ...(RELEASE_TEXT.revokedKeys.trim() ? [{ name: REVOKED_KEYS_FILE, content: RELEASE_TEXT.revokedKeys, description: 'Release keys revoked when this package was built' }] : []),
  ];
}

/** Engine 1.9.0: the exact engine release a deployment expects (both manifests; checked before the engine starts). */
export function engineReleasePin() {
  const m = ENGINE_RELEASE;
  const links = releaseLinks(m);
  return {
    component: m.component,
    version: m.version,
    releaseTag: m.releaseTag,
    sourceRepository: m.sourceRepository,
    sourceCommit: m.sourceCommit,
    sourceUrl: links.source,
    releaseUrl: links.release,
    configSchemaVersion: m.configSchemaVersion,
    principal: RELEASE_PRINCIPAL,
    namespace: RELEASE_NAMESPACE,
    keyFingerprint: m.signer.keyFingerprint,
    manifestSha256: sha256(utf8(RELEASE_TEXT.manifest)),
    files: {
      manifest: `${RELEASE_DIR}/${RELEASE_MANIFEST_FILE}`,
      signature: `${RELEASE_DIR}/${RELEASE_SIGNATURE_FILE}`,
      allowedSigners: `${RELEASE_DIR}/${ALLOWED_SIGNERS_FILE}`,
      revokedKeys: RELEASE_TEXT.revokedKeys.trim() ? `${RELEASE_DIR}/${REVOKED_KEYS_FILE}` : '',
    },
    /** The engine never starts without a good signature and matching files (no bypass). */
    required: true,
  };
}

/** Every file of the WindowsDeployment folder except the manifest itself. */
export function packageFiles(p: Profile): PackageFile[] {
  const files: PackageFile[] = [
    { path: 'README.txt', content: crlf(readme(p)), role: 'documentation', description: 'What the package is and how to use it', embedded: null },
    { path: 'setup.cmd', content: crlf(SETUP_CMD), role: 'entry', description: 'Manual entry point (run as administrator): starts setup.ps1', embedded: null },
    { path: 'setup.ps1', content: crlf(setupSource), role: 'entry', description: 'Verifies the package and starts the deployment on an installed Windows', embedded: null },
    ...ORCHESTRATOR_SCRIPTS.map((s) => ({ path: s.path, content: crlf(s.source), role: 'orchestrator' as const, description: s.description, embedded: embeddedDeploymentPath(s.path) })),
  ];
  if (updatePolicyPlan(p)) {
    files.push({ path: POLICY_SCRIPT, content: crlf(policySource), role: 'orchestrator', description: 'Applies the ongoing Windows Update policy once the initial update stage is final', embedded: embeddedDeploymentPath(POLICY_SCRIPT) });
  }
  if (displayActive(p, deploymentActive(p))) {
    files.push({ path: DISPLAY_SCRIPT, content: crlf(displaySource), role: 'orchestrator', description: 'Display scaling after the graphics drivers: native resolution and size per display, custom scaling for the deployment user when the values agree (finalization)', embedded: embeddedDeploymentPath(DISPLAY_SCRIPT) });
  }
  if (experienceActive(p, deploymentActive(p))) {
    files.push({ path: EXPERIENCE_SCRIPT, content: crlf(experienceSource), role: 'orchestrator', description: 'Start menu, printers and Windows features: one-time Start pins and their targets, the All apps view on the redesigned Start menu, recent-activity preferences re-checked, Microsoft Print to PDF, XPS Document Writer, OneNote print queues, printing components and optional features (changed at the first sign-in, verified at the end), the system drive label', embedded: embeddedDeploymentPath(EXPERIENCE_SCRIPT) });
  }
  // Schema 15: read-only Start menu and startup inventories at the end of every deployment (evidence for the future organizer).
  if (deploymentActive(p)) {
    files.push({ path: INVENTORY_SCRIPT, content: crlf(inventorySource), role: 'orchestrator', description: 'Read-only Start menu and startup inventories (proposals only; nothing is changed); also runs by hand on any computer', embedded: embeddedDeploymentPath(INVENTORY_SCRIPT) });
  }
  // Schema 17: the Start Menu Organizer, its rules, the generated configuration and the maintenance launcher.
  if (deploymentActive(p) && organizerActive(p)) {
    const what: Record<string, [FileRole, string]> = {
      [ORGANIZER_SCRIPT]: ['orchestrator', 'Start Menu Organizer: removes unnecessary Start menu shortcuts, flattens redundant folders, optionally organizes into folders; preview, backup and restore (installed applications are never removed)'],
      [ORGANIZER_RULES]: ['configuration', 'Start Menu Organizer rules: uninstaller, documentation and website patterns, collections, naming, protected entries'],
      [ORGANIZER_CONFIG]: ['configuration', 'Start Menu Organizer settings of this deployment and the catalog identities used for categories'],
      [ORGANIZER_LAUNCHER]: ['entry', 'Start Menu Organizer maintenance tool: preview, apply, restore, report (desktop shortcut "WDB Start Menu Organizer")'],
    };
    for (const a of organizerAssets(p)) {
      const path = `scripts/${ORGANIZER_PACKAGE_DIR}/${a.name}`;
      files.push({ path, content: crlf(a.content), role: what[a.name]![0], description: what[a.name]![1], embedded: embeddedDeploymentPath(path) });
    }
  }
  // Schema 18: Startup Application Cleanup, its rules, the generated configuration and the maintenance launcher.
  if (deploymentActive(p) && startupCleanupActive(p)) {
    const what: Record<string, [FileRole, string]> = {
      [STARTUP_SCRIPT]: ['orchestrator', 'Startup Application Cleanup: disables ordinary applications at Windows startup the way Task Manager does (never deletes); preview, backup and restore'],
      [STARTUP_RULES]: ['configuration', 'Startup cleanup rules: essential entries kept (Windows Security, active antivirus, hardware helpers, accessibility, updaters), ordinary applications disabled'],
      [STARTUP_CONFIG]: ['configuration', 'Startup cleanup settings of this deployment (exceptions) and the catalog identities'],
      [STARTUP_LAUNCHER]: ['entry', 'Startup Apps Cleanup maintenance tool: preview, apply, undo, report (desktop shortcut "WDB Startup Apps Cleanup")'],
    };
    for (const a of startupAssets(p)) {
      const path = `scripts/${STARTUP_PACKAGE_DIR}/${a.name}`;
      files.push({ path, content: crlf(a.content), role: what[a.name]![0], description: what[a.name]![1], embedded: embeddedDeploymentPath(path) });
    }
  }
  if (monitorActive(p)) {
    files.push({ path: STATUS_SERVER_SCRIPT, content: crlf(statusServerSource), role: 'orchestrator', description: 'Read-only deployment monitor (HTTP status page, access token; SYSTEM task while the deployment runs)', embedded: embeddedDeploymentPath(STATUS_SERVER_SCRIPT) });
  }
  if (recoveryToolIncluded(p)) {
    files.push({ path: RECOVERY_SCRIPT, content: crlf(recoverySource), role: 'orchestrator', description: 'Technician recovery: status, retry failed applications, resume, pending actions, diagnostics ZIP', embedded: embeddedDeploymentPath(RECOVERY_SCRIPT) });
  }
  for (const a of updateEngineAssets(p)) {
    files.push({
      path: `scripts/windows-update/${a.name}`,
      content: a.content,
      role: a.name.endsWith('.json') ? 'configuration' : a.name.endsWith('.txt') ? 'documentation' : 'engine',
      description: a.description,
      embedded: EMBEDDED_UPDATE_FILES.includes(a.name) ? `WindowsUpdate\\${a.name}` : null,
    });
  }
  // Phase 8: the driver engine (the README and result schema ship in the package only).
  for (const a of driverAssets(p)) {
    files.push({
      path: `scripts/drivers/${a.name}`,
      content: a.content,
      role: a.name.endsWith('.json') ? 'configuration' : a.name.endsWith('.txt') ? 'documentation' : 'engine',
      description: a.description,
      embedded: EMBEDDED_DRIVER_FILES.includes(a.name) ? `Drivers\\${a.name}` : null,
    });
  }
  // Phase 9: the health engine, its plan and its report template (the README and schema ship in the package only).
  for (const a of healthAssets(p)) {
    const path = `${HEALTH_DIR}/${a.name}`;
    files.push({
      path,
      content: a.content,
      role: a.name.endsWith('.ps1') ? 'engine' : a.name.endsWith('.json') ? 'configuration' : 'documentation',
      description: a.description,
      embedded: EMBEDDED_HEALTH_FILES.includes(a.name) ? embeddedDeploymentPath(path) : null,
    });
  }
  for (const a of applicationAssets(p)) {
    if (a.name === APP_PROFILE_FILE) continue;
    files.push({
      path: `scripts/applications/${a.name}`,
      content: a.content,
      role: a.name.endsWith('.json') ? 'configuration' : a.name.endsWith('.ps1') ? 'engine' : 'documentation',
      description: a.description,
      embedded: embeddedAppFiles(p).includes(a.name) ? `Applications\\${a.name}` : null,
    });
  }
  // Schema 15: the security software installed last (configuration only: the engine files are the
  // verified ones of scripts/applications, copied next to it when the stage is registered).
  for (const a of securityAssets(p)) {
    const path = `${SECURITY_DIR}/${a.name}`;
    files.push({ path, content: a.content, role: 'configuration', description: a.description, embedded: embeddedDeploymentPath(path) });
  }
  // Engine 1.9.0: the signed application engine release, checked before the engine starts. The text
  // is shipped exactly as signed (no line-end conversion) and embedded so the check needs no USB drive.
  if (engineReleaseIncluded(p)) {
    for (const r of releaseFiles()) files.push({ path: `${RELEASE_DIR}/${r.name}`, content: r.content, role: 'release', description: r.description, embedded: embeddedDeploymentPath(`${RELEASE_DIR}/${r.name}`) });
    files.push({ path: `${RELEASE_DIR}/VERIFY.txt`, content: crlf(verifyText(ENGINE_RELEASE, releaseLinks(), 'package')), role: 'documentation', description: 'How to verify the application engine independently, with the public key published with the release', embedded: null });
  }
  // Schema 9: the optional Office LTSC stage (README in the package only) and the activation stage.
  for (const a of officeAssets(p)) {
    const path = `scripts/office/${a.name}`;
    files.push({
      path,
      content: a.content,
      role: a.name.endsWith('.json') || a.name.endsWith('.xml') ? 'configuration' : a.name.endsWith('.txt') ? 'documentation' : 'engine',
      description: a.description,
      embedded: embeddedOfficeFile(a.name) ? embeddedDeploymentPath(path) : null,
    });
  }
  for (const f of activationFiles(p)) files.push({ path: f.path, content: f.content, role: 'orchestrator', description: f.description, embedded: embeddedDeploymentPath(f.path) });
  const orch = orchestrationAsset(p);
  files.push({ path: 'config/orchestration.json', content: orch.content, role: 'configuration', description: orch.description, embedded: embeddedDeploymentPath('config/orchestration.json') });
  files.push({ path: 'profiles/windows-settings.json', content: crlf(exportProfile(p)), role: 'profile', description: 'This configuration as a builder profile (passwords removed); re-import it in the website', embedded: null });
  const appProfile = applicationAssets(p).find((a) => a.name === APP_PROFILE_FILE);
  if (appProfile) files.push({ path: 'profiles/applications.json', content: appProfile.content, role: 'profile', description: "The effective application selection in the builder's profile format", embedded: null });
  files.push({ path: 'docs/INSTALLATION.txt', content: crlf(installation(p)), role: 'documentation', description: 'Preparing the USB drive and installing', embedded: null });
  // Schema 12: how to open the monitor from another computer (no address or token in it: both are
  // shown on the installed computer only).
  // Schema 19: the BitLocker-without-TPM guidance (recovery options; never any key) when that policy is chosen.
  if (p.setup.bitLockerWithoutTpm) files.push({ path: 'docs/BITLOCKER-WITHOUT-TPM.md', content: crlf(bitLockerGuide), role: 'documentation', description: 'BitLocker without a TPM: what was configured, how to encrypt later, recovery options', embedded: null });
  if (monitorActive(p) && p.monitoring.lanAccess) files.push({ path: 'docs/REMOTE-MONITOR.html', content: crlf(remoteMonitorGuide(p)), role: 'documentation', description: 'Opening the read-only deployment monitor from another computer on the local network', embedded: null });
  return files;
}

/** Bytes as written to the ZIP: UTF-8; .ps1 with a BOM so Windows PowerShell 5.1 reads them as UTF-8. */
export function encodeFile(path: string, content: string): Uint8Array {
  const body = utf8(content);
  if (!path.endsWith('.ps1')) return body;
  const out = new Uint8Array(body.length + 3);
  out.set([0xef, 0xbb, 0xbf]);
  out.set(body, 3);
  return out;
}

/** Text hash: what the answer-file extraction writes (LF, trimmed) as UTF-8. See Get-WddTextHash. */
export function textHash(content: string): string {
  return sha256(utf8(content.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n').trim()));
}

/** .ps1/.xml are extracted as UTF-8; other files in the system code page, exact only for ASCII. */
function textHashFor(path: string, content: string): string | null {
  // eslint-disable-next-line no-control-regex
  return /\.(ps1|xml)$/i.test(path) || /^[\x00-\x7f]*$/.test(content) ? textHash(content) : null;
}

/** JSON with every non-ASCII character escaped, so the code page used on extraction cannot matter. */
const asciiJson = (v: unknown) => crlf(JSON.stringify(v, null, 2).replace(/[\u007f-\uffff]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`) + '\n');

export function deadlineHours(p: Profile): number {
  const wu = p.windowsUpdate.enabled ? p.windowsUpdate.maxRuntimeHours : 0;
  const apps = applicationsActive(p) ? p.applications.waitForUpdatesHours + p.applications.maxRuntimeHours : 0;
  // Phase 8: the driver stage adds its own resolution time after Windows Update.
  const drivers = driversActive(p) ? driverTiming(p).maxRuntimeHours - driverTiming(p).waitForUpdatesHours : 0;
  // Schema 9: Office after the applications: two installer runs of at most 4 hours, plus waiting for the network.
  const office = officeActive(p) ? 2 * 4 + 6 : 0;
  return wu + apps + drivers + office + ORCHESTRATOR_LIMITS.graceHours;
}

export function buildManifest(p: Profile) {
  const files = packageFiles(p);
  const entries = files.map((f) => {
    const bytes = encodeFile(f.path, f.content);
    return { path: f.path, role: f.role, size: bytes.length, sha256: sha256(bytes), textSha256: textHashFor(f.path, f.content), embedded: f.embedded };
  });
  // Identity of the deployment = what runs on the computer (the embedded files), so documentation
  // and profile exports in the ZIP cannot change the answer file.
  const packageId = sha256(utf8(entries.filter((e) => e.embedded).map((e) => `${e.path}:${e.textSha256 ?? e.sha256}`).sort().join('\n'))).slice(0, 16);
  const id = resolveIdentity(p.accounts);
  const sel = resolveSelection(p.applications.selection);
  const apps = applicationsActive(p);
  const wu = p.windowsUpdate;
  const a = p.applications;
  const drv = driversActive(p);
  const manifest = {
    format: MANIFEST_FORMAT,
    manifestVersion: 1,
    packageVersion: DEPLOYMENT_VERSION,
    packageId,
    /** package: the ZIP's manifest (every file); answerFile: the copy embedded in the answer file (embedded files only). */
    scope: 'package' as 'package' | 'answerFile',
    generator: { name: 'Windows Deployment Builder', orchestrator: DEPLOYMENT_VERSION, windowsUpdateEngine: ENGINE_VERSION, applicationEngine: APP_ENGINE_VERSION, ...(drv ? { driverEngine: DRIVER_ENGINE_VERSION } : {}), ...(healthActive(p) ? { healthEngine: HEALTH_ENGINE_VERSION } : {}), ...(officeActive(p) ? { officeEngine: OFFICE_ENGINE_VERSION } : {}) },
    /** Engine 1.9.0: the signed application engine release this deployment runs (verified before it starts). */
    ...(engineReleaseIncluded(p) ? { engineRelease: engineReleasePin() } : {}),
    dataRoot: DATA_ROOT,
    packageFolder: PACKAGE_DIR,
    /** Orchestrator 1.2.0: the progress window at sign-in and the read-only deployment monitor. */
    progress: { task: `${PROGRESS_TASK.path}${PROGRESS_TASK.name}`, refreshSeconds: PROGRESS_REFRESH_SECONDS, opensAtSignIn: deploymentActive(p) },
    monitor: monitorActive(p)
      ? {
          enabled: true,
          port: p.monitoring.port,
          lanAccess: p.monitoring.lanAccess,
          refreshSeconds: PROGRESS_REFRESH_SECONDS,
          finalReportHours: MONITOR_FINAL_REPORT_HOURS,
          script: STATUS_SERVER_SCRIPT,
          task: `${STATUS_SERVER_TASK.path}${STATUS_SERVER_TASK.name}`,
          readOnly: true,
          firewall: p.monitoring.lanAccess ? { profile: 'Private', remoteAddress: 'LocalSubnet', protocol: 'TCP' } : null,
        }
      : { enabled: false },
    answerFile: {
      fileName: p.output.answerFileName,
      location: 'Root of the Windows installation USB drive',
      foundAutomatically: p.output.answerFileName === 'autounattend.xml',
      containsSecrets: hasSecrets(p),
      startsDeployment: deploymentActive(p),
    },
    windows: {
      edition: p.setup.editionMode === 'genericKey' ? `Windows 11 ${lookup.edition(p.setup.editionId)?.DisplayName ?? p.setup.editionId}` : p.setup.editionMode,
      editionMode: p.setup.editionMode,
      computerName: id.computerName ?? null,
      // Schema 13: shown by the deployment monitor (only when chosen, so older manifests keep their shape).
      ...(p.accounts.deviceType !== 'unspecified' ? { deviceType: p.accounts.deviceType, touchscreen: p.accounts.touchscreen } : {}),
      architectures: p.setup.processorArchitectures,
      diskSelection: 'interactive',
    },
    stages: [
      {
        id: 'staging',
        order: 0,
        name: 'Verify and stage the package',
        enabled: deploymentActive(p),
        implemented: true,
        context: 'user',
        when: 'Last FirstLogon command (or setup.cmd)',
        launcher: INITIALIZE_SCRIPT,
        requiresInternet: false,
      },
      {
        id: 'windowsUpdate',
        order: 1,
        name: 'Windows Update',
        enabled: wu.enabled,
        implemented: true,
        context: 'SYSTEM',
        launcher: 'scripts/windows-update/Install-UpdateEngine.ps1',
        task: { path: TASK_PATH, name: TASK_NAME },
        result: 'Updates\\result.json',
        status: 'Updates\\status.json',
        marker: 'state\\windows-update.done',
        finalStatuses: ['Succeeded', 'CompletedWithFailures', 'Failed', 'Offline'],
        waitsFor: [],
        requiresInternet: true,
      },
      {
        id: 'applications',
        order: 2,
        name: 'Applications (WinGet)',
        enabled: apps,
        implemented: true,
        context: 'user',
        launcher: 'scripts/applications/Install-ApplicationEngine.ps1',
        task: { path: TASK_PATH, name: APP_TASK_NAME },
        result: 'Applications\\result.json',
        status: 'Applications\\status.json',
        marker: 'state\\applications.done',
        finalStatuses: ['Succeeded', 'CompletedWithFollowUp', 'CompletedWithFailures', 'Failed', 'Offline'],
        waitsFor: wu.enabled ? ['windowsUpdate'] : [],
        coordination: a.coordination,
        requiresInternet: true,
      },
      drv
        ? {
            id: DRIVER_STAGE.id,
            order: 3,
            name: 'Hardware & drivers',
            enabled: true,
            implemented: true,
            context: 'SYSTEM',
            launcher: 'scripts/drivers/Install-DriverEngine.ps1',
            task: { path: TASK_PATH, name: DRIVER_TASK_NAME },
            result: 'Drivers\\result.json',
            status: 'Drivers\\status.json',
            marker: 'state\\drivers.done',
            report: 'reports\\drivers.json',
            finalStatuses: [...DRIVER_FINAL_STATUSES],
            waitsFor: wu.enabled && p.drivers.useWindowsUpdate ? ['windowsUpdate'] : [],
            note: 'Inspects the hardware at the first start, waits for Windows Update, then installs verified drivers only where one is missing or not working. The application stage starts after it.',
            requiresInternet: false,
          }
        : {
            id: DRIVER_STAGE.id,
            order: 3,
            name: 'Hardware & drivers',
            enabled: false,
            implemented: true,
            status: 'NotPartOfDeployment',
            context: 'SYSTEM',
            waitsFor: ['windowsUpdate'],
            note: 'Hardware-aware driver provisioning is off for this deployment. Nothing installs or changes drivers.',
            requiresInternet: false,
          },
      ...(officeActive(p) ? [officeStage(p)] : []),
      ...(securityActive(p) ? [securityStage(p)] : []),
      {
        id: 'finalization',
        order: (officeActive(p) ? 5 : 4) + (securityActive(p) ? 1 : 0),
        name: 'Report and cleanup',
        enabled: deploymentActive(p),
        implemented: true,
        context: 'SYSTEM',
        launcher: 'scripts/finalization/Complete-Deployment.ps1',
        requiresInternet: false,
      },
    ],
    applications: {
      enabled: apps,
      selectedProfiles: a.selection.selectedProfiles.map((pid) => allProfiles(a.selection).find((x) => x.id === pid)?.name ?? pid),
      // Phase 4.2 fields only when the stage runs, so a deployment without applications keeps the Phase 4 manifest (and answer file).
      ...(apps ? { deviceProfiles: sel.deviceProfiles.map((pid) => allProfiles(a.selection).find((x) => x.id === pid)?.name ?? pid), devices: effectiveDevices(a.selection) } : {}),
      packages: sel.packages.map((x) => ({
        displayName: x.displayName,
        packageIdentifier: x.ref.packageIdentifier,
        source: x.ref.source,
        method: x.method,
        version: x.ref.version,
        scope: x.ref.scope,
        resolution: x.resolution,
        origins: x.origins,
        requiresAttention: x.resolution === 'unresolved' || x.resolution === 'manual' || x.interaction === 'required',
      })),
      removedFromProfiles: sel.removed.map((x) => x.key),
      additionalSoftware: p.additionalSoftware.items.map((i) => ({ name: i.name, execution: i.execution })),
    },
    // Schema 9: only when Office or activation is part of the deployment, so other manifests keep their shape.
    ...(officeActive(p) ? { office: officeManifest(p) } : {}),
    ...(activationActive(p) ? { activation: activationPlan(p) } : {}),
    // Phase 6: only when the deployment migrates applications or restores settings.
    ...(migrationActive(p) ? { migration: migrationManifest(p) } : {}),
    // Schema 13: only when the deployment optimizes display scaling, so other manifests keep their shape.
    ...(displayActive(p, deploymentActive(p)) ? { display: displayManifest(p) } : {}),
    // Schema 14: only when the deployment finishes Start menu or printer settings.
    ...(experienceActive(p, deploymentActive(p)) ? { experience: experienceManifest(p) } : {}),
    // Phase 4.3: only when the policy is deferred, so other manifests keep their Phase 4 shape.
    ...(updatePolicyPlan(p) ? { updatePolicy: updatePolicyPlan(p) } : {}),
    /**
     * Schema 12: settings that are in effect only while the deployment runs and are undone at its end
     * (DeploymentPower.ps1). preventSleep: a temporary copy of the active power plan without idle
     * sleep or hibernation; the original plan is made active again. autoLogon: the deployment-only
     * automatic sign-in (Windows Setup's counted AutoLogon) is switched off. Absent in older
     * manifests, which the orchestrator treats as both off.
     */
    // Schema 16: the Windows Update lifecycle and the files the orchestrator and the engines share
    // (docs/post-deployment-5/contracts.md). Only for packages with Windows Update automation.
    ...(p.windowsUpdate.enabled
      ? {
          updateLifecycle: {
            lifecycle: p.windowsUpdate.lifecycle,
            recheckIntervalHours: p.windowsUpdate.recheckIntervalHours,
            readyMarker: 'state\\windows-update.ready.json',
            finalizeSignal: 'state\\finalize-requested.json',
            restartRequests: 'state\\restart-requests',
            applications: p.applications.coordination,
          },
        }
      : {}),
    // Schema 16: a primary antivirus selected as a manual follow-up (Bitdefender Antivirus Free cannot be
    // installed unattended): named in the security result instead of "nothing selected".
    ...(applicationsActive(p) && manualItems(resolveSelection(p.applications.selection)).some((x) => x.catalog?.conflictGroup === 'realtime-antivirus')
      ? { securityManual: manualItems(resolveSelection(p.applications.selection)).filter((x) => x.catalog?.conflictGroup === 'realtime-antivirus').map((x) => x.displayName) }
      : {}),
    // Schema 19: the BitLocker startup policy (only when chosen, so other manifests keep their shape). A policy
    // only: WDB never encrypts, never adds protectors and never records recovery passwords.
    ...(p.setup.bitLockerWithoutTpm
      ? { driveEncryption: { allowWithoutTpm: true, policyKey: 'HKLM\\SOFTWARE\\Policies\\Microsoft\\FVE', encryptsDrive: false, guidance: 'docs\\BITLOCKER-WITHOUT-TPM.md' } }
      : {}),
    // Schema 17: only when the organizer is on, so other manifests keep their shape.
    ...(deploymentActive(p) && organizerActive(p)
      ? {
          startMenu: {
            enabled: true,
            version: ORGANIZER_VERSION,
            mode: organizerConfig(p).mode,
            script: `scripts/${ORGANIZER_PACKAGE_DIR}/${ORGANIZER_SCRIPT}`,
            rules: `scripts/${ORGANIZER_PACKAGE_DIR}/${ORGANIZER_RULES}`,
            config: `scripts/${ORGANIZER_PACKAGE_DIR}/${ORGANIZER_CONFIG}`,
            launcher: `scripts/${ORGANIZER_PACKAGE_DIR}/${ORGANIZER_LAUNCHER}`,
            backupRoot: ORGANIZER_BACKUP_ROOT,
            reports: ORGANIZER_REPORT_DIR,
            shortcut: ORGANIZER_SHORTCUT,
            runsAt: 'end of the deployment: after Windows Update, the applications, Office and the Windows settings; before third-party security software',
            neverTouches: ['installed applications and their files', 'uninstallers and manuals in installation folders', 'the Startup folder and startup registrations', 'Start pins', 'Store (MSIX) apps', 'anything outside the Start menu folders'],
          },
        }
      : {}),
    // Schema 18: only when startup cleanup is on.
    ...(deploymentActive(p) && startupCleanupActive(p)
      ? {
          startupCleanup: {
            enabled: true,
            version: STARTUP_VERSION,
            script: `scripts/${STARTUP_PACKAGE_DIR}/${STARTUP_SCRIPT}`,
            rules: `scripts/${STARTUP_PACKAGE_DIR}/${STARTUP_RULES}`,
            config: `scripts/${STARTUP_PACKAGE_DIR}/${STARTUP_CONFIG}`,
            launcher: `scripts/${STARTUP_PACKAGE_DIR}/${STARTUP_LAUNCHER}`,
            backupRoot: STARTUP_BACKUP_ROOT,
            reports: STARTUP_REPORT_DIR,
            shortcut: STARTUP_SHORTCUT,
            runsAt: 'end of the deployment, after the Start Menu Organizer; before the primary report and third-party security software; automatic (no preview or confirmation)',
            neverTouches: ['Windows services and drivers', 'Windows (\\Microsoft\\) scheduled tasks and updater tasks', 'Windows Security and the active antivirus', 'accessibility components', 'application files (entries are disabled, never deleted)'],
          },
        }
      : {}),
    temporaryOverrides: {
      preventSleep: p.system.preventSleepDuringDeployment && deploymentActive(p),
      autoLogon: p.accounts.accountMode === 'unattendedLocal' && p.accounts.autoLogon === 'deploymentOnly' ? { deploymentOnly: true } : null,
      /** SYSTEM task (startup and hourly) that undoes them after a crash or an abandoned deployment. */
      guardTask: `${POWER_GUARD_TASK.path}${POWER_GUARD_TASK.name}`,
    },
    // Phase 5: resilience and technician recovery.
    recovery: {
      tool: recoveryToolIncluded(p) ? RECOVERY_SCRIPT : null,
      shortcut: recoveryToolIncluded(p) ? 'Deployment recovery (public desktop)' : null,
      automaticRetry: a.recovery.automaticRetry,
      maxAttemptsPerPackage: a.recovery.automaticRetry ? a.maxAttemptsPerPackage : 1,
      continueAfterFailure: a.recovery.continueAfterFailure,
      retryTiming: RETRY_TIMING,
      neverRetriedAutomatically: ['Permanent', 'Integrity', 'Policy', 'User', 'Manual'],
      stateSchemas: STATE_SCHEMAS,
      outcomeCodes: OUTCOME_CODES,
      actions: recoveryToolIncluded(p) ? ['Status', 'PendingActions', 'RetryFailed', 'Retry', 'Resume', 'ExportDiagnostics', ...(activationActive(p) ? ['Activate', 'CheckActivation'] : [])] : [],
    },
    restartPolicy: {
      windowsUpdate: { maxReboots: wu.maxReboots, rebootWarningSeconds: wu.rebootWarningSeconds },
      applications: { restartPolicy: a.restartPolicy, maxReboots: a.maxReboots, rebootWarningSeconds: a.rebootWarningSeconds },
      ...(drv ? { drivers: { maxReboots: p.drivers.maxReboots, rebootWarningSeconds: wu.rebootWarningSeconds } } : {}),
    },
    failureHandling: {
      windowsUpdate: { maxAttemptsPerUpdate: wu.maxAttemptsPerUpdate, maxRuntimeHours: wu.maxRuntimeHours, networkWaitMinutes: wu.networkWaitMinutes, drivers: resolveDrivers(p) },
      applications: {
        maxAttemptsPerPackage: a.maxAttemptsPerPackage,
        packageTimeoutMinutes: a.packageTimeoutMinutes,
        maxRuntimeHours: a.maxRuntimeHours,
        waitForUpdatesHours: a.waitForUpdatesHours,
        networkWaitMinutes: a.networkWaitMinutes,
      },
      ...(drv ? { drivers: { ...driverTiming(p), maxAttemptsPerOperation: 2, maxReboots: p.drivers.maxReboots } } : {}),
      orchestrator: { ...ORCHESTRATOR_LIMITS, deadlineHours: deadlineHours(p), ...(p.windowsUpdate.enabled && p.windowsUpdate.lifecycle === 'untilFinalization' ? { restartOwner: 'orchestrator' } : {}) },
    },
    drivers: drv
      ? {
          implemented: true,
          enabled: true,
          policy: {
            useWindowsUpdate: p.drivers.useWindowsUpdate,
            windowsUpdateDrivers: resolveDrivers(p),
            resolveMissing: p.drivers.resolveMissing,
            offlinePackages: p.drivers.includeOfflinePackages,
            optionalReplacements: p.drivers.optionalReplacements,
            reportUnresolved: p.drivers.reportUnresolved,
            networkBootstrap: p.drivers.networkBootstrap,
          },
          offlineBundle:
            p.drivers.bundle && p.drivers.includeOfflinePackages
              ? { bundleId: p.drivers.bundle.bundleId, folderName: p.drivers.bundle.folderName, manifestSha256: p.drivers.bundle.manifestSha256, expectedLocation: `WindowsDeployment\\drivers\\${p.drivers.bundle.folderName}`, packages: p.drivers.bundle.packages.length, setupCritical: p.drivers.bundle.packages.filter((x) => x.setupCritical).map((x) => x.id), includedInPackage: false }
              : null,
          verifiedPackages: p.drivers.verifiedPackages.map((v) => ({ id: v.id, name: v.name, vendor: v.vendor, sha256: v.sha256 })),
          report: DRIVER_STAGE.reportFile,
          neverAutomated: ['BIOS and firmware updates', 'vendor EXE installers', 'removing or rolling back drivers', 'replacing a working driver without approval'],
        }
      : { implemented: true, enabled: false, note: 'Hardware-aware driver provisioning is off for this deployment; nothing installs or changes drivers.' },
    // Phase 9: only when the deployment verifies itself, so other manifests keep their Phase 8 shape.
    ...(healthActive(p)
      ? {
          verification: {
            enabled: true,
            tool: `${HEALTH_DIR}/DeploymentHealth.ps1`,
            runsAt: 'end of the deployment (monitor, SYSTEM), again after a pending restart, and on demand',
            readOnly: true,
            reports: { directory: HEALTH_REPORT_DIR, json: HEALTH_REPORT_FILE, technician: p.health.technicianReport, customer: p.health.customerReport, history: true },
            shortcut: HEALTH_SHORTCUT,
            states: ['Ready', 'ReadyWithWarnings', 'NeedsAttention', 'Incomplete', 'Unverifiable', 'Failed'],
          },
        }
      : {}),
    customScripts: { managedBy: 'answer file', ...Object.fromEntries(PHASES.map((ph) => [ph.phase, p.scripts[ph.phase].filter(isEffective).length])) },
    paths: { package: PACKAGE_ROOT, state: DEPLOYMENT_STATE, status: DEPLOYMENT_STATUS, marker: DEPLOYMENT_MARKER, report: DEPLOYMENT_REPORT, monitorTask: `${MONITOR_TASK.path}${MONITOR_TASK.name}`, recoveryTool: recoveryToolIncluded(p) ? RECOVERY_TOOL : null, ...(healthActive(p) ? { healthTool: HEALTH_TOOL, healthReport: HEALTH_REPORT_FILE } : {}) },
    files: entries,
  };
  const runtime = { ...manifest, scope: 'answerFile' as const, files: entries.filter((e) => e.embedded) };
  return { manifest, json: asciiJson(manifest), runtimeJson: asciiJson(runtime), files };
}

export type DeploymentManifest = ReturnType<typeof buildManifest>['manifest'];

/**
 * Schema 15: third-party real-time security software, installed last by a second run of the signed
 * application engine (scripts/security holds only its configuration). Initialize-Deployment
 * registers its task disabled; the deployment monitor enables and starts it once every other stage
 * is final, no restart is pending and the Windows settings of the end of the deployment are done.
 */
function securityStage(p: Profile) {
  const names = securityPackages(resolveSelection(p.applications.selection)).map((x) => x.displayName);
  return {
    id: 'security',
    order: officeActive(p) ? 5 : 4,
    name: 'Security software (installed last)',
    enabled: true,
    implemented: true,
    context: 'user',
    launcher: `${SECURITY_DIR}/Install-ApplicationEngine.ps1`,
    engineFrom: 'scripts/applications',
    task: { path: TASK_PATH, name: SECURITY_TASK_NAME },
    result: SECURITY_RESULT,
    status: SECURITY_STATUS,
    marker: SECURITY_MARKER,
    finalStatuses: ['Succeeded', 'CompletedWithFollowUp', 'CompletedWithFailures', 'Failed', 'Offline'],
    waitsFor: ['windowsUpdate', 'applications', ...(p.drivers.enabled ? ['drivers'] : []), ...(officeActive(p) ? ['office'] : [])].filter((id) => id !== 'windowsUpdate' || p.windowsUpdate.enabled),
    releasedBy: 'monitor',
    packages: names,
    note: `Installs ${names.join(', ')} after Windows Update, the applications${officeActive(p) ? ', Office' : ''} and the Windows settings, so a real-time scanner cannot interfere with them. Microsoft Defender stays on until the product registers itself with Windows Security; no exclusion is added and no protection is turned off.`,
    requiresInternet: true,
  };
}

/** Schema 9: the Office LTSC stage, after the applications (and Windows Update). */
function officeStage(p: Profile) {
  const waits = [...(p.windowsUpdate.enabled ? ['windowsUpdate'] : []), ...(applicationsActive(p) ? ['applications'] : [])];
  return {
    id: OFFICE_STAGE.id,
    order: 4,
    name: `Microsoft Office (${officeProduct(p)!.displayName})`,
    enabled: true,
    implemented: true,
    context: 'SYSTEM',
    launcher: `scripts/office/${OFFICE_INSTALLER_FILE}`,
    task: { path: TASK_PATH, name: OFFICE_TASK_NAME },
    result: OFFICE_STAGE.resultFile,
    status: OFFICE_STAGE.statusFile,
    marker: OFFICE_STAGE.marker,
    finalStatuses: [...OFFICE_FINAL_STATUSES],
    waitsFor: waits,
    note: 'Installs the selected Office LTSC edition with the Office Deployment Tool after Windows Update and the applications, then verifies it. It never activates Office and never removes another Office unless that was chosen.',
    requiresInternet: true,
  };
}

/** Schema 9: what is installed, from which pinned sources; never a key (the 2021 XML holds only Microsoft's public KMS client key). */
function officeManifest(p: Profile) {
  const info = officeProduct(p)!;
  const cfg = officeConfiguration(info, officeExcludedApps(p));
  return {
    enabled: true,
    product: info.id,
    version: info.version,
    edition: info.edition,
    displayName: info.displayName,
    productId: info.productId,
    channel: info.channel,
    currentLtsc: !OFFICE_CATALOG[info.id].legacy,
    removeMsiOffice: p.office.removeMsiOffice,
    ...(p.office.excludeOneNote ? { excludedApps: officeExcludedApps(p) } : {}),
    activates: false,
    source: {
      repository: OFFICE_REPOSITORY,
      installer: { branch: OFFICE_SOURCES[2024].branch, commit: OFFICE_SOURCES[2024].commit, path: 'Install_Office.ps1' },
      configuration: { branch: OFFICE_SOURCES[info.version].branch, commit: OFFICE_SOURCES[info.version].commit, path: cfg.upstreamPath, shippedAs: cfg.name, adaptedByWdb: !cfg.unchanged },
    },
    result: OFFICE_STAGE.resultFile,
  };
}

/**
 * Embeds the orchestrator and the manifest, and makes Initialize-Deployment.ps1 the last
 * FirstLogon command (it replaces the two engine installer commands of Phases 2 and 3).
 * Runs after the engine modifiers, which embed their own files.
 */
export function modify(ctx: GenContext): void {
  if (!deploymentActive(ctx.profile)) return;
  const { runtimeJson, files } = buildManifest(ctx.profile);
  let initialize = '';
  for (const f of files) {
    if (!f.embedded?.startsWith('Deployment\\')) continue;
    const path = ctx.embedFile(`${SETUP_SCRIPTS_DIR}\\${f.embedded}`, f.content);
    if (f.path === INITIALIZE_SCRIPT) initialize = path;
  }
  ctx.embedFile(`${DEPLOY_STAGING_DIR}\\${MANIFEST_FILE}`, runtimeJson);
  ctx.appendCommand('firstLogon', ctx.cmd.powerShellFile(initialize));
}

export interface DeploymentPackage {
  fileName: string;
  zip: Uint8Array;
  manifest: DeploymentManifest & { media: ReturnType<typeof mediaBlock> };
  entries: { path: string; size: number; role: FileRole | 'answer-file' | 'manifest'; description: string }[];
  warnings: string[];
}

/** The complete deployment ZIP: the answer file at the root plus the WindowsDeployment folder. */
export function buildDeploymentPackage(p: Profile, result: GenerateResult): DeploymentPackage {
  if (!result.ok || !result.xml) throw new Error('The deployment package needs a valid answer file.');
  const built = buildManifest(p);
  const files = built.files;
  // The package copy of the manifest also pins the answer file and states where the package's
  // items go on the USB drive (media contract 2; the copy embedded in the answer file has no media block).
  const answerBytes = utf8(result.xml);
  const manifest = { ...built.manifest, media: mediaBlock(p, result.fileName, answerBytes) };
  const json = asciiJson(manifest);
  const zipEntries = [
    { path: result.fileName, data: answerBytes, role: 'answer-file' as const, description: 'Windows Setup answer file (copy to the USB root); carries the whole deployment' },
    { path: `${PACKAGE_DIR}/${MANIFEST_FILE}`, data: utf8(json), role: 'manifest' as const, description: 'Stages, selections, limits and the SHA-256 of every file' },
    ...files.map((f) => ({ path: `${PACKAGE_DIR}/${f.path}`, data: encodeFile(f.path, f.content), role: f.role, description: f.description })),
    // Schema 12: the reusable profile, the third item at the root. Not read by Windows Setup or the
    // deployment (outside the package folder, so it never changes the package identity): import it
    // on the website to change a setting and generate the deployment again.
    { path: PROFILE_FILE_NAME, data: utf8(crlf(exportProfile(p, { includeSecrets: p.output.profileSecrets === 'include' }))), role: 'profile' as const, description: `Reusable configuration profile: import it in Windows Deployment Builder to edit this deployment and generate it again (${p.output.profileSecrets === 'include' ? 'passwords included' : 'passwords left out; they are asked for again after importing'}). Not a Windows Setup answer file.` },
  ];
  const warnings: string[] = [];
  if (p.output.profileSecrets === 'include' && hasSecrets(p)) warnings.push(`${PROFILE_FILE_NAME} contains the account or Wi-Fi password, as chosen under Output. Keep it private like the answer file.`);
  if (hasSecrets(p)) warnings.push(`${result.fileName} contains the account or Wi-Fi password. Keep the ZIP and the USB drive private, and delete the file from the drive after installing. profiles/windows-settings.json does not contain passwords.`);
  if (p.output.answerFileName !== 'autounattend.xml') warnings.push(`The answer file is named ${p.output.answerFileName}, so Windows Setup will not find it automatically. Choose "autounattend.xml" under Output for a USB installation.`);
  if (!deploymentActive(p)) warnings.push('Windows Update automation is off and no applications are selected, so nothing runs after installation; the package contains the answer file and the tools only.');
  if (manifest.applications.packages.some((x) => x.requiresAttention)) warnings.push('Some selected applications are unresolved or need interaction; they are reported for follow-up and not installed automatically.');
  if (driversActive(p) && p.drivers.bundle && p.drivers.includeOfflinePackages) warnings.push(`The offline driver bundle ${p.drivers.bundle.folderName} is not part of this ZIP: after extracting the ZIP, copy it to the USB drive as WindowsDeployment\\drivers\\${p.drivers.bundle.folderName} (WindowsDeployment\\docs\\INSTALLATION.txt).`);
  return {
    fileName: packageFileName(p),
    zip: createZip(zipEntries.map((e) => ({ path: e.path, data: e.data }))),
    manifest,
    entries: zipEntries.map((e) => ({ path: e.path, size: e.data.length, role: e.role, description: e.description })),
    warnings,
  };
}

// ------------------------------------------------------------------------------------------------
// Static texts
// ------------------------------------------------------------------------------------------------

const SETUP_CMD = `@echo off
rem Windows Deployment Builder - manual entry point of this deployment package.
rem A USB installation does not need this file: autounattend.xml starts the deployment by itself.
rem Run as administrator. Options are passed to setup.ps1: -Verify, -Status, -Force.
setlocal
net session >nul 2>&1
if errorlevel 1 (
  echo Administrator rights are required. Right-click setup.cmd and choose "Run as administrator".
  pause
  exit /b 4
)
"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" %*
set RC=%errorlevel%
pause
exit /b %RC%
`;

function stageLines(p: Profile): string {
  return [
    `  1. Windows Update        ${p.windowsUpdate.enabled ? 'on   (SYSTEM task; restarts and resumes by itself)' : 'off'}`,
    `  2. Applications (WinGet) ${applicationsActive(p) ? `on   (${resolveSelection(p.applications.selection).packages.length} package(s); as the signed-in user, after Windows Update)` : 'off'}`,
    ...(updatePolicyPlan(p)
      ? [`     Ongoing update policy, set once Windows Update has finished: ${p.updates.mode === 'notifyInstall' ? 'download automatically, notify before installing' : 'notify before downloading and installing'}`]
      : []),
    ...(migrationActive(p)
      ? [`     Restoration plan: ${p.migration.decisions.filter((d) => d.decision === 'restore').length} application(s) from the inventory${settingsRestoreActive(p) ? `; settings of ${p.migration.settings.filter((s) => s.enabled).length} application(s) restored after installation` : ''} (restore-plan.txt)`]
      : []),
    driversActive(p)
      ? `  3. Hardware & drivers   on   (SYSTEM; inspects the hardware, waits for Windows Update, installs verified drivers only where needed${applicationsActive(p) ? '; applications start after it' : ''})`
      : '  3. Hardware & drivers   off  (nothing installs or changes drivers)',
    '  4. Report               C:\\ProgramData\\WindowsDeploymentBuilder\\reports\\deployment-report.txt',
    ...(healthActive(p) ? [`  5. Verification         read-only health check of Windows itself; "${HEALTH_SHORTCUT}" on the desktop`] : []),
  ].join('\n');
}

/** Phase 5: automatic retry vs manual recovery, in the package's own words. */
function recoveryText(p: Profile): string {
  const a = p.applications;
  const auto = a.recovery.automaticRetry
    ? `Automatic retry: temporary failures (download, network, timeout, installer busy) are retried up to
${a.maxAttemptsPerPackage} times per application, waiting ${RETRY_TIMING.baseDelaySeconds} s, then twice as long each time (at most ${RETRY_TIMING.maxDelaySeconds / 60} min).
A lost connection does not count: the application waits for the network. Hash mismatches, policy
blocks, missing packages and cancelled installers are never retried automatically.`
    : 'Automatic retry is off: each application is attempted once; failures wait for the recovery tool.';
  const tool = recoveryToolIncluded(p)
    ? `Manual recovery (technician, after fixing the cause; Windows is not reinstalled): "Deployment
recovery" on the desktop, or as administrator
  powershell.exe -ExecutionPolicy Bypass -File "${RECOVERY_TOOL}" -Action <action>
  Status | PendingActions | RetryFailed | Retry -Operation <id> | Resume | ExportDiagnostics
Successful applications are never installed again; history is kept.`
    : 'The recovery tool is not included in this package (Reliability & recovery setting).';
  return `
${auto}
${tool}
`;
}

/** Phase 6: where the settings backup goes (it is never part of this ZIP). */
function backupText(p: Profile): string {
  if (!settingsRestoreActive(p)) return '';
  const b = p.migration.backup!;
  return `
Application settings backup (not included in this ZIP; it stays on a drive you control)
  Copy the backup folder ${b.folderName} to the USB drive as
    WindowsDeployment\\backups\\${b.folderName}
  The deployment accepts only that backup (manifest SHA-256 ${b.manifestSha256}) and restores the
  settings after their applications are installed. Without it, the settings are listed as a manual
  action: run "Deployment recovery" and choose "Restore application settings from a backup folder".
`;
}

/** Phase 8: where the offline driver bundle goes (never part of this ZIP). */
function driversText(p: Profile): string {
  const d = p.drivers;
  if (!driversActive(p) || !d.bundle || !d.includeOfflinePackages) return '';
  const critical = d.bundle.packages.filter((x) => x.setupCritical);
  return `
Offline driver bundle (not included in this ZIP)
  Copy the bundle folder ${d.bundle.folderName} to the USB drive as
    ${MEDIA_DRIVERS_DIR.replace(/\//g, '\\')}\\${d.bundle.folderName}
  The deployment accepts only that bundle (manifest SHA-256 ${d.bundle.manifestSha256}) and installs a
  package from it only for a device whose hardware IDs it matches.${critical.length ? `
  Required: ${critical.length} storage driver(s) must be available to Windows Setup so it can see the
  disk. Copy the folder of each of these packages (its "folder" in the bundle's
  drivers-manifest.json) to ${MEDIA_WINPE_DRIVERS_DIR}\\${d.bundle.folderName}\\ at the root of the USB drive:
${critical.map((x) => `    ${x.id}  ${x.inf} (${x.provider})`).join('\n')}
  Windows Setup loads drivers from that folder by itself; the Windows files are not changed.` : ''}
`;
}

/** How to reach the deployment monitor (README and INSTALLATION). */
function monitorText(p: Profile): string {
  if (!monitorActive(p)) return '';
  const m = p.monitoring;
  return m.lanAccess
    ? `Deployment monitor (read-only): open the address shown in the progress window, for example
  http://192.168.1.100:${m.port}/#t=<access token>, in a browser on another computer, phone or tablet
  on the same network. The part after #t= is the access token; without it no status is shown. One
  Windows Firewall rule (TCP ${m.port}, Private networks, local subnet) is added while it runs; on a
  network set to Public, Windows keeps blocking it. Never exposed to the Internet by this package.
  Local network access required: both devices must be on the same reachable local network; guest
  Wi-Fi, network isolation, firewalls and VLANs can prevent access even in the same building. The
  link is a read-only view, never control of the computer. It stops working 7 days after it was
  issued, and the recovery tool (option L) revokes it at once; a new link appears in the progress
  window. The monitor starts at the first sign-in, not during Windows Setup itself.
`
    : `Deployment monitor (read-only): http://127.0.0.1:${m.port}/#t=<access token> on the computer itself
  (the full address is shown in the progress window). LAN access is off in this package.
`;
}

/** Schema 12: a static connection guide for LAN monitoring (no address, no token). */
function remoteMonitorGuide(p: Profile): string {
  const port = p.monitoring.port;
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Deployment monitor: remote access</title>
<style>
  body { font: 16px/1.5 system-ui, sans-serif; margin: 0 auto; max-width: 46rem; padding: 1rem; color: #1b1b1f; background: #fff; }
  code { background: #f1f1f4; padding: 0 .25rem; border-radius: .2rem; }
  .note { border-left: 4px solid #b45309; padding: .5rem 1rem; background: #fff7ed; }
  @media (prefers-color-scheme: dark) { body { color: #e8e8ec; background: #16161a; } code { background: #2a2a31; } .note { background: #2b2013; } }
</style>
</head>
<body>
<h1>Open the deployment monitor from another computer</h1>
<p class="note"><strong>Local network access required.</strong> To view this deployment from another computer, both devices must be connected to the same reachable local network. Remote monitoring is not automatically available over the internet. Network isolation, firewalls, guest Wi-Fi separation and VLANs can prevent access even on the same physical network.</p>
<ol>
  <li>Start the installation. The monitor starts at the first sign-in after Windows Setup, once the computer has a network connection (it is not available during Windows Setup itself).</li>
  <li>On the computer being installed, the <em>Deployment progress</em> window shows the monitor address, for example <code>http://192.168.1.100:${port}/#t=&hellip;</code>.</li>
  <li>Type that full address, including the part after <code>#t=</code>, into a browser on this computer, a phone or a tablet on the same network. The part after <code>#t=</code> is the access token: without it no status is shown.</li>
</ol>
<h2>Security</h2>
<ul>
  <li>Read-only: the monitor shows the deployment; it cannot start, stop or change anything. Passwords, Wi-Fi keys and product keys are never shown.</li>
  <li>Treat the full address like a password while the deployment runs. It stops working 7 days after it was issued; the recovery tool (option L, "Revoke the deployment monitor link") replaces it at once.</li>
  <li>Windows Firewall allows TCP port ${port} from the local subnet on Private networks only, while the monitor runs. On a network set to Public, Windows keeps blocking it. Nothing is forwarded through the router (no UPnP) or published on the internet.</li>
  <li>When the deployment has finished, the monitor shows the final results for a while, then stops and removes its firewall rule.</li>
</ul>
<p>This file contains no address and no access token: both exist only on the installed computer.</p>
</body>
</html>
`;
}

/** The names the USB instructions show for this package. */
const usbNames = (p: Profile): UsbNames => ({ answerFile: p.output.answerFileName, packageDir: PACKAGE_DIR, profileFile: PROFILE_FILE_NAME });

function readme(p: Profile): string {
  return `Windows Deployment Builder - deployment package ${DEPLOYMENT_VERSION}
==================================================

This ZIP turns an ordinary Windows 11 installation USB drive, made with Microsoft's Media Creation
Tool, into an automated deployment. It does not contain Windows itself, and nothing in it creates,
formats or partitions a drive.

${usbInstructionsText(usbNames(p))}
Contents
--------

  ${p.output.answerFileName.padEnd(26)} Windows Setup answer file. It also carries every script below
                             (embedded), so the installed computer does not need the USB
                             drive after Windows Setup has finished.
  ${PACKAGE_DIR}\\           The same files, for verification, manual runs and recovery.
    setup.cmd                Manual entry point (run as administrator). Not needed for a USB
                             installation.
    deployment-manifest.json Stages, selections, limits and the SHA-256 of every file.
    scripts\\                 Orchestrator, Windows Update engine, application engine${driversActive(p) ? ', driver engine' : ''}.
    profiles\\                This configuration (no passwords) and the application selection.
    config\\orchestration.json
    docs\\INSTALLATION.txt    Preparing the USB drive, then installing Windows from it.
  ${PROFILE_FILE_NAME}  Reusable configuration: import it in Windows Deployment Builder
                             to change a setting and build this deployment again.

Stages after installation:
${stageLines(p)}

Windows Setup still stops at the disk selection page. Nothing in this package partitions,
formats or selects a disk; you choose where Windows is installed.

Progress on the installed computer: the Deployment Progress window opens by itself at every
sign-in while the deployment runs (refreshed every ${PROGRESS_REFRESH_SECONDS} seconds; closing it does not stop
anything). Also "Deployment progress" on the desktop, or
  C:\\ProgramData\\WindowsDeploymentBuilder\\Deployment\\status.json
  C:\\ProgramData\\WindowsDeploymentBuilder\\Deployment\\activity.jsonl   (timestamped activity)
${monitorText(p)}
${recoveryText(p)}${backupText(p)}${driversText(p)}
Status: generated and tested with simulations only. Validate in a virtual machine or on a spare
computer before relying on it.
`;
}

function installation(p: Profile): string {
  return `Installing Windows with this deployment package
================================================

${usbInstructionsText(usbNames(p))}${backupText(p)}${driversText(p)}
Installing Windows from the USB drive (a separate task, once the drive is ready)
--------------------------------------------------------------------------------

- Start the target computer from the USB drive and let Windows Setup start. Setup applies the
  answer file. It stops at "Where do you want to install Windows?": SELECT THE DISK YOURSELF.
  Check the size and name carefully; nothing chooses it for you, and other drives are never
  touched by this package.

- Windows installs, restarts and signs in. At the first sign-in the deployment starts by itself:
${stageLines(p)}
  A "Deployment progress" window opens, and opens again after every restart and sign-in while
  the deployment runs. You can close it; the deployment continues. The computer restarts by
  itself when updates or applications need it, and the deployment resumes by itself.
${monitorText(p).replace(/^(?=.)/gm, '  ')}
- When it is finished, "Deployment report" appears on the desktop.

Internet: Windows Update and the applications need an Internet connection. Without one those
stages wait and retry within their limits, then end as Offline; installation itself works offline.

Recovery: see the report, or run (elevated)
  powershell.exe -ExecutionPolicy Bypass -File "C:\\ProgramData\\WindowsDeploymentBuilder\\Package\\scripts\\orchestrator\\Resume-Deployment.ps1"
  ... -Status                 shows progress
  ... -RestartStage <stage>   starts windowsUpdate, applications or drivers again
${recoveryText(p)}
Remove the USB drive, or at least ${p.output.answerFileName}, after installing: another computer
booted from it would be installed with the same settings, and the file may contain passwords.
`;
}
