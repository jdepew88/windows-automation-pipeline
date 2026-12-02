import type { Profile } from '../schema/profile';
import { ALL_APPS_VIEW_MODE, ESSENTIAL_PIN_NAMES, startPinsOneTime } from '../../features/start';
import { driveLabel, featureChanges } from '../../features/windows-features';
import { recentActivityChecks } from '../recent-activity';

/**
 * Schema 14: what the end of the deployment finishes for the Start menu and the virtual printers
 * (WindowsExperience.ps1, finalization, SYSTEM). The answer file applies the settings it can at
 * Windows Setup; these need the installed system: the pins become a plain layout once applied, the
 * All apps view is set when the build (after Windows Update) has the redesigned Start menu, and
 * the OneNote print queues only exist after the applications and Office are installed.
 *
 * Schema 15 adds: the XPS Document Writer, optional Print and Document Services components and
 * Windows optional features (changed early, verified at the end), the system drive label, a check
 * that the deployment user's recent-activity preferences are still in effect after Windows Update
 * and the applications (re-applied where something reset them), and the read-only Start menu and
 * startup inventories collected for the future Start Menu Organizer.
 */
export const EXPERIENCE_SCRIPT = 'scripts/common/WindowsExperience.ps1';
export const INVENTORY_SCRIPT = 'scripts/common/DeploymentInventory.ps1';
export const EXPERIENCE_REPORT = 'reports\\windows-experience.json';
export const EXPERIENCE_ENGINE_VERSION = '1.1.0';

export function experienceNeeded(p: Profile): boolean {
  return (
    startPinsOneTime(p.start) ||
    p.start.allAppsView !== 'windowsDefault' ||
    p.system.removePrintToPdf ||
    p.system.removeOneNotePrinter ||
    p.system.removeXpsWriter ||
    featureChanges(p).length > 0 ||
    driveLabel(p) !== null
  );
}

export function experienceActive(p: Profile, deploymentRuns: boolean): boolean {
  return deploymentRuns && experienceNeeded(p);
}

/** The deployment user's recent-activity preferences, checked (and re-applied if reset) at the end. */
export function userValueChecks(p: Profile) {
  return recentActivityChecks(p)
    .filter((c) => c.scope === 'user')
    .map((c) => ({ id: c.id, label: c.label, path: c.registry.path, name: c.registry.name, value: c.registry.expected }));
}

/** The manifest block (only when active, so other manifests keep their shape; schema 15 keys only when used). */
export function experienceManifest(p: Profile) {
  const view = p.start.allAppsView;
  const features = featureChanges(p);
  const label = driveLabel(p);
  const userValues = userValueChecks(p);
  return {
    engineVersion: EXPERIENCE_ENGINE_VERSION,
    script: EXPERIENCE_SCRIPT,
    startPinsOneTime: startPinsOneTime(p.start),
    ...(p.start.pinsMode === 'essentials' ? { pins: ESSENTIAL_PIN_NAMES } : {}),
    allAppsView: view === 'windowsDefault' ? null : { mode: view, value: ALL_APPS_VIEW_MODE[view], newStartMenu: 'Windows 11 build 26100/26200 with UBR 7019 (KB5067036) or later' },
    removePrintToPdf: p.system.removePrintToPdf,
    removeOneNotePrinter: p.system.removeOneNotePrinter,
    ...(p.system.removeXpsWriter ? { removeXpsWriter: true } : {}),
    ...(features.length ? { features } : {}),
    ...(label ? { systemDriveLabel: label } : {}),
    ...(userValues.length ? { userValues } : {}),
    when: 'Finalization, after Windows Update, the applications, Office and their restarts (before third-party security software, which installs last); optional features are changed at the first sign-in and verified here',
    report: EXPERIENCE_REPORT,
  };
}
