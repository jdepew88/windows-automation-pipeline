import type { SectionId } from '../engine/settings/types';
import type { IconName } from './icons';

/**
 * Presentation-only layout: sidebar grouping, icons and the cards that group related settings on
 * each page. Nothing here changes a setting, its value or what is generated.
 */

export type PageId = SectionId | 'deployment' | 'review';

export interface NavItem {
  /** Element id the link targets: a page (`section-<id>`) or an anchor inside one. */
  target: string;
  page: PageId;
  label: string;
  icon: IconName;
}

const page = (id: PageId, label: string, icon: IconName): NavItem => ({ target: `section-${id}`, page: id, label, icon });

export const NAV_GROUPS: { title: string; items: NavItem[] }[] = [
  {
    title: 'Windows Setup',
    items: [page('setup', 'Setup, region & edition', 'gear'), page('accounts', 'Account & computer name', 'user')],
  },
  {
    title: 'Configuration',
    items: [
      page('security', 'Security', 'shield'),
      page('privacy', 'Privacy', 'lock'),
      page('updates', 'Windows Update', 'refresh'),
      page('windowsUpdate', 'Update automation', 'cloudDown'),
      page('drivers', 'Hardware & Drivers', 'chip'),
      page('system', 'System tweaks', 'sliders'),
      page('explorer', 'File Explorer', 'folder'),
      page('taskbar', 'Taskbar', 'taskbar'),
      page('desktop', 'Desktop', 'monitor'),
      page('start', 'Start menu', 'grid'),
      page('personalization', 'Personalization', 'palette'),
      page('bloatware', 'App removal', 'trash'),
      page('virtualization', 'Virtualization', 'server'),
      page('wifi', 'Wi-Fi', 'wifi'),
    ],
  },
  {
    title: 'Application Provisioning',
    items: [
      page('office', 'Microsoft Office Deployment', 'fileCode'),
      page('applications', 'WinGet applications', 'package'),
      { target: 'app-profiles', page: 'applications', label: 'Application profiles', icon: 'layers' },
      { target: 'app-devices', page: 'applications', label: 'Mobile devices', icon: 'laptop' },
      page('additionalSoftware', 'Additional Software', 'boxPlus'),
      page('migration', 'Backup & Restore', 'archive'),
    ],
  },
  {
    title: 'Automation & Output',
    items: [
      page('scripts', 'Custom scripts', 'terminal'),
      page('advancedXml', 'XML components', 'code'),
      page('output', 'Output', 'file'),
      page('deferred', 'Later milestones', 'clock'),
      page('health', 'Verification & Health', 'shieldCheck'),
      page('deployment', 'Deployment package', 'usb'),
      { target: 'usb-prep', page: 'deployment', label: 'Prepare Your Windows Installation USB', icon: 'usb' },
      { target: 'deployment-assets', page: 'review', label: 'Deployment assets', icon: 'archive' },
      page('review', 'Review & download', 'download'),
    ],
  },
];

export const PAGE_ICONS: Record<PageId, IconName> = Object.fromEntries(
  NAV_GROUPS.flatMap((g) => g.items.filter((i) => i.target === `section-${i.page}`).map((i) => [i.page, i.icon])),
) as Record<PageId, IconName>;

export interface FieldGroup {
  title: string;
  description?: string;
  paths: string[];
}

/**
 * Cards per page. Sections not listed render as one card. Every setting of a listed section must
 * belong to exactly one group (checked by tests/unit/ui-layout.test.ts).
 */
export const FIELD_GROUPS: Partial<Record<SectionId, FieldGroup[]>> = {
  start: [
    { title: 'Pins, folders and recent activity', paths: ['start.pinsMode', 'start.pinsJson', 'start.allAppsView', 'start.foldersMode', 'start.folders', 'start.hideRecommendations', 'start.hideRecentFiles', 'start.hideRecentlyAddedApps', 'start.suppressNewAppLabels', 'start.hideMostUsedApps', 'start.hideRecommendedSection'] },
    {
      title: 'Start Menu Organizer',
      description: 'Remove unnecessary Start menu shortcuts, flatten redundant folders, and optionally organize applications into logical categories. Installed applications and their files are not removed.',
      paths: ['startMenuOrganizer.enabled', 'startMenuOrganizer.mode', 'startMenuOrganizer.grouping', 'startMenuOrganizer.removeUninstallers', 'startMenuOrganizer.removeDocumentation', 'startMenuOrganizer.removeWebsiteLinks', 'startMenuOrganizer.removePromotional', 'startMenuOrganizer.removeLicenseReadme', 'startMenuOrganizer.removeReleaseNotes', 'startMenuOrganizer.removeDuplicates', 'startMenuOrganizer.flattenSingleAppFolders', 'startMenuOrganizer.flattenPublisherFolders', 'startMenuOrganizer.removeEmptyFolders', 'startMenuOrganizer.preserveCollections', 'startMenuOrganizer.simplifyNames', 'startMenuOrganizer.removePublisherPrefixes', 'startMenuOrganizer.aggressiveCleanup', 'startMenuOrganizer.sortPrefix', 'startMenuOrganizer.categoryNames'],
    },
    {
      title: 'Startup applications',
      description: 'Ordinary applications no longer start automatically with Windows; essential ones stay. Nothing is deleted: re-enable any app in Settings › Apps › Startup.',
      paths: ['startupCleanup.enabled', 'startupCleanup.exceptions'],
    },
  ],
  setup: [
    { title: 'Windows system drive', description: 'The label of the drive Windows is installed on. Nothing is formatted or repartitioned.', paths: ['system.systemDriveLabel'] },
    { title: 'Edition & product key', paths: ['setup.editionMode', 'setup.editionId', 'setup.customProductKey', 'setup.bypassTpmCheck', 'setup.bypassCpuCheck', 'setup.bypassSecureBootCheck'] },
    { title: 'Drive encryption', description: 'Independent of the hardware-check bypasses above. Nothing is encrypted during deployment.', paths: ['setup.bitLockerWithoutTpm'] },
    {
      title: 'Language, region & time',
      paths: ['setup.languageMode', 'setup.imageLanguage', 'setup.userLocale', 'setup.keyboard', 'setup.geoLocation', 'setup.timeZoneMode', 'setup.timeZone'],
    },
    { title: 'Out-of-box experience (OOBE)', description: 'The local account (Account & computer name) does not depend on the network; this lets setup continue without one.', paths: ['setup.bypassNetworkCheck'] },
    { title: 'Disk & hardware', paths: ['setup.diskMode', 'setup.processorArchitectures'] },
    { title: 'Setup behaviour', paths: ['setup.useConfigurationSet', 'setup.useNarrator', 'setup.hidePowerShellWindows', 'setup.showSetupStatus', 'setup.keepSensitiveFiles'] },
  ],
  accounts: [
    {
      title: 'Device',
      description: 'The device type and touchscreen suggest the computer name and the device recommendations. They are separate: a laptop can have a touchscreen.',
      paths: ['accounts.deviceType', 'accounts.touchscreen'],
    },
    {
      title: 'Local account',
      description: 'The standard deployment creates a local Windows account: no Microsoft account, and no Internet connection needed for the account.',
      paths: [
        'accounts.accountMode',
        'accounts.personName',
        'accounts.usernameMode',
        'accounts.customUsername',
        'accounts.accountGroup',
        'accounts.noInitialPassword',
        'accounts.password',
        'accounts.obscurePasswords',
        'accounts.hideOnlineAccountScreens',
      ],
    },
    { title: 'Sign-in', paths: ['accounts.autoLogon'] },
    { title: 'Computer name', paths: ['accounts.computerNameMode', 'accounts.customComputerName'] },
    {
      title: 'Lockout & password policy',
      paths: ['accounts.lockoutMode', 'accounts.lockoutThreshold', 'accounts.lockoutDuration', 'accounts.lockoutWindow', 'accounts.passwordExpirationMode', 'accounts.maxPasswordAge'],
    },
  ],
  security: [
    { title: 'User Account Control', paths: ['security.uacLevel'] },
    { title: 'Protection & recovery', paths: ['security.systemRestore', 'security.disableSmartScreen', 'security.disableSmartAppControl', 'security.preventDeviceEncryption'] },
    { title: 'Access & auditing', paths: ['security.enableRemoteDesktop', 'security.processAudit', 'security.disableInsiderBuilds', 'security.appLockerMode', 'security.appLockerPolicyXml'] },
  ],
  privacy: [
    { title: 'Setup screens', paths: ['privacy.expressSettings'] },
    { title: 'Diagnostic data', paths: ['privacy.diagnosticData', 'privacy.disableTailoredExperiences', 'privacy.disableInkingTypingCollection'] },
    { title: 'Advertising & suggestions', paths: ['privacy.disableAdvertisingId', 'privacy.disableAppSuggestions', 'privacy.disableBingResults'] },
    { title: 'Location & AI features', paths: ['privacy.disableLocation', 'privacy.disableCopilot', 'privacy.disableRecall'] },
    { title: 'Search & activity history', description: 'Part of "Disable Windows recent activity everywhere" above.', paths: ['privacy.disableSearchHistory', 'privacy.disableActivityHistory'] },
  ],
  windowsUpdate: [
    {
      title: 'Automation',
      description: 'A scheduled task installs updates after the first sign-in, restarts when needed and resumes until nothing applicable remains.',
      paths: ['windowsUpdate.enabled', 'windowsUpdate.lifecycle', 'windowsUpdate.recheckIntervalHours'],
    },
    {
      title: 'What to install',
      description: 'Drivers and feature updates change the most on a new installation. Driver inclusion must agree with the Windows Update policy page.',
      paths: ['windowsUpdate.drivers', 'windowsUpdate.featureUpdates', 'windowsUpdate.optionalUpdates', 'windowsUpdate.previewUpdates', 'windowsUpdate.microsoftUpdate', 'windowsUpdate.excludedKbs'],
    },
    {
      title: 'Restarts',
      description: 'Restarts are scheduled only while holding the shared install lock, so they never interrupt an application installation.',
      paths: ['windowsUpdate.maxReboots', 'windowsUpdate.rebootWarningSeconds'],
    },
    {
      title: 'Network',
      description: 'Without a connection the engine waits this long at each start, then retries at the next start or within the hour. It ends as Offline only if no network appears before the runtime limit.',
      paths: ['windowsUpdate.networkWaitMinutes'],
    },
    {
      title: 'Retries & limits',
      description: 'These limits stop an unattended run from looping. Updates that keep failing are given up and reported.',
      paths: ['windowsUpdate.maxAttemptsPerUpdate', 'windowsUpdate.maxRuntimeHours', 'windowsUpdate.confirmationScans'],
    },
    { title: 'Recovery', paths: ['windowsUpdate.resetComponentsOnce'] },
  ],
  applications: [
    { title: 'Provisioning', paths: ['applications.enabled'] },
    { title: '', paths: ['applications.selection'] },
    {
      title: 'Coordination & restarts',
      description: 'Applications install one at a time, as the signed-in user: by default while Windows Update continues (once its servicing prerequisites and missing drivers are handled), sharing one install lock so installers and Windows servicing never overlap.',
      paths: ['applications.coordination', 'applications.waitForUpdatesHours', 'applications.restartPolicy', 'applications.maxReboots', 'applications.rebootWarningSeconds'],
    },
    {
      title: 'WinGet availability',
      description: 'WinGet ships with App Installer and is not supported as SYSTEM, so the engine runs as the signed-in user.',
      paths: ['applications.registerAppInstaller', 'applications.onlineRepair'],
    },
    {
      title: 'Reliability & recovery',
      description:
        'Progress is saved after every step, so restarts, power loss and lost connections never repeat finished work. Temporary failures are retried with a growing wait; what still fails can be retried later with the recovery tool without reinstalling Windows.',
      paths: ['applications.recovery.automaticRetry', 'applications.maxAttemptsPerPackage', 'applications.recovery.continueAfterFailure', 'applications.recovery.includeRecoveryTool'],
    },
    {
      title: 'Limits',
      paths: ['applications.packageTimeoutMinutes', 'applications.networkWaitMinutes', 'applications.maxRuntimeHours'],
    },
    {
      title: 'Download-first installation',
      description:
        'Installers are downloaded and verified ahead, several at a time, then installed one at a time by "winget install" using the verified download. Faster on large selections; WinGet still decides how every installer runs.',
      paths: [
        'applications.downloadFirst.enabled',
        'applications.downloadFirst.prefetchDuringUpdates',
        'applications.downloadFirst.installFromCache',
        'applications.downloadFirst.concurrentDownloads',
        'applications.downloadFirst.maxCacheGB',
        'applications.downloadFirst.reserveFreeGB',
        'applications.downloadFirst.downloadTimeoutMinutes',
      ],
    },
  ],
  office: [
    {
      title: 'Microsoft Office',
      description: 'Optional, volume licensed. Installed after the applications and verified; it is never part of an application profile.',
      paths: ['office.product', 'office.removeMsiOffice', 'office.excludeOneNote'],
    },
    {
      title: 'Activation',
      description: 'Separate from choosing the product, at the very end of the deployment. Windows and Office are independent; nothing is activated unless chosen here.',
      paths: ['activation.windows', 'activation.windowsMethod', 'activation.windowsKmsHost', 'activation.office', 'activation.officeMethod', 'activation.officeKmsHost'],
    },
  ],
  migration: [
    {
      title: '1. Inventory the existing computer',
      description: 'The collector runs locally on the existing computer. It only reads; nothing is installed, removed or uploaded.',
      paths: ['migration.source'],
    },
    { title: '2. Review and create a profile', paths: ['migration.decisions', 'migration.followUps'] },
    {
      title: '3. Settings backup & restore (optional)',
      description: 'Supported settings are restored after their applications are installed. Passwords, tokens, keys and browser profiles are never part of a backup.',
      paths: ['migration.backup', 'migration.settings'],
    },
    { title: '4. Deployment', paths: ['migration.enabled'] },
  ],
  drivers: [
    {
      title: 'Driver provisioning',
      description:
        'Detected on the installed computer, not here. Working drivers are always kept; a newer version alone never replaces one, and a working driver is never downgraded. BIOS and firmware updates are never automated.',
      paths: ['drivers.enabled', 'drivers.useWindowsUpdate', 'drivers.resolveMissing', 'drivers.reportUnresolved', 'drivers.optionalReplacements', 'drivers.networkBootstrap', 'drivers.maxReboots'],
    },
    { title: 'Before installation: hardware of the target computer (optional)', paths: ['drivers.hardware'] },
    {
      title: 'Offline and Setup-critical drivers',
      description: 'For computers without a network during installation, and for storage controllers Windows Setup must load before it can see the disk.',
      paths: ['drivers.includeOfflinePackages', 'drivers.bundle'],
    },
    { title: 'Verified packages & approvals', paths: ['drivers.verifiedPackages', 'drivers.approvals'] },
    {
      title: 'Display scaling (after the graphics drivers)',
      description: 'Measured on the installed computer at the end of the deployment, after the drivers and their restarts. The native resolution is always kept.',
      paths: ['display.optimizeScaling', 'display.rule', 'display.fixedPercent'],
    },
  ],
  health: [
    {
      title: 'Final verification',
      description: 'Read-only. The integrity of the results and the security checks (antivirus, firewall, account rights) always run and cannot be turned off.',
      paths: ['health.enabled', 'health.openReportAfterDeployment', 'health.networkRequirement', 'health.keepHistory', 'health.storageObservations'],
    },
    { title: 'Reports', paths: ['health.technicianReport', 'health.customerReport', 'health.customerNotes'] },
    { title: 'What may be missing at delivery', paths: ['health.optionalApps'] },
    {
      title: 'Following the deployment',
      description: 'The Deployment Progress window opens by itself at every sign-in while the deployment runs (refreshing every 7 seconds). The monitor shows the same status in a browser.',
      paths: ['monitoring.enabled', 'monitoring.lanAccess', 'monitoring.port'],
    },
  ],
  system: [
    { title: 'During the deployment', paths: ['system.preventSleepDuringDeployment'] },
    { title: 'Startup & sign-in', paths: ['system.disableFastStartup', 'system.disableAutomaticRestartSignOn', 'system.deleteWindowsOld'] },
    { title: 'PowerShell', paths: ['system.powerShellExecutionPolicy'] },
    { title: 'File system', paths: ['system.hardenSystemDriveAcl', 'system.enableLongPaths', 'system.deleteJunctions', 'system.disableLastAccess'] },
    { title: 'Hardware & input', paths: ['system.disableWpbt', 'system.preventDeviceApps', 'system.disablePointerPrecision'] },
    { title: 'Microsoft Edge', paths: ['system.hideEdgeFirstRun', 'system.disableEdgeStartupBoost', 'system.makeEdgeUninstallable'] },
    { title: 'Sounds & error reporting', paths: ['system.disableErrorReporting', 'system.turnOffSystemSounds'] },
    {
      title: 'Printers & peripherals',
      description: 'Virtual printers and optional printing components only: physical, shared and network printers, the Print Spooler and the core printing feature are never touched. Done at the end of the deployment (after Office and the applications) and verified.',
      paths: ['system.removePrintToPdf', 'system.removeXpsWriter', 'system.removeOneNotePrinter', 'system.printFeatures.internetPrinting', 'system.printFeatures.lpdService', 'system.printFeatures.lprPortMonitor', 'system.printFeatures.faxAndScan'],
    },
    {
      title: 'Windows optional features',
      description: 'Turned on or off with Windows servicing (nothing is deleted) and verified; a feature this Windows build does not have is reported, not treated as a failure.',
      paths: ['system.optionalFeatures.virtualMachinePlatform', 'system.optionalFeatures.windowsSubsystemForLinux', 'system.optionalFeatures.remoteDifferentialCompression', 'system.optionalFeatures.smbDirect', 'system.optionalFeatures.workFoldersClient', 'system.optionalFeatures.netFx3'],
    },
  ],
  explorer: [
    { title: 'Files & folders', paths: ['explorer.showFileExtensions', 'explorer.hiddenFiles', 'explorer.launchToThisPC'] },
    { title: 'Menus & overlays', paths: ['explorer.classicContextMenu', 'explorer.hideInfoTip', 'explorer.removeShortcutArrows', 'explorer.showEndTask'] },
    { title: 'Recent items', paths: ['explorer.hideRecentInHome', 'explorer.hideFrequentFolders'] },
    { title: 'Folder views', paths: ['explorer.disableAutoGrouping', 'explorer.disableFolderTypeDiscovery'] },
  ],
  taskbar: [
    { title: 'Layout', paths: ['taskbar.leftAlign', 'taskbar.search', 'taskbar.hideTaskView', 'taskbar.disableWidgets'] },
    { title: 'Icons', paths: ['taskbar.showAllTrayIcons', 'taskbar.icons', 'taskbar.customLayoutXml'] },
  ],
  wifi: [
    { title: 'Connection during setup', paths: ['wifi.connection', 'wifi.mode'] },
    { title: 'Network details', paths: ['wifi.ssid', 'wifi.authentication', 'wifi.password', 'wifi.passwordConfirm', 'wifi.nonBroadcast', 'wifi.connectAutomatically', 'wifi.profileXml'] },
  ],
  scripts: [
    { title: 'FirstLogon', paths: ['scripts.firstLogon'] },
    { title: 'Other stages', paths: ['scripts.system', 'scripts.defaultUser', 'scripts.userOnce', 'scripts.restartExplorer'] },
  ],
};
