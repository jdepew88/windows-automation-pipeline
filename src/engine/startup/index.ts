import type { Profile } from '../schema/profile';
import { CATALOG } from '../applications/catalog';
import { DATA_ROOT } from '../windows-update';
import cleanupScript from './scripts/Invoke-StartupCleanup.ps1?raw';
import rulesJson from './rules/startup-rules.json?raw';
import launcherCmd from './scripts/Startup-Apps-Cleanup.cmd?raw';

/**
 * Startup Application Cleanup 1.0 (schema 18): the configuration the standalone engine reads
 * (docs/startup-cleanup/contracts.md §3) and the files the deployment package carries. During a
 * deployment it runs automatically (no preview, no confirmation) and disables ordinary application
 * startup entries the way Task Manager does; essential entries stay. Nothing is deleted: every entry
 * can be re-enabled in Settings › Apps › Startup or Task Manager.
 */

export const STARTUP_VERSION = '1.0.0';
export const STARTUP_SCRIPT = 'Invoke-StartupCleanup.ps1';
export const STARTUP_RULES = 'startup-rules.json';
export const STARTUP_CONFIG = 'startup-config.json';
export const STARTUP_LAUNCHER = 'Startup-Apps-Cleanup.cmd';
export const STARTUP_PACKAGE_DIR = 'startup';
export const STARTUP_BACKUP_ROOT = `${DATA_ROOT}\\Startup\\Backups`;
export const STARTUP_REPORT_DIR = `${DATA_ROOT}\\reports\\startup`;
export const STARTUP_SHORTCUT = 'WDB Startup Apps Cleanup';

export function startupCleanupActive(p: Profile): boolean {
  return p.startupCleanup.enabled;
}

/** The user's exceptions: catalog ids or display names, one per line or comma-separated. */
export function startupExceptions(p: Profile): string[] {
  return [...new Set(p.startupCleanup.exceptions.split(/[\n,;]+/).map((s) => s.trim()).filter(Boolean))];
}

/** startup-config.json (contracts §3). */
export function startupConfig(p: Profile) {
  return {
    schemaVersion: 1,
    engineVersion: STARTUP_VERSION,
    enabled: p.startupCleanup.enabled,
    disableOrdinary: true,
    exceptions: startupExceptions(p),
    catalog: CATALOG.map((e) => ({
      id: e.id,
      displayName: e.displayName,
      publisher: e.publisher ?? '',
      packageIdentifier: e.packageIdentifier ?? '',
      detectNames: [...(e.detectNames ?? [])],
      conflictGroup: e.conflictGroup ?? '',
    })),
  };
}

/** Non-ASCII escaped (\uXXXX): Windows PowerShell 5.1 may read the files in the ANSI code page. */
const ascii = (json: string) => json.replace(/[\u007f-￿]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);

export function startupAssets(p: Profile): { name: string; content: string }[] {
  return [
    { name: STARTUP_SCRIPT, content: cleanupScript },
    { name: STARTUP_RULES, content: ascii(rulesJson) },
    { name: STARTUP_CONFIG, content: ascii(JSON.stringify(startupConfig(p), null, 2) + '\n') },
    { name: STARTUP_LAUNCHER, content: launcherCmd },
  ];
}

/** Plain words for the review. */
export function startupSummary(p: Profile): string {
  if (!p.startupCleanup.enabled) return 'Off: applications that register themselves keep starting with Windows';
  const ex = startupExceptions(p);
  return `On: ordinary applications no longer start with Windows (Discord, Steam, cloud sync clients …); Windows Security, the active antivirus, required hardware helpers and accessibility stay${ex.length ? `; kept on request: ${ex.join(', ')}` : ''}. Re-enable any app in Settings › Apps › Startup`;
}
