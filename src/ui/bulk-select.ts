import type { ApplicationsSelection } from '../engine/schema/applications';
import { HELD_LABEL, bulkCatalogPlan, bulkSummary, clearAllSelection, selectAllEligible, type BulkCatalogPlan, type HeldReason } from '../engine/applications/bulk';
import { entryKey } from '../engine/applications/catalog';
import { removePackage } from '../engine/applications/profiles';
import { resolveSelection, type SelectionResult } from '../engine/applications/selection';
import { clear, h } from './dom';
import { icon } from './icons';

/**
 * Schema 14: the Install All / Clear All bar at the very top of both application catalogs (the
 * Deployment Builder and the Application Manager). `mutate` applies one structural change to the
 * selection the interface edits; `prefix` keeps the test ids of the two interfaces apart.
 */
export function bulkSelectBar(opts: { prefix: string; mutate: (fn: (sel: ApplicationsSelection) => void) => void; scope: string }) {
  const plan: BulkCatalogPlan = bulkCatalogPlan();
  const t = (id: string) => `${opts.prefix}-${id}`;
  const summary = h('div', { class: 'bulk-summary', 'data-testid': t('bulk-summary'), 'aria-live': 'polite' });
  const say = h('p', { class: 'desc bulk-result', 'data-testid': t('bulk-result'), 'aria-live': 'polite' });

  const installAll = h(
    'button',
    {
      type: 'button',
      class: 'btn primary',
      'data-action': t('install-all'),
      'data-testid': t('install-all'),
      title: `Select every eligible package in ${opts.scope}: automatic WinGet and Microsoft Store packages. Manual installs, hardware-specific tools and conflicting antivirus products are listed, not selected.`,
      onclick: () => {
        const ok = confirm(
          `Install All selects every eligible package in ${opts.scope}: ${plan.eligible.length} of ${plan.eligible.length + plan.held.length}.\n\n` +
            `Not selected: ${plan.held.length} (manual installs, hardware-specific tools, conflicting antivirus products). You can still tick them yourself, and untick anything afterwards.\n\n` +
            'A large installation takes hours and needs a lot of disk space; the summary below shows the details.',
        );
        if (!ok) return;
        let r = { added: 0, alreadySelected: 0 };
        opts.mutate((sel) => (r = selectAllEligible(sel, plan)));
        say.textContent = `Selected ${r.added} more package(s); ${r.alreadySelected} were already selected. ${plan.held.length} not selected (listed below).`;
      },
    },
    icon('check'),
    'Install All',
  );
  const clearAll = h(
    'button',
    {
      type: 'button',
      class: 'btn',
      'data-action': t('clear-all'),
      'data-testid': t('clear-all'),
      title: 'Deselect every application and profile (saved profiles are kept, just not ticked).',
      onclick: () => {
        if (!confirm('Clear the whole application selection? Every profile is unticked and every individual choice removed; saved profiles are kept.')) return;
        opts.mutate(clearAllSelection);
        say.textContent = 'Nothing is selected.';
      },
    },
    icon('x'),
    'Clear All',
  );

  const el = h(
    'section',
    { class: 'bulk-bar', 'data-testid': t('bulk-bar') },
    h('div', { class: 'bulk-actions' }, installAll, clearAll, h('span', { class: 'desc' }, `${plan.eligible.length} eligible packages in ${opts.scope}`)),
    say,
    summary,
  );

  // One collapsed panel whose closed height never changes, so ticking an app never moves the catalog below it.
  const panelTitle = h('summary', { 'data-testid': t('bulk-title') });
  const panelBody = h('div', { class: 'bulk-body' });
  const panel = h('details', { class: 'bulk-panel' }, panelTitle, panelBody);

  function sync(sel: ApplicationsSelection, r: SelectionResult = resolveSelection(sel)): void {
    const s = bulkSummary(sel, r, plan);
    clear(panelBody);
    if (!s.unique) {
      clear(summary);
      return;
    }
    if (panel.parentElement !== summary) summary.append(panel);
    panelTitle.textContent = `Installation summary: ${s.unique} unique package(s)${s.conflicts.length ? ', conflicts to resolve' : ''}`;
    const heldSelectedKeys = new Set(plan.held.filter((x) => x.reason === 'hardware' || x.reason === 'conflict').map((x) => entryKey(x.entry)));
    const incompatible = r.packages.filter((p) => heldSelectedKeys.has(p.key));
    const rows: (HTMLElement | null)[] = [
      h('li', {}, h('strong', {}, `${s.unique} unique package(s)`), ` will be installed with WinGet (deduplicated by source and identifier). Suggested application runtime limit: about ${s.runtimeHours} h of active work. The limit is not raised automatically; change it under Reliability if needed.`),
      s.mayNeedInteraction.length ? h('li', { 'data-testid': t('bulk-interaction') }, h('strong', {}, `${s.mayNeedInteraction.length} may need interaction: `), s.mayNeedInteraction.join(', '), '. They are attempted unattended and reported as needing a person if their installer asks.') : null,
      s.manual.length ? h('li', {}, h('strong', {}, `${s.manual.length} manual: `), s.manual.join(', '), '. Listed for follow-up, never reported as installed.') : null,
      s.securitySoftware.length ? h('li', { class: 'warn-text' }, h('strong', {}, 'Security software: '), s.securitySoftware.join(', '), '. Antivirus and anti-malware tools can slow or block other installers; keep at most one real-time product (Microsoft Defender steps aside for it).') : null,
      s.conflicts.length ? h('li', { class: 'err-text', 'data-testid': t('bulk-conflicts') }, h('strong', {}, 'Conflicts: '), s.conflicts.join(' ')) : null,
      s.large ? h('li', {}, h('strong', {}, 'Time and storage: '), `about 1–3 minutes per package once downloaded, plus restarts (${s.reboots} may ask for one); plan for tens of GB of free space for the installers and the installed programs. ${s.signIn} need an account sign-in after installation.`) : null,
    ];
    const heldList = (reason: HeldReason) => plan.held.filter((x) => x.reason === reason);
    panelBody.append(
      h('ul', { class: 'bulk-facts' }, rows.filter(Boolean)),
      h(
        'details',
        { class: 'bulk-held', 'data-testid': t('bulk-held') },
        h('summary', {}, `Not selected by Install All (${plan.held.length})`),
        (['conflict', 'hardware', 'manual', 'unresolved'] as HeldReason[]).filter((x) => heldList(x).length).map((x) =>
          h('div', {}, h('strong', {}, `${HELD_LABEL[x]}: `), heldList(x).map((y) => y.entry.displayName).join(', ')),
        ),
      ),
    );
    if (incompatible.length)
      panelBody.append(
        h(
            'button',
            {
              type: 'button',
              class: 'btn sm',
              'data-testid': t('remove-incompatible'),
              title: 'Deselects the hardware-specific tools and the conflicting antivirus products that are selected now.',
              onclick: () => opts.mutate((x) => incompatible.forEach((p) => removePackage(x, p.key))),
            },
            icon('x'),
            `Remove ${incompatible.length} hardware-specific or conflicting selection(s)`,
          ),
      );
  }
  return { el, sync };
}
