import { describe, expect, it } from 'vitest';
import { ownerDefaults, importProfile, exportProfile } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildDeploymentPackage, buildManifest, packageFiles, PROFILE_FILE_NAME, PACKAGE_DIR } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { healthConfig } from '../../src/engine/health';
import { APP_ENGINE_VERSION } from '../../src/engine/applications';
import { DISPLAY_SCRIPT, logPixels, planScaling, recommendScale, SCALE_STEPS } from '../../src/engine/display';
import { reviewSummary } from '../../src/engine/quick';
import { SETTINGS_BY_PATH } from '../../src/features';
import { FIELD_GROUPS, NAV_GROUPS } from '../../src/ui/layout';
import { generate } from '../../src/engine/pipeline';
import { embedded, errorsOf, generateOk } from './helpers';

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;

const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};

/** A schema 12 export: what the previous release wrote (no display section, no custom taskbar XML). */
function schema12(p: Profile = named()): Loose {
  const raw = JSON.parse(exportProfile(p)) as Loose;
  raw.schemaVersion = 12;
  delete raw.display;
  delete raw.taskbar.customLayoutXml;
  return raw;
}

describe('schema 13 and the factory defaults', () => {
  it('new profiles: display scaling on (recommended rule), custom taskbar XML empty', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(15);
    expect(p.schemaVersion).toBe(SCHEMA_VERSION);
    // Schema 16: the owner's preference is a fixed 125 %.
    expect(p.display).toEqual({ optimizeScaling: true, rule: 'fixed', fixedPercent: 125 });
    expect(p.taskbar.customLayoutXml).toBe('');
  });

  it('the requested factory defaults stay in place', () => {
    const p = ownerDefaults();
    expect([p.accounts.accountMode, p.accounts.hideOnlineAccountScreens, p.setup.bypassNetworkCheck]).toEqual(['unattendedLocal', true, true]);
    expect([p.start.pinsMode, p.taskbar.icons, p.explorer.hiddenFiles, p.explorer.showFileExtensions, p.explorer.showEndTask]).toEqual(['essentials', 'empty', 'showHidden', true, true]);
    expect([p.system.deleteWindowsOld, p.setup.keepSensitiveFiles, p.system.preventSleepDuringDeployment, p.windowsUpdate.previewUpdates]).toEqual([true, true, true, true]);
  });

  it('a schema 12 profile migrates without changing what it generates; display scaling stays off and is explained', () => {
    const raw = schema12();
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect(m.value.display).toEqual({ optimizeScaling: false, rule: 'recommended', fixedPercent: 125 });
    expect((m.value.taskbar as Loose).customLayoutXml).toBe('');
    expect(m.notes.join(' ')).toMatch(/Automatic display scaling \(new\) is off/);
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    expect(back.profile!.display.optimizeScaling).toBe(false);
    // Everything else is what the schema 12 profile said.
    const expected = { ...named(), schemaVersion: SCHEMA_VERSION } as Profile;
    expected.display = { ...expected.display, optimizeScaling: false, rule: 'recommended' };
    expect(back.profile).toEqual(expected);
  });

  it('a schema 12 profile that already had a display section (hand-edited) keeps it', () => {
    const raw = schema12();
    raw.display = { optimizeScaling: true, rule: 'fixed', fixedPercent: 150 };
    const m = migrate(raw);
    expect(m.ok && m.value.display).toEqual({ optimizeScaling: true, rule: 'fixed', fixedPercent: 150 });
  });

  it('migrated profiles generate the same package as before (no display script, no display block)', () => {
    const migrated = importProfile(JSON.stringify(schema12())).profile!;
    expect(packageFiles(migrated).some((f) => f.path === DISPLAY_SCRIPT)).toBe(false);
    expect('display' in buildManifest(migrated).manifest).toBe(false);
    expect('displayScaling' in healthConfig(migrated).drivers).toBe(false);
  });
});

describe('display scaling rules (the same table as Display.Tests.ps1)', () => {
  it.each([
    [1280, 720, 100],
    [1366, 768, 100],
    [1920, 1080, 125],
    [1920, 1200, 125],
    [2560, 1440, 125],
    [3840, 2160, 150],
    [5120, 2880, 200],
    [1080, 1920, 125],
  ])('%i x %i without a reported size: %i%% by resolution', (width, height, pct) => {
    expect(recommendScale({ width, height })).toMatchObject({ percent: pct, basis: 'resolution' });
  });

  it.each([
    [1920, 1080, 53, 30, 100, '24" desktop 1080p'],
    [1920, 1080, 48, 27, 100, '21.5" desktop 1080p'],
    [2560, 1440, 60, 34, 125, '27" 1440p'],
    [1920, 1080, 34, 19, 125, '15.6" laptop 1080p'],
    [1920, 1080, 29, 17, 150, '13.3" laptop 1080p'],
    [2560, 1600, 30, 19, 150, '14" 2560 x 1600'],
    [3840, 2160, 71, 40, 150, '32" 4K'],
    [3840, 2160, 60, 34, 150, '27" 4K'],
    [3840, 2160, 34, 19, 200, '15.6" 4K laptop'],
    [1280, 720, 15, 9, 100, '7" 720p tablet'],
  ])('%i x %i, %i x %i cm: %i%% (%s)', (width, height, widthCm, heightCm, pct) => {
    expect(recommendScale({ width, height, widthCm, heightCm })).toMatchObject({ percent: pct, basis: 'resolutionAndSize' });
  });

  it('unknown resolution, fixed rule, LogPixels', () => {
    expect(recommendScale({ width: 0, height: 0 }).percent).toBeNull();
    expect(recommendScale({ width: 1920, height: 1080, widthCm: 53, heightCm: 30 }, 'fixed', 175).percent).toBe(175);
    expect(SCALE_STEPS.map(logPixels)).toEqual([96, 120, 144, 168, 192, 216, 240, 288]);
  });

  it('several displays: one value applied only when they agree; 100% and mixed keep Windows’ choice; native resolution is never part of the plan', () => {
    const laptop = { width: 1920, height: 1080, widthCm: 29, heightCm: 17 };
    const desk = { width: 1920, height: 1080, widthCm: 53, heightCm: 30 };
    expect(planScaling([laptop]).action).toBe('apply');
    expect(planScaling([laptop, laptop])).toMatchObject({ action: 'apply', percent: 150 });
    expect(planScaling([laptop, desk]).action).toBe('keepWindows');
    expect(planScaling([desk])).toMatchObject({ action: 'keepWindows', percent: 100 });
    expect(planScaling([{ width: 0, height: 0 }]).action).toBe('manual');
    expect(planScaling([]).action).toBe('manual');
  });
});

describe('display scaling in the package, the health plan and the website', () => {
  it('owner defaults: DisplayScaling.ps1 is embedded and the manifest carries the rules', () => {
    const p = named((q) => (q.display.rule = 'recommended'));
    const f = packageFiles(p).find((x) => x.path === DISPLAY_SCRIPT);
    expect(f?.embedded).toBe('Deployment\\scripts\\common\\DisplayScaling.ps1');
    const d = (buildManifest(p).manifest as Loose).display;
    expect(d).toMatchObject({ rule: 'recommended', fixedPercent: null, report: 'reports\\display-scaling.json', takesEffect: 'next sign-in' });
    expect(d.resolutionRules.map((r: Loose) => `${r.maxShortSide}:${r.percent}`)).toEqual(['800:100', '1200:125', '1600:125', '2160:150', 'null:200']);
    expect(healthConfig(p).drivers).toMatchObject({ displayScaling: true });
    expect(embedded(generateOk(p).root).has('DisplayScaling.ps1')).toBe(true);
  });

  it('off, or no deployment: nothing is shipped', () => {
    expect(packageFiles(named((p) => (p.display.optimizeScaling = false))).some((f) => f.path === DISPLAY_SCRIPT)).toBe(false);
    const noDeployment = named((p) => {
      p.windowsUpdate.enabled = false;
      p.applications.enabled = false;
      p.drivers.enabled = false;
      p.office.product = 'none';
      p.activation.windows = 'none';
      p.activation.office = 'none';
    });
    expect(packageFiles(noDeployment).some((f) => f.path === DISPLAY_SCRIPT)).toBe(false);
  });

  it('fixed rule: the value is validated against the Windows steps', () => {
    expect(errorsOf(named((p) => { p.display.rule = 'fixed'; p.display.fixedPercent = 130; })).map((e) => e.path)).toContain('display.fixedPercent');
    expect(generate(named((p) => { p.display.rule = 'fixed'; p.display.fixedPercent = 175; })).ok).toBe(true);
    expect((buildManifest(named((p) => { p.display.rule = 'fixed'; p.display.fixedPercent = 175; })).manifest as Loose).display.fixedPercent).toBe(175);
  });

  it('Advanced: the settings sit on the Hardware & Drivers page; Basic review lists display scaling and recent activity', () => {
    for (const path of ['display.optimizeScaling', 'display.rule', 'display.fixedPercent']) expect(SETTINGS_BY_PATH.get(path)?.section).toBe('drivers');
    expect(SETTINGS_BY_PATH.get('display.optimizeScaling')?.advanced).toBe(false);
    const cards = FIELD_GROUPS.drivers ?? [];
    expect(cards.some((c) => c.paths.includes('display.optimizeScaling'))).toBe(true);
    expect(JSON.stringify(NAV_GROUPS)).toContain('drivers');
    const s = reviewSummary(named());
    expect(s.personalization.displayScaling).toMatch(/^125% for every display, after the graphics drivers/);
    expect(reviewSummary(named((p) => (p.display.rule = 'recommended'))).personalization.displayScaling).toMatch(/^Automatic after the graphics drivers/);
    expect(reviewSummary(named((p) => (p.display.optimizeScaling = false))).personalization.displayScaling).toMatch(/^Off/);
    expect(s.personalization.recentActivity).toMatch(/^Off everywhere: .*recommendations.*search history and activity history$/);
  });
});

describe('taskbar pins: empty, Windows default or a custom layout', () => {
  const CUSTOM = `<LayoutModificationTemplate xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification" xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout" xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout" Version="1">
  <CustomTaskbarLayoutCollection PinListPlacement="Replace">
    <defaultlayout:TaskbarLayout>
      <taskbar:TaskbarPinList>
        <taskbar:DesktopApp DesktopApplicationID="Microsoft.Windows.Explorer" />
      </taskbar:TaskbarPinList>
    </defaultlayout:TaskbarLayout>
  </CustomTaskbarLayoutCollection>
</LayoutModificationTemplate>`;

  it('owner default: the empty layout; a custom layout is embedded as written', () => {
    expect(embedded(generateOk(named()).root).get('TaskbarLayoutModification.xml')).toMatch(/#leaveempty/);
    const files = embedded(generateOk(named((p) => { p.taskbar.icons = 'custom'; p.taskbar.customLayoutXml = CUSTOM; })).root);
    expect(files.get('TaskbarLayoutModification.xml')).toMatch(/DesktopApplicationID="Microsoft.Windows.Explorer"/);
    expect(embedded(generateOk(named((p) => (p.taskbar.icons = 'default'))).root).has('TaskbarLayoutModification.xml')).toBe(false);
  });

  it('a custom layout must be a well-formed taskbar layout', () => {
    const paths = (xml: string) => errorsOf(named((p) => { p.taskbar.icons = 'custom'; p.taskbar.customLayoutXml = xml; })).map((e) => e.path);
    expect(paths('')).toContain('taskbar.customLayoutXml');
    expect(paths('<LayoutModificationTemplate><CustomTaskbarLayoutCollection>')).toContain('taskbar.customLayoutXml');
    expect(paths('<StartLayout />')).toContain('taskbar.customLayoutXml');
    expect(generate(named((p) => { p.taskbar.icons = 'custom'; p.taskbar.customLayoutXml = CUSTOM; })).ok).toBe(true);
    expect(reviewSummary(named((p) => { p.taskbar.icons = 'custom'; p.taskbar.customLayoutXml = CUSTOM; })).personalization.taskbarPins).toBe('Custom layout');
  });
});

describe('Get Help and Get Started reach the existing cleanup engine', () => {
  it('owner defaults select them, and the one package remover receives both', () => {
    const p = named();
    expect([p.bloatware.GetHelp, p.bloatware.GetStarted]).toEqual(['remove', 'remove']);
    const files = embedded(generateOk(p).root);
    const remover = files.get('RemovePackage.ps1') ?? '';
    expect(remover).toMatch(/'Microsoft\.GetHelp'/);
    expect(remover).toMatch(/'Microsoft\.Getstarted'/);
    // One remover for packages, not a second uninstaller.
    expect([...files.keys()].filter((k) => /^Remove.*Packages?\.ps1$/.test(k))).toEqual(['RemovePackage.ps1']);
    // MailCalendar stays untouched as requested.
    expect(p.bloatware.MailCalendar).toBe('untouched');
  });
});

describe('progress reporting and the profile round trip', () => {
  it('application engine 1.7.0 ships the breakdown and the heartbeat', () => {
    expect(APP_ENGINE_VERSION).toBe('1.11.0');
    const engine = packageFiles(named()).find((f) => f.path.endsWith('ApplicationEngine.ps1'))!.content;
    expect(engine).toMatch(/function Get-WdaBreakdown/);
    expect(engine).toMatch(/function Update-WdaHeartbeat/);
    // Engine 1.8.0: 5-second steps (the download pump runs between them); the heartbeat stays once a minute.
    expect(engine).toMatch(/while \(-not \$proc\.WaitForExit\(5000\)\) \{\s+Invoke-WdaBackgroundWork/);
    expect(engine).toMatch(/TotalSeconds -ge 60\) \{ Update-WdaHeartbeat/);
  });

  it('the monitor sees the device type only when it was chosen', () => {
    expect(buildManifest(named()).manifest.windows).toMatchObject({ deviceType: 'desktop', touchscreen: 'no' });
    expect(buildManifest(named((p) => (p.accounts.deviceType = 'laptop'))).manifest.windows).toMatchObject({ deviceType: 'laptop' });
    expect('deviceType' in buildManifest(named((p) => (p.accounts.deviceType = 'unspecified'))).manifest.windows).toBe(false);
  });

  it('the ZIP keeps three root items and its profile re-imports to the same configuration (display and taskbar included)', () => {
    const p = named((q) => {
      q.accounts.deviceType = 'laptop';
      q.display.rule = 'fixed';
      q.display.fixedPercent = 150;
    });
    const pkg = buildDeploymentPackage(p, generateOk(p));
    const entries = readZip(pkg.zip);
    const tops = [...new Set(entries.map((e) => (e.path.includes('/') ? `${e.path.split('/')[0]}/` : e.path)))].sort();
    expect(tops).toEqual([PROFILE_FILE_NAME, `${PACKAGE_DIR}/`, 'autounattend.xml'].sort());
    const back = importProfile(new TextDecoder().decode(entries.find((e) => e.path === PROFILE_FILE_NAME)!.data));
    expect(back.errors).toEqual([]);
    expect(back.warnings).toEqual([]);
    expect(back.profile).toEqual(p);
    expect(generateOk(back.profile!).xml).toBe(generateOk(p).xml);
  });
});
