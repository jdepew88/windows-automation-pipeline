import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { parseXml } from '../../engine/xml/parse';
import { UPSTREAM_RESOURCES } from '../../engine/resources/upstream';
import { HKLM_POLICIES, HKU_DEFAULT, regAdd } from '../shared';

const ADVANCED = `${HKU_DEFAULT}\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced`;
const SEARCH_VALUES = { hide: 0, icon: 1, box: 2, label: 3 } as const;

const EMPTY_TASKBAR_LAYOUT = `<LayoutModificationTemplate xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification" xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout" xmlns:start="http://schemas.microsoft.com/Start/2014/StartLayout" xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout" Version="1">
	<CustomTaskbarLayoutCollection PinListPlacement="Replace">
		<defaultlayout:TaskbarLayout>
			<taskbar:TaskbarPinList>
				<taskbar:DesktopApp DesktopApplicationLinkPath="#leaveempty" />
			</taskbar:TaskbarPinList>
		</defaultlayout:TaskbarLayout>
	</CustomTaskbarLayoutCollection>
</LayoutModificationTemplate>`;

export const settings: SettingDef[] = [
  {
    path: 'taskbar.leftAlign',
    section: 'taskbar',
    label: 'Left-align taskbar icons',
    control: 'checkbox',
    description: '',
    applicability: 'Windows 11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\TaskbarAl = 0`,
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'taskbar.search',
    section: 'taskbar',
    label: 'Taskbar search',
    control: 'radio',
    choices: [
      { value: 'icon', label: 'Search icon only (owner default)' },
      { value: 'box', label: 'Search box (Windows default)' },
      { value: 'label', label: 'Search icon and label' },
      { value: 'hide', label: 'Hide' },
    ],
    description: '',
    applicability: 'Windows 11',
    stages: ['userOnce'],
    mapping: 'UserOnce.ps1: HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Search\\SearchboxTaskbarMode = 0|1|2|3; restart Explorer',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'taskbar.hideTaskView',
    section: 'taskbar',
    label: 'Hide the Task View button',
    control: 'checkbox',
    description: 'Owner default keeps Task View visible.',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\ShowTaskViewButton = 0`,
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'taskbar.disableWidgets',
    section: 'taskbar',
    label: 'Disable Widgets',
    control: 'checkbox',
    description: 'Removes the Widgets board and taskbar button. The obsolete Chat button no longer exists on current builds, so nothing is done for it.',
    applicability: 'Windows 11',
    stages: ['specialize'],
    mapping: `${HKLM_POLICIES}\\Dsh\\AllowNewsAndInterests = 0`,
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'taskbar.showAllTrayIcons',
    section: 'taskbar',
    label: 'Always show all notification-area icons',
    control: 'checkbox',
    description: 'On Windows 11 this uses a recurring logon task, because there is no static setting.',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: 'ShowAllTrayIcons.ps1/.xml (upstream): EnableAutoTray=0 on Windows 10; scheduled task promoting NotifyIconSettings on Windows 11',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'taskbar.icons',
    section: 'taskbar',
    label: 'Pinned taskbar icons',
    control: 'radio',
    choices: [
      { value: 'default', label: 'Windows default pins' },
      { value: 'empty', label: 'Remove all pinned icons (owner default)' },
      { value: 'custom', label: 'Custom pinned icons (TaskbarLayoutModification.xml)' },
    ],
    description:
      'Which apps are pinned to the taskbar for new users. Unpinning never uninstalls an app or removes a Windows component; File Explorer, Start and search keep working. A custom layout uses the Windows 11 CustomTaskbarLayoutCollection format with PinListPlacement="Replace".',
    applicability: 'Windows 11',
    stages: ['specialize', 'defaultUser', 'userOnce'],
    mapping: 'TaskbarLayoutModification.xml via StartLayoutFile/LockedStartLayout policy, unlocked after first logon by the UnlockStartLayout task (upstream)',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'taskbar.customLayoutXml',
    section: 'taskbar',
    label: 'Custom taskbar layout XML',
    control: 'textarea',
    description:
      'A LayoutModificationTemplate with a CustomTaskbarLayoutCollection (taskbar:DesktopApp DesktopApplicationLinkPath or DesktopApplicationID, taskbar:UWA AppUserModelID). An app that is not installed is skipped by Windows.',
    applicability: 'Windows 11',
    risk: 'Windows ignores a layout it cannot read; check the XML on a test computer first.',
    stages: ['specialize', 'defaultUser', 'userOnce'],
    mapping: 'TaskbarLayoutModification.xml (the text below) via the same StartLayoutFile/LockedStartLayout policy as the empty layout, unlocked after first logon',
    advanced: true,
    visibleWhen: (p) => p.taskbar.icons === 'custom',
    placeholder: '<LayoutModificationTemplate ...><CustomTaskbarLayoutCollection PinListPlacement="Replace">...',
    verification: 'documented',
  },
];

export function validate(p: Profile, issues: Issue[]): void {
  if (p.taskbar.icons !== 'custom') return;
  const xml = p.taskbar.customLayoutXml.trim();
  if (!xml) {
    issues.push({ severity: 'error', path: 'taskbar.customLayoutXml', message: 'Enter the custom taskbar layout XML, or choose the empty or Windows default layout.' });
    return;
  }
  if (!/<LayoutModificationTemplate[\s>]/.test(xml) || !/CustomTaskbarLayoutCollection/.test(xml) || !/TaskbarPinList/.test(xml)) {
    issues.push({ severity: 'error', path: 'taskbar.customLayoutXml', message: 'The custom taskbar layout must be a LayoutModificationTemplate with a CustomTaskbarLayoutCollection and a TaskbarPinList.' });
  }
  const parsed = parseXml(xml);
  if (parsed.errors.length) issues.push({ severity: 'error', path: 'taskbar.customLayoutXml', message: `The custom taskbar layout is not well-formed XML: ${parsed.errors[0]}` });
}

export function modify(ctx: GenContext): void {
  const t = ctx.profile.taskbar;

  if (t.icons === 'empty' || t.icons === 'custom') {
    // Upstream SetTaskbarIcons: locked layout applied to new users, unlocked by an event-triggered task.
    const path = ctx.embedFile('TaskbarLayoutModification.xml', t.icons === 'custom' ? t.customLayoutXml.trim() : EMPTY_TASKBAR_LAYOUT);
    ctx.seq.specialize.append(`${regAdd(`${HKLM_POLICIES}\\Windows\\CloudContent`, 'DisableCloudOptimizedContent', 1)}
[System.Diagnostics.EventLog]::CreateEventSource( 'UnattendGenerator', 'Application' );`);
    ctx.seq.defaultUser.append(`${regAdd(`${HKU_DEFAULT}\\Software\\Policies\\Microsoft\\Windows\\Explorer`, 'StartLayoutFile', path, 'REG_SZ')}
${regAdd(`${HKU_DEFAULT}\\Software\\Policies\\Microsoft\\Windows\\Explorer`, 'LockedStartLayout', 1)}`);
    ctx.embedFile('UnlockStartLayout.vbs', UPSTREAM_RESOURCES['UnlockStartLayout.vbs']);
    const task = ctx.embedFile('UnlockStartLayout.xml', UPSTREAM_RESOURCES['UnlockStartLayout.xml']);
    ctx.seq.specialize.append(`Register-ScheduledTask -TaskName 'UnlockStartLayout' -Xml $( Get-Content -LiteralPath '${task}' -Raw );`);
    ctx.seq.userOnce.append(
      `[System.Diagnostics.EventLog]::WriteEntry( 'UnattendGenerator', "User '$env:USERNAME' has requested to unlock the Start menu layout.", [System.Diagnostics.EventLogEntryType]::Information, 1 );`,
    );
  }

  if (t.showAllTrayIcons) {
    ctx.seq.defaultUser.append(UPSTREAM_RESOURCES['ShowAllTrayIcons.ps1']);
    ctx.embedFile('ShowAllTrayIcons.xml', UPSTREAM_RESOURCES['ShowAllTrayIcons.xml']);
  }
  if (t.hideTaskView) ctx.seq.defaultUser.append(regAdd(ADVANCED, 'ShowTaskViewButton', 0));
  if (t.disableWidgets) ctx.seq.specialize.append(regAdd(`${HKLM_POLICIES}\\Dsh`, 'AllowNewsAndInterests', 0));
  if (t.leftAlign) ctx.seq.defaultUser.append(regAdd(ADVANCED, 'TaskbarAl', 0));
}

/** Search mode is applied per user (upstream order: after Edge settings). */
export function modifySearch(ctx: GenContext): void {
  const mode = ctx.profile.taskbar.search;
  if (mode !== 'box') {
    ctx.seq.userOnce.append(
      `Set-ItemProperty -LiteralPath 'Registry::HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Search' -Name 'SearchboxTaskbarMode' -Type 'DWord' -Value ${SEARCH_VALUES[mode]};`,
    );
    ctx.seq.userOnce.requestExplorerRestart();
  }
}
