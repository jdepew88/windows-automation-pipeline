import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { DISPLAY_REPORT, DISPLAY_SCRIPT, VALID_FIXED_PERCENTS } from '../../engine/display';

/**
 * Schema 13: display scaling after the graphics drivers (shown on the Hardware & Drivers page).
 * The website cannot see the displays: they are measured on the installed computer.
 */

const on = (p: Profile) => p.display.optimizeScaling;
const APPLIES = 'Windows 10/11 (EDID through WMI root\\wmi; Windows custom scaling)';

export const settings: SettingDef[] = [
  {
    path: 'display.optimizeScaling',
    section: 'drivers',
    label: 'Automatically optimize display scaling',
    control: 'checkbox',
    description:
      'After the graphics drivers are installed and Windows has restarted, the installed computer reads each display’s native resolution and size and sets a comfortable scaling for the deployment account: 1280 × 720 at 100%, 1920 × 1080 and 2560 × 1440 at 125%, 3840 × 2160 at 150% (200% on a small 4K panel), adjusted for the display’s size. The resolution is never lowered. Where 100% is expected, Windows’ own choice is kept. Several displays that need different values keep Windows’ own per-display recommendation. The change takes effect at the next sign-in and is reported in the deployment and health reports.',
    applicability: APPLIES,
    risk: 'Uses Windows’ custom scaling (one value for every display); Settings › Display then shows "Turn off custom scaling and sign out" to go back to Windows’ per-display choice. A display connected later (for example a laptop docked to a monitor) gets the same value until then.',
    stages: ['firstLogon'],
    mapping: `${DISPLAY_SCRIPT} at finalization: WmiMonitorListedSupportedSourceModes (preferred mode) and WmiMonitorBasicDisplayParams (size); the deployment user’s HKCU\\Control Panel\\Desktop LogPixels (96 × percent / 100) and Win8DpiScaling = 1. Report: ${DISPLAY_REPORT}`,
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'display.rule',
    section: 'drivers',
    label: 'Scaling rule',
    control: 'radio',
    choices: [
      { value: 'recommended', label: 'Recommended: by resolution, adjusted for the display’s size (owner default)' },
      { value: 'fixed', label: 'Fixed: the same value for every computer' },
    ],
    description: 'Recommended follows the rules above and uses 100% for large low-density displays and a higher value for small high-density ones. Fixed uses one value regardless of the display.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'deployment-manifest.json › display.rule',
    advanced: true,
    visibleWhen: on,
    verification: 'documented',
  },
  {
    path: 'display.fixedPercent',
    section: 'drivers',
    label: 'Fixed scaling (percent)',
    control: 'number',
    description: `Used for every display when the rule is Fixed. One of the values Windows offers: ${VALID_FIXED_PERCENTS.join(', ')}.`,
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: 'deployment-manifest.json › display.fixedPercent',
    advanced: true,
    visibleWhen: (p) => on(p) && p.display.rule === 'fixed',
    verification: 'documented',
  },
];

export function validate(p: Profile, issues: Issue[]): void {
  if (!VALID_FIXED_PERCENTS.includes(p.display.fixedPercent)) {
    issues.push({ severity: 'error', path: 'display.fixedPercent', message: `Fixed scaling must be one of ${VALID_FIXED_PERCENTS.join(', ')} percent.` });
  }
}
