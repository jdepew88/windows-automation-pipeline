import type { Profile } from '../schema/profile';
import { ALL_APPS_VIEW_MODE, startPinsOneTime } from '../../features/start';

/**
 * Schema 14: what the end of the deployment finishes for the Start menu and the virtual printers
 * (WindowsExperience.ps1, finalization, SYSTEM). The answer file applies the settings it can at
 * Windows Setup; these need the installed system: the pins become a plain layout once applied, the
 * All apps view is set when the build (after Windows Update) has the redesigned Start menu, and
 * the OneNote print queues only exist after the applications and Office are installed.
 */
export const EXPERIENCE_SCRIPT = 'scripts/common/WindowsExperience.ps1';
export const EXPERIENCE_REPORT = 'reports\\windows-experience.json';
export const EXPERIENCE_ENGINE_VERSION = '1.0.0';

export function experienceNeeded(p: Profile): boolean {
  return startPinsOneTime(p.start) || p.start.allAppsView !== 'windowsDefault' || p.system.removePrintToPdf || p.system.removeOneNotePrinter;
}

export function experienceActive(p: Profile, deploymentRuns: boolean): boolean {
  return deploymentRuns && experienceNeeded(p);
}

/** The manifest block (only when active, so other manifests keep their shape). */
export function experienceManifest(p: Profile) {
  const view = p.start.allAppsView;
  return {
    engineVersion: EXPERIENCE_ENGINE_VERSION,
    script: EXPERIENCE_SCRIPT,
    startPinsOneTime: startPinsOneTime(p.start),
    allAppsView: view === 'windowsDefault' ? null : { mode: view, value: ALL_APPS_VIEW_MODE[view], newStartMenu: 'Windows 11 build 26100/26200 with UBR 7019 (KB5067036) or later' },
    removePrintToPdf: p.system.removePrintToPdf,
    removeOneNotePrinter: p.system.removeOneNotePrinter,
    when: 'Finalization, after Windows Update, the applications, Office and their restarts',
    report: EXPERIENCE_REPORT,
  };
}
