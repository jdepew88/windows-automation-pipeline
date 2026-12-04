import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import {
  CONFIG_FILE,
  COMPLETION_MARKER,
  EMBEDDED_UPDATE_FILES,
  ENGINE_FILE,
  FINALIZE_SIGNAL,
  INSTALLER_FILE,
  LIMITS,
  READY_MARKER,
  RESULT_FILE,
  STAGING_DIR,
  TASK_NAME,
  TASK_PATH,
  parseKbList,
  updateEngineAssets,
} from '../../engine/windows-update';

const on = (p: Profile) => p.windowsUpdate.enabled;
const APPLIES = 'Windows 10/11 (Windows PowerShell 5.1, Windows Update Agent API)';

function limit(path: keyof typeof LIMITS, label: string, description: string): SettingDef {
  const [min, max] = LIMITS[path];
  return {
    path: `windowsUpdate.${path}`,
    section: 'windowsUpdate',
    label: `${label} (${min}-${max})`,
    control: 'number',
    description,
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `config.json › ${path}`,
    advanced: true,
    visibleWhen: on,
    verification: 'unverified',
  };
}

export const settings: SettingDef[] = [
  {
    path: 'windowsUpdate.enabled',
    section: 'windowsUpdate',
    label: 'Install all applicable Windows updates after setup',
    control: 'checkbox',
    description:
      'After FirstLogon, a SYSTEM scheduled task waits for the network, installs updates, restarts when needed and resumes after each restart until nothing applicable remains (or, with "Until the deployment finishes", until the final search the deployment asks for), then removes itself. Progress and the final result are logged; see "Deployment assets" under Review & download.',
    applicability: APPLIES,
    risk:
      'The computer restarts on its own, even while someone is signed in (they get a warning first). With automatic sign-in this repeats until updating is finished. Unsaved work in that session can be lost. Not yet validated in a VM.',
    stages: ['specialize', 'firstLogon'],
    mapping: `Embeds ${ENGINE_FILE}, ${INSTALLER_FILE} and ${CONFIG_FILE} in ${STAGING_DIR}. At the first sign-in the deployment orchestrator (Initialize-Deployment.ps1) verifies the files and runs ${INSTALLER_FILE} once, which registers the task ${TASK_PATH}${TASK_NAME} (SYSTEM, at startup + hourly). Result: ${RESULT_FILE}; completion marker: ${COMPLETION_MARKER}.`,
    advanced: false,
    verification: 'unverified',
  },
  {
    path: 'windowsUpdate.drivers',
    section: 'windowsUpdate',
    label: 'Drivers',
    control: 'radio',
    choices: [
      {
        value: 'resolveMissing',
        label: 'Resolve missing and necessary drivers — recommended',
        description:
          'Installs a Windows Update driver only for a device that is present and needs one: a device with a problem (for example Code 28, no driver installed), an unknown device, or one running on a generic fallback driver such as the Microsoft Basic Display Adapter. Optional driver updates count for these devices. Network, display, chipset, storage and audio come first, before the applications. Devices that already work keep their drivers; drivers for hardware that is not present are never installed.',
      },
      {
        value: 'include',
        label: 'All applicable Windows Update drivers',
        description: 'Every driver Windows Update offers for this computer, optional ones included. An offered replacement driver is not necessarily newer or better than a working one.',
      },
      { value: 'exclude', label: 'Windows native behavior only', description: 'WDB’s own update searches skip drivers. Windows itself keeps installing drivers through Plug and Play and its normal Windows Update servicing.' },
      { value: 'followPolicy', label: 'Follow the Windows Update driver setting above', description: 'All applicable drivers while "Do not include drivers with Windows quality updates" is off; none while it is on.' },
    ],
    description:
      'Drivers are recognised by their Windows Update type, and matched to devices by hardware ID (read-only device inventory), not by title. This does not block Windows’ own driver servicing; only the system-wide policy "Do not include drivers with Windows quality updates" does that. The separate driver stage stays off.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: "config.json › drivers. exclude adds Type='Software' to the search criteria; resolveMissing matches IWindowsDriverUpdate.DriverHardwareID against Win32_PnPEntity hardware and compatible IDs.",
    advanced: false,
    visibleWhen: on,
    verification: 'documented',
  },
  {
    path: 'windowsUpdate.lifecycle',
    section: 'windowsUpdate',
    label: 'How long Windows Update stays active',
    control: 'radio',
    choices: [
      {
        value: 'untilFinalization',
        label: 'Until the deployment finishes — recommended',
        description: `Searches again after restarts, after driver changes and every few hours while applications and settings are installed, and makes a final search before the deployment finishes. Restarts are coordinated by the deployment, never during an installation.`,
      },
      { value: 'singleRun', label: 'Single run', description: 'Finishes as soon as a search finds nothing more to install (the behaviour before schema 16).' },
    ],
    description:
      'Windows Update often offers more updates and drivers after a restart or once other updates are installed. An empty search means no additional applicable updates were found during that search, not that nothing can become applicable later.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `config.json › lifecycle (untilFinalization adds restartOwner = orchestrator); ready marker ${READY_MARKER}; finalize signal ${FINALIZE_SIGNAL}`,
    advanced: false,
    visibleWhen: on,
    verification: 'unverified',
  },
  {
    path: 'windowsUpdate.recheckIntervalHours',
    section: 'windowsUpdate',
    label: `Hours between searches while the deployment runs (${LIMITS.recheckIntervalHours[0]}-${LIMITS.recheckIntervalHours[1]})`,
    control: 'number',
    description: 'While Windows Update waits for the deployment to finish, it searches again this often (and sooner after a restart or a device change). Runs in between only check whether the deployment is finishing; they do not search.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'config.json › recheckIntervalHours',
    advanced: true,
    visibleWhen: (p: Profile) => p.windowsUpdate.enabled && p.windowsUpdate.lifecycle === 'untilFinalization',
    verification: 'unverified',
  },
  {
    path: 'windowsUpdate.featureUpdates',
    section: 'windowsUpdate',
    label: 'Feature updates (new Windows versions, e.g. 24H2 to 25H2)',
    control: 'radio',
    choices: [
      { value: 'skip', label: 'Skip (owner default)' },
      { value: 'install', label: 'Install when offered' },
    ],
    description: 'Recognised by the documented "Upgrades" update category, not by title.',
    applicability: APPLIES,
    risk: 'Small "enablement packages" that switch versions may arrive as regular updates and install even with Skip. Confirm on your build.',
    stages: ['firstLogon'],
    mapping: 'config.json › featureUpdates (category 3689bdc8-b205-4af4-8d4b-a63924c5e9d5)',
    advanced: false,
    visibleWhen: on,
    verification: 'unverified',
  },
  {
    path: 'windowsUpdate.optionalUpdates',
    section: 'windowsUpdate',
    label: 'Optional updates (optional drivers and other optional updates)',
    control: 'radio',
    choices: [
      { value: 'skip', label: 'Skip' },
      { value: 'install', label: 'Install (owner default)' },
    ],
    description:
      'Updates Windows Update lists as optional (BrowseOnly), such as optional driver updates (for example chipset drivers). Windows still decides what is applicable and signed; feature updates, firmware and Insider builds are never included. Optional driver updates follow the Drivers setting instead (allowed for devices that need them with "Resolve missing and necessary drivers", always with "All applicable Windows Update drivers"). Windows and .NET Framework preview updates have their own setting below.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'config.json › optionalUpdates (IUpdate.BrowseOnly)',
    advanced: true,
    visibleWhen: on,
    verification: 'documented',
  },
  {
    path: 'windowsUpdate.previewUpdates',
    section: 'windowsUpdate',
    label: 'Install preview updates',
    control: 'checkbox',
    description:
      'Include optional Windows and .NET Framework preview updates during deployment. Turning this off excludes only those previews (they are reported as intentionally excluded); security, cumulative, .NET, Defender and driver updates are installed either way.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'config.json › previewUpdates (non-driver updates titled "Preview", for example "Cumulative Update Preview")',
    advanced: true,
    visibleWhen: on,
    verification: 'unverified',
  },
  {
    path: 'windowsUpdate.microsoftUpdate',
    section: 'windowsUpdate',
    label: 'Also update other Microsoft products (Microsoft Update)',
    control: 'checkbox',
    description: 'Registers the Microsoft Update service so Office and other Microsoft products are updated too.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'config.json › microsoftUpdate (service 7971f918-a847-4430-9279-4a52d1efe18d)',
    advanced: true,
    visibleWhen: on,
    verification: 'documented',
  },
  limit('maxReboots', 'Maximum restarts', 'The engine stops with status Failed instead of restarting more often than this.'),
  limit('maxAttemptsPerUpdate', 'Attempts per update', 'An update that fails (or keeps being offered again) this many times is given up and reported as unresolved. Searches never use up attempts, and an unresolved update never stops later searches.'),
  limit('maxRuntimeHours', 'Maximum total runtime in hours', 'Single run: counted from the first start. Until the deployment finishes: only time spent searching and installing counts, not monitoring. Afterwards the engine finishes as Failed, or Offline if it never had a network connection.'),
  limit('networkWaitMinutes', 'Network wait per start in minutes', 'Without a connection the engine tries again at the next startup and every hour, until the runtime limit.'),
  limit('confirmationScans', 'Confirmation scans', 'Extra scans, one minute apart, after a scan finds nothing, before declaring success.'),
  {
    path: 'windowsUpdate.resetComponentsOnce',
    section: 'windowsUpdate',
    label: 'Reset Windows Update components once if updates keep failing',
    control: 'checkbox',
    description: 'Microsoft-documented repair: stops the update services and renames SoftwareDistribution and catroot2. Runs at most once per deployment, then gives each failing update one more try.',
    applicability: APPLIES,
    risk: 'Clears the update history shown in Settings.',
    stages: ['firstLogon'],
    mapping: 'config.json › resetComponentsOnce',
    advanced: true,
    visibleWhen: on,
    verification: 'documented',
  },
  limit('rebootWarningSeconds', 'Restart warning in seconds', 'Time between the on-screen warning and the restart (shutdown.exe /r /t).'),
  {
    path: 'windowsUpdate.excludedKbs',
    section: 'windowsUpdate',
    label: 'Never install these KB numbers',
    control: 'text',
    placeholder: 'e.g. KB5034441, KB5005463',
    description: 'Separate with commas or spaces. Excluded updates are reported as skipped, not as failures.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'config.json › excludedKbs',
    advanced: true,
    visibleWhen: on,
    verification: 'documented',
  },
];

export function validate(p: Profile, issues: Issue[]): void {
  const w = p.windowsUpdate;
  if (!w.enabled) return;
  const err = (path: string, message: string) => issues.push({ severity: 'error', path, message });
  for (const [key, [min, max]] of Object.entries(LIMITS) as [keyof typeof LIMITS, readonly [number, number]][]) {
    const v = w[key];
    if (v < min || v > max) err(`windowsUpdate.${key}`, `Must be between ${min} and ${max}.`);
  }
  // The policy (ExcludeWUDriversInQualityUpdate, written during specialize) hides drivers from the
  // Windows Update Agent, so neither driver option could find any.
  if ((w.drivers === 'include' || w.drivers === 'resolveMissing') && p.updates.excludeDrivers) {
    err(
      'windowsUpdate.drivers',
      `${w.drivers === 'resolveMissing' ? 'Resolving missing drivers' : 'Installing drivers'} conflicts with "Do not include drivers with Windows quality updates": that policy hides drivers from Windows Update. Turn the policy off or choose another driver option.`,
    );
  }
  // Schema 16: "after Windows Update" waits for the stage to be final, and a stage kept open until
  // finalization becomes final only after the applications: the two would wait for each other.
  if (w.lifecycle === 'untilFinalization' && p.applications.enabled && p.applications.coordination === 'updatesFirst') {
    err(
      'applications.coordination',
      'Applications "after Windows Update has finished" cannot be combined with Windows Update kept open until finalization (the stage finishes only after the applications). Install applications while Windows Update continues, or use the single-run lifecycle.',
    );
  }
  const { invalid } = parseKbList(w.excludedKbs);
  if (invalid.length > 0) err('windowsUpdate.excludedKbs', `Not a KB number: ${invalid.slice(0, 5).join(', ')}. Use the form KB5034441.`);
}

/**
 * Embeds the engine files. The deployment orchestrator (Initialize-Deployment.ps1, the last
 * FirstLogon command, src/engine/deployment) runs INSTALLER_FILE from its verified package copy.
 */
export function modify(ctx: GenContext): void {
  if (!ctx.profile.windowsUpdate.enabled) return;
  for (const asset of updateEngineAssets(ctx.profile)) {
    if (EMBEDDED_UPDATE_FILES.includes(asset.name)) ctx.embedFile(`${STAGING_DIR}\\${asset.name}`, asset.content);
  }
}
