import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { STARTUP_BACKUP_ROOT, STARTUP_REPORT_DIR, STARTUP_SHORTCUT } from '../../engine/startup';

/** Schema 18: Startup Application Cleanup (Personalization › Start menu, "Startup applications"). */

export const STARTUP_EXPLANATION = 'Ordinary applications no longer start automatically with Windows: they start when you open them. Windows Security, the active antivirus, required hardware helpers and accessibility keep starting. Nothing is deleted: re-enable any app in Settings › Apps › Startup or Task Manager.';

const APPLIES = 'Windows 10/11: Run keys (user, all users, 32-bit), Startup folders and Store-app startup tasks of the deployment user, disabled the way Task Manager does it. Services, drivers and Windows tasks are never touched.';
const MAPPING = 'Invoke-StartupCleanup.ps1 with startup-config.json and startup-rules.json (package folder scripts\\startup)';

export const settings: SettingDef[] = [
  {
    path: 'startupCleanup.enabled',
    section: 'start',
    label: 'Disable nonessential startup applications',
    control: 'checkbox',
    description: `${STARTUP_EXPLANATION} Cloud sync clients (OneDrive, Google Drive, Dropbox, Box) also stop starting: files sync again once you open the app or re-enable it. Runs automatically near the end of the deployment, after the Start menu organization and before any third-party antivirus; no preview or confirmation is needed. The original settings are backed up first (${STARTUP_BACKUP_ROOT}); the "${STARTUP_SHORTCUT}" tool previews, re-applies or restores them. Report: ${STARTUP_REPORT_DIR}.`,
    applicability: APPLIES,
    risk: 'An application you expect to start with Windows (a sync client, a password manager) will not until you start it or re-enable it. Rule-based: check the report. Not yet validated on a physical computer.',
    stages: ['firstLogon'],
    mapping: MAPPING,
    advanced: false,
    verification: 'unverified',
  },
  {
    path: 'startupCleanup.exceptions',
    section: 'start',
    label: 'Keep these applications starting with Windows',
    control: 'textarea',
    placeholder: 'e.g. OneDrive, KeePassXC',
    description: 'Application names or catalog ids, separated by commas or new lines. Everything else that is not essential is disabled.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `${MAPPING} › exceptions`,
    advanced: true,
    visibleWhen: (p: Profile) => p.startupCleanup.enabled,
    verification: 'unverified',
  },
];

export function validate(p: Profile, issues: Issue[]): void {
  if (!p.startupCleanup.enabled) return;
  if (/[<>"|]/.test(p.startupCleanup.exceptions)) issues.push({ severity: 'error', path: 'startupCleanup.exceptions', message: 'Use application names or catalog ids only (no < > " |).' });
}
