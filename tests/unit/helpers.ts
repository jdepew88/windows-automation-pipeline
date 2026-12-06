import { expect } from 'vitest';
import { generate, type GenerateResult } from '../../src/engine/pipeline';
import { ownerDefaults } from '../../src/engine/profiles';
import type { Profile } from '../../src/engine/schema/profile';
import { parseXml } from '../../src/engine/xml/parse';
import { NS, elements, getAttr, textContent, walk, type XElement } from '../../src/engine/xml/tree';

export function profile(mutate?: (p: Profile) => void, name = 'Alex'): Profile {
  const p = ownerDefaults();
  p.accounts.personName = name;
  mutate?.(p);
  return p;
}

/**
 * The Phase 4 owner default had an empty application selection; since Phase 4.2 Core Essentials
 * is selected. Tests about the engines-off / Milestone 1 output use this to clear it again. Those
 * earlier owner defaults had no driver stage either (on by default since Phase 8), so it is off too.
 */
export function noApps(p: Profile): void {
  p.applications.selection.selectedProfiles = [];
  p.drivers.enabled = false;
}

/**
 * Schema 12 changed these owner defaults (Owner-default (3)); schema 13 removes Get Help too; the
 * 2026-11-30 defaults hide recent files and "Recently added" and leave Insider enrollment
 * unconfigured. Tests that reproduce answer files of earlier milestones set the earlier values, as
 * they already do for the Phase 9 driver default.
 */
export function preSchema12Defaults(p: Profile): void {
  Object.assign(p.setup, { bypassNetworkCheck: false, keepSensitiveFiles: false });
  Object.assign(p.accounts, { autoLogon: 'persistent', deviceType: 'unspecified', touchscreen: 'unspecified' });
  p.system.deleteWindowsOld = false;
  Object.assign(p.explorer, { hiddenFiles: 'hideAll', showEndTask: false });
  p.taskbar.icons = 'default';
  Object.assign(p.start, { pinsMode: 'default', hideRecommendations: false, hideRecentFiles: false, hideRecentlyAddedApps: false });
  p.security.disableInsiderBuilds = true;
  // Schema 14 defaults (recent activity everywhere, All apps List, printers, OOBE network page skipped).
  Object.assign(p.start, { hideMostUsedApps: false, suppressNewAppLabels: false, hideRecommendedSection: false, allAppsView: 'windowsDefault' });
  Object.assign(p.explorer, { hideRecentInHome: false, hideFrequentFolders: false, disableAutoGrouping: false, disableFolderTypeDiscovery: false });
  Object.assign(p.privacy, { disableSearchHistory: false, disableActivityHistory: false });
  Object.assign(p.system, { removePrintToPdf: false, removeOneNotePrinter: false });
  p.wifi.mode = 'interactive';
  // Schema 15 defaults (XPS writer, printing components, optional features, drive label, OneNote excluded).
  const u = 'unchanged' as const;
  Object.assign(p.system, {
    removeXpsWriter: false,
    printFeatures: { internetPrinting: u, lpdService: u, lprPortMonitor: u, faxAndScan: u },
    optionalFeatures: { virtualMachinePlatform: u, windowsSubsystemForLinux: u, remoteDifferentialCompression: u, smbDirect: u, workFoldersClient: u, netFx3: u },
    systemDriveLabel: '',
  });
  p.office.excludeOneNote = false;
  p.setup.showSetupStatus = false;
  Object.assign(p.bloatware, {
    BingSearch: 'untouched', Camera: 'keep', Clock: 'keep', Copilot: 'untouched', Cortana: 'untouched', GetHelp: 'keep', MailCalendar: 'keep', Office365: 'untouched',
    Outlook: 'untouched', RdpClient: 'untouched', Recall: 'untouched', Solitaire: 'keep', StickyNotes: 'keep', ToDo: 'keep', WindowsMediaPlayer: 'untouched', ZuneMusic: 'keep',
  });
}

export function generateOk(p: Profile): GenerateResult & { xml: string; root: XElement } {
  const r = generate(p);
  if (!r.ok) throw new Error(`Expected success, got: ${r.issues.map((i) => `${i.path}: ${i.message}`).join('; ')}`);
  const parsed = parseXml(r.xml!);
  expect(parsed.errors).toEqual([]);
  return { ...r, xml: r.xml!, root: parsed.root! };
}

export function errorsOf(p: unknown): { path: string; message: string }[] {
  const r = generate(p);
  expect(r.ok).toBe(false);
  expect(r.xml).toBeUndefined();
  return r.issues.filter((i) => i.severity === 'error').map(({ path, message }) => ({ path, message }));
}

export function components(root: XElement, pass: string): XElement[] {
  const s = elements(root).find((e) => e.name === 'settings' && getAttr(e, 'pass') === pass);
  return s ? elements(s) : [];
}

export function component(root: XElement, pass: string, name: string, arch = 'amd64'): XElement | undefined {
  return components(root, pass).find((c) => getAttr(c, 'name') === name && getAttr(c, 'processorArchitecture') === arch);
}

/** First descendant element matching a slash-separated local-name path. */
export function find(from: XElement, path: string): XElement | undefined {
  let cur: XElement | undefined = from;
  for (const part of path.split('/')) {
    cur = cur && elements(cur).find((e) => e.name === part);
  }
  return cur;
}

export function texts(root: XElement, name: string): string[] {
  return [...walk(root)].filter((e) => e.name === name && e.ns === NS.unattend).map(textContent);
}

/** Embedded file contents keyed by file name (after XML round-trip, i.e. as Windows reads them). */
export function embedded(root: XElement): Map<string, string> {
  const ext = elements(root).find((e) => e.name === 'Extensions' && e.ns === NS.ext);
  const out = new Map<string, string>();
  for (const f of ext ? elements(ext).filter((e) => e.name === 'File') : []) {
    out.set(getAttr(f, 'path')!.split('\\').pop()!, textContent(f).trim());
  }
  return out;
}

export function commandLines(root: XElement): { specialize: string[]; firstLogon: string[]; windowsPE: string[] } {
  const paths = (pass: string, comp: string, container: string, field: string) => {
    const c = component(root, pass, comp);
    const cont = c && find(c, container);
    return cont ? elements(cont).map((i) => textContent(find(i, field)!)) : [];
  };
  return {
    windowsPE: paths('windowsPE', 'Microsoft-Windows-Setup', 'RunSynchronous', 'Path'),
    specialize: paths('specialize', 'Microsoft-Windows-Deployment', 'RunSynchronous', 'Path'),
    firstLogon: paths('oobeSystem', 'Microsoft-Windows-Shell-Setup', 'FirstLogonCommands', 'CommandLine'),
  };
}
