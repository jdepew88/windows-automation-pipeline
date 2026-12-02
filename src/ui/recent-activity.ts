import type { Store } from './store';
import { h } from './dom';
import { RECENT_ACTIVITY_SETTINGS, recentActivityExceptions, recentActivityState, setRecentActivity } from '../engine/recent-activity';

/**
 * Schema 14: "Disable Windows recent activity everywhere", the master preference on the Privacy page
 * (and in Quick Deployment). Checked when every recent-activity setting is on, mixed when only some
 * are; ticking it turns them all on, unticking all off. The individual settings stay where they are
 * (Start menu, File Explorer, Privacy) for exceptions.
 */
export function recentActivityMaster(store: Store, testId = 'recent-activity-master'): { el: HTMLElement; sync: () => void } {
  const box = h('input', { type: 'checkbox', id: `${testId}-input`, 'data-testid': testId }) as HTMLInputElement;
  const status = h('p', { class: 'desc', 'data-testid': `${testId}-status` });
  box.addEventListener('change', () => store.update((p) => setRecentActivity(p, box.checked), true));
  const el = h(
    'section',
    { class: 'group-card recent-master' },
    h('header', { class: 'group-head' }, h('h3', {}, 'Recent activity')),
    h(
      'div',
      { class: 'group-body' },
      h(
        'div',
        { class: 'field' },
        h('div', { class: 'check' }, box, h('label', { for: `${testId}-input` }, h('strong', {}, 'Disable Windows recent activity everywhere'))),
        h(
          'p',
          { class: 'desc' },
          'Windows should not advertise what a person recently opened, searched for or used. This turns off: ',
          RECENT_ACTIVITY_SETTINGS.map((s) => s.label).join('; '),
          '. Saved files, documents, browser history and shortcuts are never deleted. Each setting can still be changed on its own (Start menu, File Explorer and Privacy pages).',
        ),
        status,
      ),
    ),
  );
  const sync = () => {
    const p = store.get();
    const state = recentActivityState(p);
    box.checked = state === 'all';
    box.indeterminate = state === 'some';
    status.textContent = state === 'all' ? 'On: every recent-activity surface is off.' : state === 'none' ? 'Off: Windows shows its recent activity as usual.' : `Mixed: still shown: ${recentActivityExceptions(p).join(', ')}.`;
  };
  store.subscribe(sync);
  sync();
  return { el, sync };
}
