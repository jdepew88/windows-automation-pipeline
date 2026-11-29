import type { SettingDef } from '../../engine/settings/types';

export const settings: SettingDef[] = [
  {
    path: 'output.answerFileName',
    section: 'output',
    label: 'Answer file name',
    control: 'radio',
    choices: [
      { value: 'autounattend.xml', label: 'autounattend.xml (found automatically on USB media)' },
      { value: 'notautounattend.xml', label: 'notautounattend.xml (not picked up automatically; for archiving or manual use)' },
    ],
    description:
      'Windows Setup only searches removable media for "autounattend.xml". Copy the file to the root of the installation USB drive yourself; this app never writes to boot media or ISOs.',
    applicability: 'All',
    stages: ['none'],
    mapping: 'Download filename only',
    advanced: true,
    verification: 'documented',
  },
  {
    path: 'output.profileSecrets',
    section: 'output',
    label: 'Passwords in the reusable profile (Windows-Deployment-Builder.json)',
    control: 'radio',
    choices: [
      { value: 'omit', label: 'Leave the passwords out (recommended): they are asked for again after importing' },
      { value: 'include', label: 'Include the account and Wi-Fi passwords, so the profile is complete' },
    ],
    description:
      'Every ZIP contains this configuration as a profile you can import again to change a setting and generate the package anew. Left out, the profile lists which passwords were removed, and importing it asks for them before a package can be generated, so it never silently becomes an account without its password. The answer file itself always contains the passwords Windows Setup needs.',
    applicability: 'All',
    risk: 'Included: anyone with the ZIP or the profile file can read the passwords in plain text.',
    stages: ['none'],
    mapping: 'Windows-Deployment-Builder.json at the root of the ZIP',
    advanced: false,
    verification: 'documented',
  },
];

export const deferredSettings: SettingDef[] = [
  {
    path: 'deferred.installPowerShell7',
    section: 'deferred',
    label: 'Install PowerShell 7 (planned)',
    control: 'checkbox',
    description:
      'Recorded only; nothing is generated for this switch. To install PowerShell 7, add "PowerShell 7" (Microsoft.PowerShell) under Application provisioning.',
    applicability: 'Recorded for the deployment bundle milestone',
    stages: ['deferred'],
    mapping: 'None (recorded in profile JSON)',
    advanced: false,
    verification: 'documented',
  },
];
