import type { Profile } from './schema/profile';

/**
 * Schema 14: "Disable Windows recent activity everywhere". The master preference is not a stored
 * value: it is on when every individual setting below is on, mixed when only some are, and turning
 * it on or off sets them all. Each individual setting stays available for exceptions, and an
 * imported profile keeps exactly the values it had (nothing is derived from the master).
 *
 * Nothing here deletes files, documents, browser history or shortcuts: these settings stop Windows
 * from listing what was opened, searched for or used.
 */
export const RECENT_ACTIVITY_SETTINGS = [
  { path: 'start.hideRecentFiles', label: 'Recently opened files in Start, Jump Lists and File Explorer' },
  { path: 'start.hideRecentlyAddedApps', label: 'Recently added apps in Start' },
  { path: 'start.hideRecommendations', label: 'Recommendations, tips and promoted apps in Start' },
  { path: 'start.hideMostUsedApps', label: 'Most used apps in Start' },
  { path: 'explorer.hideRecentInHome', label: 'Recent files in File Explorer Home / Quick access' },
  { path: 'explorer.hideFrequentFolders', label: 'Frequent folders in Quick access' },
  { path: 'privacy.disableSearchHistory', label: 'Search history on this device' },
  { path: 'privacy.disableActivityHistory', label: 'Activity history' },
] as const;

export type RecentActivityPath = (typeof RECENT_ACTIVITY_SETTINGS)[number]['path'];

function read(p: Profile, path: RecentActivityPath): boolean {
  const [section, key] = path.split('.') as [keyof Profile, string];
  return (p[section] as unknown as Record<string, boolean>)[key] === true;
}

export function recentActivityState(p: Profile): 'all' | 'some' | 'none' {
  const on = RECENT_ACTIVITY_SETTINGS.filter((s) => read(p, s.path)).length;
  return on === RECENT_ACTIVITY_SETTINGS.length ? 'all' : on === 0 ? 'none' : 'some';
}

/** The master switch: sets every recent-activity setting at once. */
export function setRecentActivity(p: Profile, disabled: boolean): void {
  for (const s of RECENT_ACTIVITY_SETTINGS) {
    const [section, key] = s.path.split('.') as [keyof Profile, string];
    (p[section] as unknown as Record<string, boolean>)[key] = disabled;
  }
}

/** The surfaces still shown (the exceptions), for the review. */
export function recentActivityExceptions(p: Profile): string[] {
  return RECENT_ACTIVITY_SETTINGS.filter((s) => !read(p, s.path)).map((s) => s.label);
}

const ADV = 'Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced';
const EXP = 'Software\\Microsoft\\Windows\\CurrentVersion\\Explorer';
const POL = 'SOFTWARE\\Policies\\Microsoft\\Windows';

export interface RecentActivityCheck {
  id: string;
  label: string;
  scope: 'user' | 'machine';
  registry: { path: string; name: string; expected: number };
  reversible: string;
  effect?: 'immediate' | 'signIn' | 'restart';
  windows?: string;
}

/**
 * What the installed computer must show for the recent-activity settings this profile turns off:
 * the actual values, read back by the health verification (per user from HKEY_USERS\<SID>).
 */
export function recentActivityChecks(p: Profile): RecentActivityCheck[] {
  const out: RecentActivityCheck[] = [];
  const user = (id: string, label: string, path: string, name: string, reversible: string, windows?: string) =>
    out.push({ id, label, scope: 'user', registry: { path, name, expected: 0 }, reversible, windows });
  if (p.start.hideRecentFiles) user('start.hideRecentFiles', 'Recently opened files hidden (Start, Jump Lists, File Explorer)', ADV, 'Start_TrackDocs', 'Settings › Personalization › Start');
  if (p.start.hideRecentlyAddedApps) {
    out.push({ id: 'start.hideRecentlyAddedApps.policy', label: 'Policy: Recently added list removed from Start', scope: 'machine', registry: { path: `${POL}\\Explorer`, name: 'HideRecentlyAddedApps', expected: 1 }, reversible: 'Delete the HideRecentlyAddedApps policy value' });
  }
  if (p.start.hideRecommendations) user('start.hideRecommendations', 'Start recommendations and tips off', ADV, 'Start_IrisRecommendations', 'Settings › Personalization › Start', 'Windows 11 22H2+');
  if (p.start.suppressNewAppLabels) user('start.suppressNewAppLabels', 'Best effort: "New" app labels preference off (the label itself is not verifiable)', ADV, 'Start_NotifyNewApps', 'Delete the Start_NotifyNewApps value');
  if (p.start.hideMostUsedApps) user('start.hideMostUsedApps', 'App-launch tracking off (no most used apps)', ADV, 'Start_TrackProgs', 'Settings › Privacy & security › General');
  if (p.explorer.hideRecentInHome) user('explorer.hideRecentInHome', 'Recent files hidden in File Explorer', EXP, 'ShowRecent', 'File Explorer › Options › Privacy');
  if (p.explorer.hideFrequentFolders) user('explorer.hideFrequentFolders', 'Frequent folders hidden in Quick access', EXP, 'ShowFrequent', 'File Explorer › Options › Privacy');
  if (p.privacy.disableSearchHistory) user('privacy.disableSearchHistory', 'Search history on this device off', 'Software\\Microsoft\\Windows\\CurrentVersion\\SearchSettings', 'IsDeviceSearchHistoryEnabled', 'Settings › Privacy & security › Search permissions');
  if (p.privacy.disableActivityHistory) {
    out.push({ id: 'privacy.disableActivityHistory', label: 'Policy: activity history not published', scope: 'machine', registry: { path: `${POL}\\System`, name: 'PublishUserActivities', expected: 0 }, reversible: 'Delete the PublishUserActivities policy value' });
  }
  return out;
}
