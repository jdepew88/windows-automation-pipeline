import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { APP_ENGINE_VERSION, applicationsConfig, planPreview } from '../../src/engine/applications';
import { ENGINE_RELEASE, RELEASE_NAMESPACE, RELEASE_PRINCIPAL, RELEASE_TEXT, encodeScript, engineReleaseCheck, engineReleaseFiles, releaseLinks } from '../../src/engine/release';
import { PACKAGE_DIR, buildDeploymentPackage, buildManifest } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { sha256, utf8 } from '../../src/engine/deployment/sha256';
import { reviewInstall, catalogVersionOf } from '../../src/engine/applications/review';
import { toggleProfile } from '../../src/engine/applications/profiles';
import engineSource from '../../src/engine/applications/scripts/ApplicationEngine.ps1?raw';
import { embedded, generateOk, noApps, profile } from './helpers';

/**
 * Application engine 1.9.0: the signed engine release, the declarative configuration and Review
 * Install. The PowerShell side (verification with Windows' ssh-keygen, tampering) is covered by
 * tests/powershell/EngineRelease.Tests.ps1 and the launch gate by Deployment.Tests.ps1.
 */

const root = fileURLToPath(new URL('../../', import.meta.url));
const pkgOf = (p = profile()) => buildDeploymentPackage(p, generateOk(p));
const text = (b: Uint8Array) => new TextDecoder().decode(b);

describe('signed application engine release', () => {
  it('the committed signed manifest describes exactly the engine this build ships', () => {
    expect(engineReleaseCheck(APP_ENGINE_VERSION)).toEqual({ ok: true, problems: [] });
    expect(ENGINE_RELEASE).toMatchObject({ component: 'application-engine', version: APP_ENGINE_VERSION, releaseTag: `app-engine-${APP_ENGINE_VERSION}`, configSchemaVersion: 1 });
    expect(ENGINE_RELEASE.signer).toEqual({ principal: RELEASE_PRINCIPAL, namespace: RELEASE_NAMESPACE, keyFingerprint: 'SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs' });
    expect(ENGINE_RELEASE.files.map((f) => `${f.name}:${f.required}`)).toEqual(['ApplicationEngine.ps1:true', 'WinGetBootstrap.ps1:true', 'Install-ApplicationEngine.ps1:true', 'WdbMigration.ps1:false']);
    expect(RELEASE_TEXT.manifest).toBe(RELEASE_TEXT.manifest.trim());
    expect(RELEASE_TEXT.manifest).not.toMatch(/\r|[^\x20-\x7e\n]/);
  });

  it("the signature verifies with Windows' own ssh-keygen against the committed public key", () => {
    const kg = join(process.env.SystemRoot ?? 'C:\\Windows', 'System32', 'OpenSSH', 'ssh-keygen.exe');
    if (process.platform !== 'win32' || !existsSync(kg)) return;
    const r = spawnSync(kg, ['-Y', 'verify', '-f', join(root, 'release-signing', 'allowed_signers'), '-I', RELEASE_PRINCIPAL, '-n', RELEASE_NAMESPACE, '-s', join(root, 'release', 'application-engine', 'wdb-engine-release.json.sig')], { input: Buffer.from(RELEASE_TEXT.manifest, 'ascii') });
    expect(r.status, `${r.stdout}${r.stderr}`).toBe(0);
    expect(String(r.stdout)).toContain(`Good "${RELEASE_NAMESPACE}" signature for ${RELEASE_PRINCIPAL} with ED25519 key ${ENGINE_RELEASE.signer.keyFingerprint}`);
    // The same check fails for any other content.
    const bad = spawnSync(kg, ['-Y', 'verify', '-f', join(root, 'release-signing', 'allowed_signers'), '-I', RELEASE_PRINCIPAL, '-n', RELEASE_NAMESPACE, '-s', join(root, 'release', 'application-engine', 'wdb-engine-release.json.sig')], { input: Buffer.from(RELEASE_TEXT.manifest.replace(`"version": "${ENGINE_RELEASE.version}"`, '"version": "0.0.1"'), 'ascii') });
    expect(bad.status).not.toBe(0);
  });

  it('the package carries the engine exactly as released, the signed release files and a pin of the exact release', () => {
    const pkg = pkgOf();
    const entries = new Map(readZip(pkg.zip).map((e) => [e.path, e.data]));
    for (const f of ENGINE_RELEASE.files.filter((x) => x.required)) {
      const data = entries.get(`${PACKAGE_DIR}/${f.packagePath}`)!;
      expect(sha256(data), f.name).toBe(f.sha256);
      expect(data.length, f.name).toBe(f.size);
    }
    expect(text(entries.get(`${PACKAGE_DIR}/release/wdb-engine-release.json`)!)).toBe(RELEASE_TEXT.manifest);
    expect(text(entries.get(`${PACKAGE_DIR}/release/wdb-engine-release.json.sig`)!)).toBe(RELEASE_TEXT.signature);
    expect(text(entries.get(`${PACKAGE_DIR}/release/allowed_signers`)!)).toBe(RELEASE_TEXT.allowedSigners);
    expect(pkg.manifest.engineRelease).toMatchObject({
      version: APP_ENGINE_VERSION,
      releaseTag: ENGINE_RELEASE.releaseTag,
      sourceCommit: ENGINE_RELEASE.sourceCommit,
      keyFingerprint: ENGINE_RELEASE.signer.keyFingerprint,
      manifestSha256: sha256(utf8(RELEASE_TEXT.manifest)),
      principal: RELEASE_PRINCIPAL,
      namespace: RELEASE_NAMESPACE,
      required: true,
      files: { manifest: 'release/wdb-engine-release.json', signature: 'release/wdb-engine-release.json.sig', allowedSigners: 'release/allowed_signers', revokedKeys: '' },
    });
    // Still exactly three items at the root of the ZIP.
    expect([...new Set([...entries.keys()].map((x) => (x.includes('/') ? `${x.split('/')[0]}/` : x)))].sort()).toEqual(['Windows-Deployment-Builder.json', 'WindowsDeployment/', 'autounattend.xml']);
  });

  it('a deployment that restores settings carries WdbMigration.ps1 exactly as released', () => {
    const p = profile((x) => {
      x.migration = {
        enabled: true,
        source: null,
        decisions: [],
        backup: { backupId: 'a1b2c3d4e5f60718', manifestSha256: 'A'.repeat(64), folderName: 'WDB-AppBackup-1', createdUtc: '', adapters: [{ id: 'git', items: 1, excluded: 0 }] },
        settings: [{ adapterId: 'git', enabled: true, conflict: 'keepExisting', installExtensions: false }],
        followUps: [],
      };
    });
    const data = new Map(readZip(pkgOf(p).zip).map((e) => [e.path, e.data])).get(`${PACKAGE_DIR}/scripts/applications/WdbMigration.ps1`)!;
    expect(data).toBeDefined();
    expect(sha256(data)).toBe(ENGINE_RELEASE.files.find((f) => f.name === 'WdbMigration.ps1')!.sha256);
  });

  it('the release files are embedded in the answer file too, so the check needs no USB drive', () => {
    const p = profile();
    const files = embedded(generateOk(p).root);
    // The answer file stores the text; Windows Setup writes it back (line ends normalised by the verifier).
    expect(files.get('wdb-engine-release.json')).toBe(RELEASE_TEXT.manifest);
    expect(files.get('wdb-engine-release.json.sig')).toBe(RELEASE_TEXT.signature);
    expect(files.get('allowed_signers')).toBe(RELEASE_TEXT.allowedSigners);
    expect(generateOk(p).xml).toContain('C:\\Windows\\Setup\\Scripts\\Deployment\\release\\wdb-engine-release.json');
    expect((buildManifest(p).manifest as { engineRelease?: unknown }).engineRelease).toBeDefined();
  });

  it('VERIFY.txt and the links point at the release tag and the source commit, never at main', () => {
    const links = releaseLinks();
    expect(links.release).toBe(`https://github.com/jdepew88/windows-automation-pipeline/releases/tag/${ENGINE_RELEASE.releaseTag}`);
    expect(links.source).toMatch(/\/tree\/[0-9a-f]{40}\/src\/engine\/applications\/scripts$/);
    expect(links.publicKey).toContain(`/blob/${ENGINE_RELEASE.releaseTag}/release-signing/allowed_signers`);
    for (const u of Object.values(links)) expect(u).not.toMatch(/\/(main|master)\//);
    const v = text(new Map(readZip(pkgOf().zip).map((e) => [e.path, e.data])).get(`${PACKAGE_DIR}/release/VERIFY.txt`)!);
    expect(v).toContain(ENGINE_RELEASE.signer.keyFingerprint);
    expect(v).toContain(links.publicKey);
    expect(v).toMatch(/not from this USB drive or ZIP/);
    expect(v).toContain('ssh-keygen.exe -Y verify -f allowed_signers -I wdb-release -n wdb-engine-release');
    for (const f of ENGINE_RELEASE.files) expect(v).toContain(f.sha256);
  });

  it('a package without applications carries no engine and pins no release', () => {
    const p = profile(noApps);
    p.windowsUpdate.enabled = true;
    const pkg = pkgOf(p);
    expect(pkg.manifest).not.toHaveProperty('engineRelease');
    expect(readZip(pkg.zip).some((e) => e.path.startsWith(`${PACKAGE_DIR}/release/`))).toBe(false);
  });

  it('no private key exists in the repository, the package or the website sources', () => {
    const walk = (dir: string): string[] => readdirSync(dir).flatMap((n) => { const f = join(dir, n); return statSync(f).isDirectory() ? walk(f) : [f]; });
    const files = ['src', 'release', 'release-signing', 'public', 'scripts', 'docs', 'profiles'].flatMap((d) => walk(join(root, d)));
    // A key block, not code that mentions one (the engine masks such text in its reports).
    const keyBlock = /-----BEGIN (OPENSSH |RSA |EC |)PRIVATE KEY-----\s*[A-Za-z0-9+/=\r\n]{40,}/;
    const offenders = files.filter((f) => keyBlock.test(readFileSync(f, 'latin1')));
    expect(offenders).toEqual([]);
    for (const e of readZip(pkgOf().zip)) expect(text(e.data), e.path).not.toMatch(keyBlock);
  });

  it('the release script writes the engine files byte for byte as packaged', () => {
    for (const f of engineReleaseFiles()) expect(sha256(encodeScript(f.content)), f.name).toBe(ENGINE_RELEASE.files.find((x) => x.name === f.name)!.sha256);
  });
});

describe('the application configuration is data', () => {
  it('every package entry uses only the fields the engine accepts (the same list in TypeScript and PowerShell)', () => {
    const allowed = /\$script:PackageFields = @\(([^)]*)\)/.exec(engineSource)![1]!.split(',').map((s) => s.trim().replace(/'/g, ''));
    const p = profile();
    toggleProfile(p.applications.selection, 'everyday', true);
    toggleProfile(p.applications.selection, 'developer', true);
    const cfg = applicationsConfig(p);
    expect(cfg.packages.length).toBeGreaterThan(10);
    for (const x of cfg.packages) for (const k of Object.keys(x)) expect(allowed, `${x.packageIdentifier}.${k}`).toContain(k);
    // No value looks like a command.
    expect(JSON.stringify(cfg.packages)).not.toMatch(/Invoke-Expression|iex\b|powershell(\.exe)?\s|cmd(\.exe)?\s+\/c|&&|\|\s*iex|\$\(/i);
  });

  it('the engine never evaluates text as code', () => {
    expect(engineSource).not.toMatch(/Invoke-Expression|\[scriptblock\]::Create|\biex\b/i);
    expect(engineSource).toMatch(/function Test-WdaAdditionalSpec/);
    expect(engineSource).toMatch(/\$script:InstallerArgument = /);
  });

  it('the generated plan says where the installer evidence is recorded and that the engine is verified first', () => {
    const t = planPreview(profile());
    expect(t).toMatch(/resolved by WinGet on the target computer \(never by the website\)/);
    expect(t).toContain('audit.txt and audit.json');
    expect(t).toMatch(/starts only after its signed release has been verified/);
  });
});

describe('Review Install', () => {
  it('lists the effective selection once each, with exact identities, and invents no installer details', () => {
    const p = profile();
    toggleProfile(p.applications.selection, 'everyday', true);
    toggleProfile(p.applications.selection, 'network-engineer', true); // Revo Uninstaller is in both
    const r = reviewInstall(p);
    const keys = r.rows.map((x) => x.key);
    expect(new Set(keys).size).toBe(keys.length);
    expect(r.rows.filter((x) => x.packageIdentifier === 'RevoUninstaller.RevoUninstaller')).toHaveLength(1);
    const tc = r.rows.find((x) => x.packageIdentifier === 'CodeSector.TeraCopy')!;
    expect(tc).toMatchObject({ name: 'TeraCopy', publisher: 'Code Sector', source: 'winget', sourceLabel: 'WinGet community repository (winget-pkgs)', versionConstraint: 'latest available on the target computer', scope: 'machine', method: 'winget', unattended: 'yes' });
    expect(tc.catalogVersion).toEqual({ version: '4.0.5', checkedAt: '2026-11-27' });
    expect(tc.verification).toEqual(["WinGet's own record of the package (winget list)", 'Apps & Features entry starting with "TeraCopy"']);
    expect(tc.selectedBy).toEqual(['Everyday / Home']);
    // No installer URL, file name or hash is claimed (catalog notes may name a vendor page; that is not an installer).
    for (const x of r.rows) expect(Object.keys(x).filter((k) => /installer|sha|url|file/i.test(k)), x.name).toEqual([]);
    expect(JSON.stringify(r.rows)).not.toMatch(/\b[0-9A-F]{64}\b/);
    expect(r.knownOnTarget[0]).toMatch(/resolved on the target computer by WinGet .* never by this website/);
    expect(r.counts.total).toBe(r.rows.length);
  });

  it('says how each application is installed with this deployment\'s settings (download-first, Store, off)', () => {
    const p = profile((x) => (x.applications.selection.devices.phone = 'iphone')); // Apple Devices from the Microsoft Store
    const on = reviewInstall(p).rows;
    expect(on.find((x) => x.packageIdentifier === 'Google.Chrome')!.installedWith).toMatch(/^winget download, SHA-256 check against the manifest by WDB, then winget install/);
    expect(on.find((x) => x.source === 'msstore')!.installedWith).toMatch(/Microsoft Store \(WinGet downloads and checks it\)/);
    p.applications.downloadFirst = { ...p.applications.downloadFirst, enabled: false };
    expect(reviewInstall(p).rows.find((x) => x.packageIdentifier === 'Google.Chrome')!.installedWith).toBe('winget install (WinGet downloads the installer and checks its SHA-256)');
  });

  it('reads the version WDB last checked from the catalog record', () => {
    expect(catalogVersionOf('winget-pkgs a549889c manifests/c/CPUID/HWMonitor/1.68 (installer + CPUID.HWMonitor.locale.en-US.yaml): ...')).toBe('1.68');
    expect(catalogVersionOf('winget-pkgs a549889c manifests/m/Microsoft/VCRedist/2015+/x64/14.50.35719.0 (installer + ...')).toBe('14.50.35719.0');
    expect(catalogVersionOf('rechecked by hand')).toBe('');
  });
});
