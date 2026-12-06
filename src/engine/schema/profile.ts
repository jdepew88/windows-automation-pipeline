import { z } from 'zod';
import { AdditionalSoftwareSchema, ApplicationsSchema } from './applications';
import { MigrationSchema } from './migration';
import { DriversSchema } from './drivers';
import { HealthSchema } from './health';

/**
 * The typed deployment profile. One flat object per section; "mode" fields choose between
 * alternatives while sibling fields keep their values, so switching modes (or Basic/Advanced views)
 * never discards user input.
 *
 * Bump {@link SCHEMA_VERSION} and add a migration in `migrations.ts` for any breaking change.
 */
export const SCHEMA_VERSION = 20;

export const ScriptTypeSchema = z.enum(['ps1', 'cmd', 'reg', 'vbs']);
export type ScriptType = z.infer<typeof ScriptTypeSchema>;

export const ScriptPhaseSchema = z.enum(['system', 'defaultUser', 'firstLogon', 'userOnce']);
export type ScriptPhase = z.infer<typeof ScriptPhaseSchema>;

export const ScriptSchema = z
  .object({
    id: z.string().min(1).max(64),
    name: z.string().max(100),
    type: ScriptTypeSchema,
    enabled: z.boolean(),
    content: z.string().max(200_000),
  })
  .strict();
export type Script = z.infer<typeof ScriptSchema>;

export const PassSchema = z.enum(['offlineServicing', 'windowsPE', 'generalize', 'specialize', 'auditSystem', 'auditUser', 'oobeSystem']);
export type Pass = z.infer<typeof PassSchema>;

export const ComponentEntrySchema = z
  .object({
    id: z.string().min(1).max(64),
    enabled: z.boolean(),
    component: z.string().max(200),
    pass: PassSchema,
    markup: z.string().max(200_000),
  })
  .strict();
export type ComponentEntry = z.infer<typeof ComponentEntrySchema>;

export const ArchitectureSchema = z.enum(['x86', 'amd64', 'arm64']);
export type Architecture = z.infer<typeof ArchitectureSchema>;

export const BloatwareActionSchema = z.enum(['keep', 'remove', 'untouched']);
export type BloatwareAction = z.infer<typeof BloatwareActionSchema>;

const bool = z.boolean();

/** Schema 15: what the deployment does with a Windows optional feature (unchanged = never touched). */
export const FeatureActionSchema = z.enum(['unchanged', 'enable', 'disable']);
export type FeatureAction = z.infer<typeof FeatureActionSchema>;

/** Schema 9: Office LTSC volume-licensed products this builder can install (or none). */
export const OFFICE_PRODUCTS = ['none', 'ltsc2021Standard', 'ltsc2021ProPlus', 'ltsc2024Standard', 'ltsc2024ProPlus'] as const;
export const OfficeProductSchema = z.enum(OFFICE_PRODUCTS);
export type OfficeProduct = z.infer<typeof OfficeProductSchema>;

/**
 * Schema 9: what the activation stage does for one product.
 *   none       nothing (default)
 *   microsoft  Microsoft licensing: digital license, product key, KMS or Active Directory
 *   manual     the technician activates by other means and confirms; WDB only checks the result
 */
export const ActivationActionSchema = z.enum(['none', 'microsoft', 'manual']);
export type ActivationAction = z.infer<typeof ActivationActionSchema>;

/** A KMS host name or IPv4 address with an optional port; empty = DNS auto-discovery. */
export const KmsHostSchema = z
  .string()
  .max(253)
  .regex(/^$|^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(:[0-9]{1,5})?$/, 'Use a host name or IPv4 address, optionally with :port.');

export const ProfileSchema = z
  .object({
    schemaVersion: z.literal(SCHEMA_VERSION),
    profileName: z.string().max(100),
    /**
     * Schema 12: secrets a profile export left out (the reusable profile in the ZIP, or an export
     * without passwords). The importer lists them, and validation asks for them again, so an
     * imported profile never silently becomes an account without its password.
     */
    redactedSecrets: z.array(z.enum(['accounts.password', 'wifi.password', 'wifi.profileXml'])).max(3).optional(),

    setup: z
      .object({
        languageMode: z.enum(['unattended', 'interactive']),
        imageLanguage: z.string(),
        userLocale: z.string(),
        keyboard: z.string(),
        geoLocation: z.string(),
        editionMode: z.enum(['genericKey', 'interactive', 'firmware', 'customKey']),
        editionId: z.string(),
        customProductKey: z.string().max(29),
        /** Windows PE disk selection is always interactive in this project; no other value is accepted. */
        diskMode: z.literal('interactive'),
        /** Windows 11 Setup LabConfig bypasses, one per check (schema version 7). */
        bypassTpmCheck: bool,
        bypassCpuCheck: bool,
        bypassSecureBootCheck: bool,
        /**
         * Schema 19: the BitLocker Group Policy "Require additional authentication at startup" enabled with
         * "Allow BitLocker without a compatible TPM" (HKLM\SOFTWARE\Policies\Microsoft\FVE). Independent of the TPM
         * bypass; never encrypts, never touches the TPM or existing protectors.
         */
        bitLockerWithoutTpm: bool,
        bypassNetworkCheck: bool,
        processorArchitectures: z.array(ArchitectureSchema),
        timeZoneMode: z.enum(['implicit', 'explicit']),
        timeZone: z.string(),
        useConfigurationSet: bool,
        useNarrator: bool,
        hidePowerShellWindows: bool,
        /** Schema 15: the setup windows say what WDB is doing (activity, step, elapsed time) instead of a percentage. */
        showSetupStatus: bool,
        keepSensitiveFiles: bool,
      })
      .strict(),

    accounts: z
      .object({
        accountMode: z.enum(['unattendedLocal', 'interactiveLocal', 'interactiveMicrosoft']),
        personName: z.string().max(64),
        usernameMode: z.enum(['derived', 'custom']),
        customUsername: z.string().max(64),
        accountGroup: z.enum(['Administrators', 'Users']),
        password: z.string().max(127),
        /** Create the account without a password: no Password value, and no persistent automatic sign-in. */
        noInitialPassword: bool,
        /**
         * Schema 12: deploymentOnly (the factory default) signs in automatically while the deployment
         * runs (Windows Setup's counted AutoLogon) and is switched off when the deployment finishes or
         * is abandoned.
         */
        autoLogon: z.enum(['deploymentOnly', 'persistent', 'firstLogonOnly', 'none']),
        obscurePasswords: bool,
        hideOnlineAccountScreens: bool,
        /** Schema 12: serial = the suggested name, shortened, plus the end of the BIOS serial number (one package, many computers). */
        computerNameMode: z.enum(['derived', 'custom', 'random', 'serial']),
        customComputerName: z.string().max(64),
        /** Schema 12: the kind of computer; it suggests the computer name and the device recommendations. unspecified = profiles from before schema 12. */
        deviceType: z.enum(['unspecified', 'desktop', 'laptop', 'tablet']),
        /** Schema 12: separate from the device type (a laptop or a desktop monitor can be a touchscreen). */
        touchscreen: z.enum(['unspecified', 'yes', 'no']),
        lockoutMode: z.enum(['default', 'disabled', 'custom']),
        lockoutThreshold: z.number().int(),
        lockoutDuration: z.number().int(),
        lockoutWindow: z.number().int(),
        passwordExpirationMode: z.enum(['default', 'unlimited', 'custom']),
        maxPasswordAge: z.number().int(),
      })
      .strict(),

    security: z
      .object({
        uacLevel: z.enum(['alwaysNotify', 'windowsDefault', 'noDim', 'neverNotify', 'disabled']),
        disableSmartScreen: bool,
        disableSmartAppControl: bool,
        systemRestore: z.enum(['windowsDefault', 'enable', 'disable']),
        preventDeviceEncryption: bool,
        enableRemoteDesktop: bool,
        processAudit: z.enum(['disabled', 'enabled', 'enabledWithCommandLine']),
        disableInsiderBuilds: bool,
        appLockerMode: z.enum(['none', 'policy']),
        appLockerPolicyXml: z.string().max(500_000),
      })
      .strict(),

    privacy: z
      .object({
        expressSettings: z.enum(['disableAll', 'enableAll', 'interactive']),
        diagnosticData: z.enum(['required', 'windowsDefault']),
        disableAdvertisingId: bool,
        disableTailoredExperiences: bool,
        disableInkingTypingCollection: bool,
        disableLocation: bool,
        disableAppSuggestions: bool,
        disableBingResults: bool,
        disableCopilot: bool,
        disableRecall: bool,
        /** Schema 14: "Search history on this device" (per user, Settings can turn it back on). */
        disableSearchHistory: bool,
        /** Schema 14: activity history (policy: no publishing or uploading of user activities). */
        disableActivityHistory: bool,
      })
      .strict(),

    updates: z
      .object({
        mode: z.enum(['windowsDefault', 'notifyDownload', 'notifyInstall']),
        excludeDrivers: bool,
        preventAutomaticReboot: bool,
      })
      .strict(),

    /** Phase 2: unattended Windows Update engine started at the end of FirstLogon. */
    windowsUpdate: z
      .object({
        enabled: bool,
        /**
         * Schema 16 adds resolveMissing (recommended): Windows Update drivers for devices that have no
         * working driver (problem codes such as 28, unknown devices) or run on a generic fallback
         * driver (Microsoft Basic Display Adapter ...), including optional driver updates for them.
         * include = every applicable Windows Update driver; exclude = Windows' own behaviour only.
         */
        drivers: z.enum(['followPolicy', 'include', 'exclude', 'resolveMissing']),
        /**
         * Schema 16: singleRun = the stage finishes when nothing applicable remains (schema 15 and
         * earlier). untilFinalization = the stage stays open while the deployment runs: it searches
         * again after restarts, after significant installations and every recheckIntervalHours, and
         * finishes only after the final search the orchestrator requests at finalization.
         */
        lifecycle: z.enum(['singleRun', 'untilFinalization']),
        /** Schema 16: hours between scheduled searches while the deployment is active (untilFinalization). */
        recheckIntervalHours: z.number().int(),
        featureUpdates: z.enum(['skip', 'install']),
        optionalUpdates: z.enum(['skip', 'install']),
        /** Schema 10: optional Windows and .NET Framework preview updates (independent of optional drivers). */
        previewUpdates: bool,
        microsoftUpdate: bool,
        maxReboots: z.number().int(),
        maxAttemptsPerUpdate: z.number().int(),
        maxRuntimeHours: z.number().int(),
        networkWaitMinutes: z.number().int(),
        confirmationScans: z.number().int(),
        resetComponentsOnce: bool,
        rebootWarningSeconds: z.number().int(),
        /** Comma/space separated KB numbers that are never installed. */
        excludedKbs: z.string().max(2000),
      })
      .strict(),

    /** Phase 3: WinGet application provisioning (runs as the signed-in user after Windows Update). */
    applications: ApplicationsSchema,

    /** Phase 3: installers that WinGet does not cover (data model; manual follow-up by default). */
    additionalSoftware: AdditionalSoftwareSchema,

    /** Phase 6: application inventory review, migration profile and settings restore plan. */
    migration: MigrationSchema,

    /** Phase 8: hardware-aware driver policy (detection happens on the installed computer). */
    drivers: DriversSchema,

    /**
     * Schema 13: display scaling after the graphics drivers. At the end of the deployment the installed
     * computer reads each display's native resolution and physical size (EDID) and, for a single display
     * (or displays that all get the same value), sets the deployment user's scaling (LogPixels). Mixed
     * displays keep Windows' per-display recommendation. Native resolution is never changed.
     */
    display: z
      .object({
        optimizeScaling: bool,
        /** recommended = the WDB rules adjusted for the display's size; fixed = fixedPercent for every display. */
        rule: z.enum(['recommended', 'fixed']),
        fixedPercent: z.number().int(),
      })
      .strict(),

    /** Phase 9: independent end-of-deployment verification, health reports and customer handoff. */
    health: HealthSchema,

    /**
     * Deployment reliability (schema 8): the read-only deployment monitor, an HTTP status page served
     * by the installed computer while the deployment runs. Bound to the computer itself unless LAN
     * access is on; protected by a random access token either way.
     */
    monitoring: z
      .object({
        enabled: bool,
        lanAccess: bool,
        port: z.number().int(),
      })
      .strict(),

    /**
     * Schema 9: optional Microsoft Office LTSC (volume licensed), installed by its own SYSTEM stage
     * with the Office Deployment Tool after the WinGet applications. Never part of an application
     * profile: only this choice installs it.
     */
    office: z
      .object({
        product: OfficeProductSchema,
        /** Adds <RemoveMSI /> (removes Windows Installer Office 2016 and earlier). Never implied. */
        removeMsiOffice: bool,
        /** Schema 15: <ExcludeApp ID="OneNote" /> (OneNote is not installed with Office; an existing OneNote stays). */
        excludeOneNote: bool,
      })
      .strict(),

    /**
     * Schema 9: activation preferences, independent for Windows and Office, carried out (or handed to
     * the technician) only at the end of the deployment. No product key is ever stored here: keys
     * are typed by the technician into the recovery tool when the activation stage asks for them.
     */
    activation: z
      .object({
        windows: ActivationActionSchema,
        windowsMethod: z.enum(['digitalLicense', 'productKey', 'kms']),
        windowsKmsHost: KmsHostSchema,
        office: ActivationActionSchema,
        officeMethod: z.enum(['kms', 'mak', 'activeDirectory']),
        officeKmsHost: KmsHostSchema,
      })
      .strict(),

    system: z
      .object({
        disableFastStartup: bool,
        disableErrorReporting: bool,
        powerShellExecutionPolicy: z.enum(['windowsDefault', 'remoteSigned']),
        hardenSystemDriveAcl: bool,
        enableLongPaths: bool,
        deleteJunctions: bool,
        disableLastAccess: bool,
        turnOffSystemSounds: bool,
        deleteWindowsOld: bool,
        disableAutomaticRestartSignOn: bool,
        disableWpbt: bool,
        preventDeviceApps: bool,
        disablePointerPrecision: bool,
        hideEdgeFirstRun: bool,
        disableEdgeStartupBoost: bool,
        makeEdgeUninstallable: bool,
        /** Schema 12: no automatic sleep while the deployment runs (a temporary power scheme); the original scheme is restored at the end. */
        preventSleepDuringDeployment: bool,
        /** Schema 14: turn off the Microsoft Print to PDF optional feature at the end of the deployment (verified). */
        removePrintToPdf: bool,
        /** Schema 14: remove the OneNote virtual print queues after the applications and Office (OneNote itself stays). */
        removeOneNotePrinter: bool,
        /** Schema 15: turn off the Microsoft XPS Document Writer optional feature at the end of the deployment (verified). */
        removeXpsWriter: bool,
        /**
         * Schema 15: optional Print and Document Services components (never the Print Spooler or the
         * Printing-Foundation-Features parent, which ordinary USB and network printers need).
         */
        printFeatures: z
          .object({
            internetPrinting: FeatureActionSchema,
            lpdService: FeatureActionSchema,
            lprPortMonitor: FeatureActionSchema,
            faxAndScan: FeatureActionSchema,
          })
          .strict(),
        /** Schema 15: Windows optional features, changed with Windows servicing early in the deployment and verified at its end. */
        optionalFeatures: z
          .object({
            virtualMachinePlatform: FeatureActionSchema,
            windowsSubsystemForLinux: FeatureActionSchema,
            remoteDifferentialCompression: FeatureActionSchema,
            smbDirect: FeatureActionSchema,
            workFoldersClient: FeatureActionSchema,
            /** Schema 16: .NET Framework 3.5 (NetFx3), moved here from the application catalog. */
            netFx3: FeatureActionSchema,
          })
          .strict(),
        /** Schema 15: the volume label of the installed Windows system drive ('' = leave unchanged). */
        systemDriveLabel: z.string().max(32),
      })
      .strict(),

    explorer: z
      .object({
        showFileExtensions: bool,
        hiddenFiles: z.enum(['hideAll', 'showHidden', 'showAll']),
        launchToThisPC: bool,
        classicContextMenu: bool,
        hideInfoTip: bool,
        removeShortcutArrows: bool,
        showEndTask: bool,
        /** Schema 12: File Explorer Home without recent files / frequent folders. false = Windows default. */
        hideRecentInHome: bool,
        hideFrequentFolders: bool,
        /** Schema 20: Windows' folder view defaults without automatic grouping (a per-user copy of the folder types, GroupBy cleared). */
        disableAutoGrouping: bool,
        /** Schema 20: folders without an explicit template open as General items instead of being retyped by content (AllFolders FolderType = NotSpecified). */
        disableFolderTypeDiscovery: bool,
      })
      .strict(),

    taskbar: z
      .object({
        leftAlign: bool,
        search: z.enum(['hide', 'icon', 'box', 'label']),
        hideTaskView: bool,
        disableWidgets: bool,
        showAllTrayIcons: bool,
        icons: z.enum(['default', 'empty', 'custom']),
        /** Schema 13: a TaskbarLayoutModification.xml (Windows 11 taskbar pins) used when icons = custom. */
        customLayoutXml: z.string().max(100_000),
      })
      .strict(),

    desktop: z
      .object({
        deleteEdgeShortcut: bool,
        iconsMode: z.enum(['default', 'custom']),
        icons: z.record(z.string(), bool),
      })
      .strict(),

    start: z
      .object({
        /** Schema 15: essentials = Edge, Settings, Control Panel, Microsoft Store and File Explorer (applied once). */
        /** Schema 14: minimal = Microsoft Edge and Settings only. Pins are applied once (applyOnce); users can change them. */
        pinsMode: z.enum(['default', 'essentials', 'minimal', 'empty', 'custom']),
        pinsJson: z.string().max(100_000),
        foldersMode: z.enum(['default', 'custom']),
        folders: z.record(z.string(), bool),
        /** Schema 12: recently opened files in Start, Jump Lists and File Explorer (Start_TrackDocs). false = Windows default. */
        hideRecentFiles: bool,
        /** Schema 12: recommendations, tips and promoted apps in Start (Start_IrisRecommendations). */
        hideRecommendations: bool,
        /** Schema 12: the "Recently added" list in Start (policy HideRecentlyAddedApps). */
        hideRecentlyAddedApps: bool,
        /** Schema 14: "Show most used apps" off for new users (Start_TrackProgs = 0; a preference, not a policy). */
        hideMostUsedApps: bool,
        /** Schema 19: best effort against the "New" label on newly installed apps (Start_NotifyNewApps = 0); no documented Windows 11 control exists. */
        suppressNewAppLabels: bool,
        /** Schema 14: the documented policy that removes the Recommended/Recent section (enforced; off by default). */
        hideRecommendedSection: bool,
        /**
         * Schema 14: the All apps view of the redesigned Start menu (Windows 11 24H2/25H2 with KB5067036 or
         * later). A per-user preference (AllAppsViewMode), written only on builds that have that Start menu.
         */
        allAppsView: z.enum(['windowsDefault', 'list', 'grid', 'category']),
      })
      .strict(),

    /**
     * Schema 17: Start Menu Organizer 1.0. At the end of the deployment (before the third-party security
     * software) the organizer removes unnecessary Start menu shortcuts (uninstallers, manuals, publisher
     * links, duplicates), flattens redundant folders and optionally organizes applications into
     * category or publisher folders. Shortcuts only: installed applications and their files are never
     * removed; everything is backed up first and can be restored.
     */
    startMenuOrganizer: z
      .object({
        enabled: bool,
        mode: z.enum(['cleanOnly', 'flatten', 'categorize']),
        grouping: z.enum(['category', 'publisher']),
        removeUninstallers: bool,
        removeDocumentation: bool,
        removeWebsiteLinks: bool,
        removePromotional: bool,
        removeLicenseReadme: bool,
        removeReleaseNotes: bool,
        removeDuplicates: bool,
        flattenSingleAppFolders: bool,
        flattenPublisherFolders: bool,
        removeEmptyFolders: bool,
        simplifyNames: bool,
        removePublisherPrefixes: bool,
        preserveCollections: bool,
        aggressiveCleanup: bool,
        /** Optional sorting prefix for category folders, e.g. "! " (never "*", which Windows does not allow). */
        sortPrefix: z.string().max(3),
        /** Folder names per category key (empty = the default name). */
        categoryNames: z.record(z.string(), z.string().max(40)),
      })
      .strict(),

    /**
     * Schema 18: Startup Application Cleanup 1.0. At the end of the deployment (after the Start Menu
     * Organizer, before third-party security software) ordinary applications stop starting with Windows:
     * their startup entries are disabled the way Task Manager does it (never deleted). Windows Security,
     * the active antivirus, required hardware helpers, accessibility and the user's exceptions stay.
     */
    startupCleanup: z
      .object({
        enabled: bool,
        /** Applications that keep starting with Windows: catalog ids or display names, comma- or line-separated. */
        exceptions: z.string().max(2000),
      })
      .strict(),

    personalization: z
      .object({
        visualEffects: z.enum(['default', 'bestAppearance', 'bestPerformance']),
        stickyKeys: z.enum(['default', 'disabled']),
      })
      .strict(),

    bloatware: z.record(z.string(), BloatwareActionSchema),

    virtualization: z
      .object({
        disableCoreIsolation: bool,
        vboxGuestAdditions: bool,
        vmwareTools: bool,
        virtioGuestTools: bool,
        parallelsTools: bool,
      })
      .strict(),

    wifi: z
      .object({
        /** Schema 12: how the computer connects during installation; unspecified = not answered (profiles from before schema 12). */
        connection: z.enum(['unspecified', 'ethernet', 'wifi', 'offline']),
        mode: z.enum(['interactive', 'skip', 'parameters', 'profileXml']),
        ssid: z.string().max(64),
        password: z.string().max(64),
        /** Schema 18: the password typed a second time; must match exactly. Never written to the answer file; stripped like the password. */
        passwordConfirm: z.string().max(64),
        authentication: z.enum(['open', 'WPA2PSK', 'WPA3SAE']),
        nonBroadcast: bool,
        connectAutomatically: bool,
        profileXml: z.string().max(100_000),
      })
      .strict(),

    scripts: z
      .object({
        system: z.array(ScriptSchema),
        defaultUser: z.array(ScriptSchema),
        firstLogon: z.array(ScriptSchema),
        userOnce: z.array(ScriptSchema),
        restartExplorer: bool,
      })
      .strict(),

    advancedXml: z
      .object({
        components: z.array(ComponentEntrySchema),
      })
      .strict(),

    output: z
      .object({
        answerFileName: z.enum(['autounattend.xml', 'notautounattend.xml']),
        /** Schema 12: passwords in Windows-Deployment-Builder.json (the reusable profile in the ZIP): omitted unless chosen. */
        profileSecrets: z.enum(['omit', 'include']),
      })
      .strict(),

    /**
     * Extension points for later milestones. Recorded and round-tripped, never executed.
     * (v3 moved the former `wingetPackages` list into `applications`; see migrations.ts.)
     */
    deferred: z
      .object({
        installPowerShell7: bool,
      })
      .strict(),
  })
  .strict();

export type Profile = z.infer<typeof ProfileSchema>;
export type SectionKey = Exclude<keyof Profile, 'schemaVersion' | 'profileName'>;
