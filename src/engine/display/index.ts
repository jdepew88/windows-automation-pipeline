import type { Profile } from '../schema/profile';

/**
 * Schema 13: automatic display scaling after the graphics drivers.
 *
 * At the end of the deployment (after Windows Update, the driver stage and their restarts) the
 * installed computer reads every active display's native resolution (the EDID preferred mode) and
 * physical size, works out a scaling value per display with the rules below, and, when there is one
 * display or every display gets the same value, sets it for the deployment user with Windows'
 * documented custom-scaling values (HKCU\Control Panel\Desktop LogPixels + Win8DpiScaling = 1).
 * Displays that need different values keep Windows' own per-display recommendation, because custom
 * scaling applies one value to every display. The resolution is never changed.
 *
 * The same rules run in DisplayScaling.ps1 (tests keep the two in step).
 */

export const DISPLAY_SCRIPT = 'scripts/common/DisplayScaling.ps1';
export const DISPLAY_REPORT = 'reports\\display-scaling.json';
export const DISPLAY_ENGINE_VERSION = '1.1.0';

/** Scaling steps Windows offers in Settings (percent) and the LogPixels value for each. */
export const SCALE_STEPS = [100, 125, 150, 175, 200, 225, 250, 300] as const;
export const logPixels = (percent: number): number => Math.round((96 * percent) / 100);

/** The initial rules by native resolution (short side), before the size adjustment. */
export const RESOLUTION_RULES = [
  { maxShortSide: 800, percent: 100, example: '1280 × 720' },
  { maxShortSide: 1200, percent: 125, example: '1920 × 1080' },
  { maxShortSide: 1600, percent: 125, example: '2560 × 1440' },
  { maxShortSide: 2160, percent: 150, example: '3840 × 2160' },
  { maxShortSide: Infinity, percent: 200, example: '5K and above' },
] as const;

/** Size adjustments: physical density (pixels per inch) from the display's reported size. */
export const DENSITY_RULES = {
  /** Large, low-density panels (24" 1080p, 21.5" 1080p) are comfortable at 100%. */
  lowDensityBelowPpi: 105,
  /** Small 1080p panels (13.3") are tiny at 125%. */
  small1080pFromPpi: 160,
  /** Small 1440p / 1600p panels (14" laptops). */
  small1440pFromPpi: 180,
  /** Small 4K panels (15.6" and 17" laptops): 200%. */
  small4kFromPpi: 200,
} as const;

export interface DisplayInput {
  width: number;
  height: number;
  /** Physical width / height in centimetres from EDID (0 or absent = unknown, for example a projector or a virtual display). */
  widthCm?: number;
  heightCm?: number;
}

export interface DisplayDecision {
  percent: number | null;
  basis: 'resolution' | 'resolutionAndSize' | 'fixed' | 'unknown';
  ppi: number | null;
  diagonalInches: number | null;
  reason: string;
}

const round1 = (n: number) => Math.round(n * 10) / 10;

/** The scaling value for one display (null when its native resolution is unknown). */
export function recommendScale(d: DisplayInput, rule: Profile['display']['rule'] = 'recommended', fixedPercent = 125): DisplayDecision {
  if (!(d.width > 0 && d.height > 0)) return { percent: null, basis: 'unknown', ppi: null, diagonalInches: null, reason: 'The native resolution is not reported (no EDID); Windows keeps its own choice.' };
  const diagCm = d.widthCm && d.heightCm && d.widthCm > 0 && d.heightCm > 0 ? Math.hypot(d.widthCm, d.heightCm) : 0;
  const diagonalInches = diagCm ? round1(diagCm / 2.54) : null;
  const ppi = diagCm ? Math.round(Math.hypot(d.width, d.height) / (diagCm / 2.54)) : null;
  if (rule === 'fixed') return { percent: fixedPercent, basis: 'fixed', ppi, diagonalInches, reason: `Fixed value chosen in the deployment profile (${fixedPercent}%).` };
  const short = Math.min(d.width, d.height);
  const base = RESOLUTION_RULES.find((r) => short <= r.maxShortSide)!.percent;
  if (ppi === null) return { percent: base, basis: 'resolution', ppi, diagonalInches, reason: `${d.width} × ${d.height}: ${base}% by resolution (the display does not report its size).` };
  let percent: number = base;
  let why = 'by resolution';
  if (ppi < DENSITY_RULES.lowDensityBelowPpi && base > 100) {
    percent = 100;
    why = `a large display (${ppi} pixels per inch)`;
  } else if (short <= 1200 && short > 800 && ppi >= DENSITY_RULES.small1080pFromPpi) {
    percent = 150;
    why = `a small high-density display (${ppi} pixels per inch)`;
  } else if (short > 1200 && short <= 1600 && ppi >= DENSITY_RULES.small1440pFromPpi) {
    percent = 150;
    why = `a small high-density display (${ppi} pixels per inch)`;
  } else if (short > 1600 && short <= 2160 && ppi >= DENSITY_RULES.small4kFromPpi) {
    percent = 200;
    why = `a small 4K display (${ppi} pixels per inch)`;
  }
  return { percent, basis: 'resolutionAndSize', ppi, diagonalInches, reason: `${d.width} × ${d.height}, ${diagonalInches}": ${percent}% (${why}).` };
}

/** What the deployment does with several displays. */
export function planScaling(displays: DisplayInput[], rule: Profile['display']['rule'] = 'recommended', fixedPercent = 125) {
  const decisions = displays.map((d) => recommendScale(d, rule, fixedPercent));
  const values = [...new Set(decisions.map((x) => x.percent))];
  if (!displays.length) return { action: 'manual' as const, percent: null, decisions, reason: 'No active display was found; scaling is left to Windows.' };
  if (values.includes(null)) return { action: 'manual' as const, percent: null, decisions, reason: 'A display does not report its native resolution; scaling is left to Windows.' };
  if (values.length > 1) return { action: 'keepWindows' as const, percent: null, decisions, reason: 'The displays need different values; each keeps Windows’ own per-display recommendation (custom scaling would force one value on all of them).' };
  // 100% is Windows' standard: no custom scaling is switched on for it (Windows' own choice stays).
  if (values[0] === 100) return { action: 'keepWindows' as const, percent: 100, decisions, reason: '100% expected: Windows’ own choice is kept, so no custom scaling is set.' };
  return { action: 'apply' as const, percent: values[0] as number, decisions, reason: displays.length > 1 ? 'Every display gets the same value.' : 'One display.' };
}

export function displayActive(p: Profile, deploymentRuns: boolean): boolean {
  return p.display.optimizeScaling && deploymentRuns;
}

export const VALID_FIXED_PERCENTS: readonly number[] = SCALE_STEPS;

/** The manifest block (only when the deployment optimizes scaling, so other manifests keep their shape). */
export function displayManifest(p: Profile) {
  return {
    engineVersion: DISPLAY_ENGINE_VERSION,
    script: DISPLAY_SCRIPT,
    rule: p.display.rule,
    fixedPercent: p.display.rule === 'fixed' ? p.display.fixedPercent : null,
    resolutionRules: RESOLUTION_RULES.map((r) => ({ maxShortSide: Number.isFinite(r.maxShortSide) ? r.maxShortSide : null, percent: r.percent })),
    densityRules: DENSITY_RULES,
    when: 'Finalization, after Windows Update, the driver stage, their restarts and the graphics readiness check (deferred while Windows uses the Microsoft Basic Display Adapter)',
    mechanism: 'HKCU\\Control Panel\\Desktop LogPixels + Win8DpiScaling (Windows custom scaling) for the deployment user; only one display or identical values',
    report: DISPLAY_REPORT,
    takesEffect: 'next sign-in',
  };
}
