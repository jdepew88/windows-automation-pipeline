/**
 * Ordered PowerShell command sequences for the four script stages. Each one becomes a single .ps1
 * file that logs every step. Adapted from upstream `PowerShellSequence` (Main.cs, MIT).
 */

export type SequenceKind = 'specialize' | 'defaultUser' | 'userOnce' | 'firstLogon';

const META: Record<SequenceKind, { activity: string; logFile: string; fileName: string; phase: string }> = {
  specialize: {
    phase: 'Preparing Windows (Windows Setup, before the first sign-in)',
    activity: 'Running scripts to customize your Windows installation.',
    logFile: 'C:\\Windows\\Setup\\Scripts\\Specialize.log',
    fileName: 'Specialize.ps1',
  },
  defaultUser: {
    phase: 'Preparing the settings of new user accounts (Windows Setup)',
    activity: "Running scripts to modify the default user's registry hive.",
    logFile: 'C:\\Windows\\Setup\\Scripts\\DefaultUser.log',
    fileName: 'DefaultUser.ps1',
  },
  userOnce: {
    phase: 'Configuring this user account',
    activity: 'Running scripts to configure this user account.',
    logFile: '$env:TEMP\\UserOnce.log',
    fileName: 'UserOnce.ps1',
  },
  firstLogon: {
    phase: 'Finishing Windows setup after the first sign-in',
    activity: 'Running scripts to finalize your Windows installation.',
    logFile: 'C:\\Windows\\Setup\\Scripts\\FirstLogon.log',
    fileName: 'FirstLogon.ps1',
  },
};

/**
 * Schema 15: what a step does, in words, from the command itself (never a guess about progress).
 * Shown in the setup windows with the step number and the elapsed time instead of a percentage.
 */
export const STEP_ACTIVITIES: readonly [RegExp, string][] = [
  [/Enable-WindowsOptionalFeature|Disable-WindowsOptionalFeature|WindowsCapability|dism(\.exe)?\s/i, 'Configuring optional Windows features'],
  [/AppxProvisionedPackage|AppxPackage|Remove-WindowsPackage|WindowsCapability/i, 'Removing unwanted apps'],
  [/netsh|wlan|WLAN|Wi-?Fi/i, 'Preparing the network configuration'],
  [/net(\.exe)? user|LocalUser|LocalGroup|AutoLogon|Winlogon/i, 'Configuring the local account'],
  [/Initialize-Deployment|Stage-Deployment|ApplicationEngine|UpdateEngine|Setup\\Scripts|Expand-Archive|Copy-Item/i, 'Staging the deployment scripts'],
  [/reg(\.exe)? (add|load|unload|delete)|Set-ItemProperty|New-ItemProperty|Remove-ItemProperty/i, 'Applying system settings'],
];
export const STEP_DEFAULT_ACTIVITY = 'Applying the Windows configuration';

const RESTART_EXPLORER = `Get-Process -Name 'explorer' -ErrorAction 'SilentlyContinue' | Where-Object -FilterScript {
	$_.SessionId -eq ( Get-Process -Id $PID ).SessionId;
} | Stop-Process -Force;`;

export class PowerShellSequence {
  private readonly commands: string[] = [];
  private restartExplorer = false;

  /** status: schema 15 WDB status line (activity, step N of M, elapsed); false = the upstream progress bar, unchanged. */
  constructor(
    readonly kind: SequenceKind,
    readonly status = false,
  ) {}

  get fileName(): string {
    return META[this.kind].fileName;
  }

  append(command: string): void {
    this.commands.push(command.trim());
  }

  invokeFile(path: string): void {
    this.append(`& '${path.replace(/'/g, "''")}';`);
  }

  requestExplorerRestart(): void {
    this.restartExplorer = true;
  }

  get isEmpty(): boolean {
    return this.commands.length === 0;
  }

  get length(): number {
    return this.commands.length;
  }

  getScript(): string {
    const { activity, logFile, phase } = META[this.kind];
    const blocks = [...this.commands, ...(this.restartExplorer ? [RESTART_EXPLORER] : [])];
    const lines: string[] = ['$scripts = @('];
    for (const command of blocks) {
      lines.push('\t{');
      for (const line of command.split(/\r?\n/)) lines.push(`\t\t${line}`);
      lines.push('\t};');
    }
    lines.push(');', '');
    if (!this.status) {
      lines.push(`& {
  [float] $complete = 0;
  [float] $increment = 100 / $scripts.Count;
  foreach( $script in $scripts ) {
    Write-Progress -Id 0 -Activity '${activity.replace(/'/g, "''")} Do not close this window.' -PercentComplete $complete;
    '*** Will now execute command «{0}».' -f $(
      $script.ToString().Trim() -replace '\\s+', ' ' -replace '^(.{99})(.+)$', '$1…';
    );
    $start = [datetime]::Now;
    & $script;
    '*** Finished executing command after {0:0} ms.' -f [datetime]::Now.Subtract( $start ).TotalMilliseconds;
    "\`r\`n" * 3;
    $complete += $increment;
  }
} *>&1 | Out-String -Width 1KB -Stream >> "${logFile}";`);
      return lines.join('\r\n');
    }
    const rules = STEP_ACTIVITIES.map(([re, label]) => `\t,@( '${re.source.replace(/'/g, "''")}', '${label}' );`).join('\r\n');
    lines.push(`$wdbRules = @(\r\n${rules}\r\n);`, '');
    lines.push(`& {
  [float] $complete = 0;
  [float] $increment = 100 / $scripts.Count;
  $wdbStart = [datetime]::Now;
  $wdbStep = 0;
  try { $Host.UI.RawUI.WindowTitle = 'Windows Deployment Builder - ${phase.replace(/'/g, "''")}'; } catch { }
  foreach( $script in $scripts ) {
    $wdbStep++;
    $wdbText = $script.ToString();
    $wdbDoing = '${STEP_DEFAULT_ACTIVITY}';
    foreach( $rule in $wdbRules ) { if( $wdbText -match $rule[0] ) { $wdbDoing = $rule[1]; break; } }
    Write-Progress -Id 0 -Activity 'Windows Deployment Builder - ${phase.replace(/'/g, "''")}. ${activity.replace(/'/g, "''")} Working; no action is required. Do not close this window.' -Status ('{0} (step {1} of {2}, {3:mm\\:ss} elapsed)' -f $wdbDoing, $wdbStep, $scripts.Count, ([datetime]::Now - $wdbStart));
    '*** Will now execute command «{0}».' -f $(
      $script.ToString().Trim() -replace '\\s+', ' ' -replace '^(.{99})(.+)$', '$1…';
    );
    $start = [datetime]::Now;
    & $script;
    '*** Finished executing command after {0:0} ms.' -f [datetime]::Now.Subtract( $start ).TotalMilliseconds;
    "\`r\`n" * 3;
    $complete += $increment;
  }
} *>&1 | Out-String -Width 1KB -Stream >> "${logFile}";`);
    return lines.join('\r\n');
  }
}
