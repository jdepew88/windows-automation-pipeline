/**
 * The signed application engine release (docs/deployment-transparency/release-signing.md).
 *
 *   vite-node scripts/release-engine.ts sign --key <private key> [--commit <sha>]
 *       Writes release/application-engine/wdb-engine-release.json for the engine sources of the given
 *       commit (default HEAD; the working tree must hold exactly those sources) and signs it with
 *       ssh-keygen -Y sign (namespace wdb-engine-release). The key never leaves the maintainer's
 *       computer; only the signature is written to the repository.
 *   vite-node scripts/release-engine.ts check
 *       Fails when the committed signed manifest does not describe the engine the site ships (run by
 *       npm run build, so a site whose packages would fail engine verification is never published).
 *   vite-node scripts/release-engine.ts verify
 *       Verifies the committed signature with ssh-keygen against release-signing/allowed_signers.
 *   vite-node scripts/release-engine.ts assets <dir>
 *       Writes the GitHub Release assets (engine files, signed manifest, signature, public key, VERIFY.txt).
 */
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { APP_ENGINE_VERSION } from '../src/engine/applications';
import { RELEASE_NAMESPACE, RELEASE_PRINCIPAL, buildReleaseManifest, encodeScript, engineReleaseFiles, manifestToText } from '../src/engine/release/build';

const ROOT = process.cwd();
const DIR = join(ROOT, 'release', 'application-engine');
const MANIFEST = join(DIR, 'wdb-engine-release.json');
const SIGNATURE = `${MANIFEST}.sig`;
const ALLOWED = join(ROOT, 'release-signing', 'allowed_signers');
const REVOKED = join(ROOT, 'release-signing', 'revoked_keys');

/** Windows' own ssh-keygen when present (the verifier deployments use), otherwise the one on PATH. */
function sshKeygen(): string {
  const win = join(process.env.SystemRoot ?? 'C:\\Windows', 'System32', 'OpenSSH', 'ssh-keygen.exe');
  return process.platform === 'win32' && existsSync(win) ? win : 'ssh-keygen';
}

function verifySignature(manifestBytes: Buffer, signaturePath: string): { ok: boolean; text: string } {
  const args = ['-Y', 'verify', '-f', ALLOWED, '-I', RELEASE_PRINCIPAL, '-n', RELEASE_NAMESPACE, '-s', signaturePath];
  if (readFileSync(REVOKED).length) args.push('-r', REVOKED);
  const r = spawnSync(sshKeygen(), args, { input: manifestBytes });
  const text = `${r.stdout?.toString() ?? ''}${r.stderr?.toString() ?? ''}`.trim();
  return { ok: r.status === 0 && /^Good "wdb-engine-release" signature for wdb-release with ED25519 key SHA256:/m.test(text), text };
}

const arg = (name: string) => {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
};
const command = process.argv.find((a) => ['sign', 'check', 'verify', 'assets'].includes(a));

if (command === 'sign') {
  const key = arg('--key');
  if (!key || !existsSync(key)) throw new Error('usage: release-engine.ts sign --key <private key> [--commit <sha>]');
  const commit = arg('--commit') ?? execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
  // The manifest names a commit: the working tree must hold exactly that commit's engine sources.
  const dirty = spawnSync('git', ['diff', '--quiet', commit, '--', 'src/engine/applications/scripts']);
  if (dirty.status !== 0) throw new Error(`The engine sources differ from ${commit}: commit them first, then sign.`);
  const fp = execFileSync(sshKeygen(), ['-l', '-f', `${key}.pub`], { encoding: 'utf8' }).match(/SHA256:[A-Za-z0-9+/]{43}/)?.[0];
  if (!fp) throw new Error('Could not read the public key fingerprint.');
  if (!readFileSync(ALLOWED, 'utf8').includes(readFileSync(`${key}.pub`, 'utf8').trim().split(' ')[1]!)) throw new Error('This key is not in release-signing/allowed_signers.');
  const manifest = buildReleaseManifest({ version: APP_ENGINE_VERSION, sourceCommit: commit, keyFingerprint: fp, createdUtc: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z') });
  mkdirSync(DIR, { recursive: true });
  const text = manifestToText(manifest);
  writeFileSync(MANIFEST, text, 'ascii');
  rmSync(SIGNATURE, { force: true });
  execFileSync(sshKeygen(), ['-Y', 'sign', '-f', key, '-n', RELEASE_NAMESPACE, MANIFEST], { stdio: ['ignore', 'ignore', 'pipe'] });
  // Trimmed, like every embedded file after answer-file extraction (ssh-keygen accepts it).
  writeFileSync(SIGNATURE, readFileSync(SIGNATURE, 'ascii').replace(/\r/g, '').trim(), 'ascii');
  const v = verifySignature(Buffer.from(text, 'ascii'), SIGNATURE);
  if (!v.ok) throw new Error(`The new signature does not verify: ${v.text}`);
  console.log(`Signed ${manifest.releaseTag} (commit ${commit}) with ${fp}.\n${v.text}`);
} else if (command === 'check') {
  const { engineReleaseCheck } = await import('../src/engine/release');
  const { ENGINE_RELEASE } = await import('../src/engine/release');
  const c = engineReleaseCheck(APP_ENGINE_VERSION);
  // The key the manifest names must be in allowed_signers (fingerprint = SHA-256 of the key blob, base64 without padding).
  const fingerprints = readFileSync(ALLOWED, 'ascii').split('\n').map((l) => `SHA256:${createHash('sha256').update(Buffer.from(l.trim().split(' ').pop() ?? '', 'base64')).digest('base64').replace(/=+$/, '')}`);
  if (!fingerprints.includes(ENGINE_RELEASE.signer.keyFingerprint)) c.problems.push(`allowed_signers does not hold the key ${ENGINE_RELEASE.signer.keyFingerprint} the release names`);
  // The signature itself, wherever ssh-keygen exists (Windows, and most Linux build images).
  const probe = spawnSync(sshKeygen(), ['-?'], { stdio: 'ignore' });
  if (probe.error) console.warn('Engine release check: ssh-keygen not found here; the signature was not verified in this build (the deployment verifies it before running the engine).');
  else {
    const v = verifySignature(readFileSync(MANIFEST), SIGNATURE);
    if (!v.ok) c.problems.push(`the release signature does not verify: ${v.text}`);
  }
  if (c.problems.length) {
    console.error(`Engine release check failed:\n- ${c.problems.join('\n- ')}`);
    process.exit(1);
  }
  console.log(`Engine release check: the signed manifest matches the engine this site ships${probe.error ? '' : ', and its signature verifies'}.`);
} else if (command === 'verify') {
  const v = verifySignature(readFileSync(MANIFEST), SIGNATURE);
  console.log(v.text);
  if (!v.ok) process.exit(1);
} else if (command === 'assets') {
  const out = process.argv[process.argv.indexOf('assets') + 1];
  if (!out) throw new Error('usage: release-engine.ts assets <dir>');
  const { ENGINE_RELEASE, RELEASE_TEXT, releaseLinks, engineReleaseCheck } = await import('../src/engine/release');
  const { verifyText } = await import('../src/engine/release/verify-text');
  if (!engineReleaseCheck(APP_ENGINE_VERSION).ok) throw new Error('The committed release does not match the engine sources.');
  mkdirSync(out, { recursive: true });
  for (const f of engineReleaseFiles()) writeFileSync(join(out, f.name), encodeScript(f.content));
  writeFileSync(join(out, 'wdb-engine-release.json'), RELEASE_TEXT.manifest, 'ascii');
  writeFileSync(join(out, 'wdb-engine-release.json.sig'), RELEASE_TEXT.signature, 'ascii');
  writeFileSync(join(out, 'allowed_signers'), RELEASE_TEXT.allowedSigners, 'ascii');
  writeFileSync(join(out, 'VERIFY.txt'), verifyText(ENGINE_RELEASE, releaseLinks(ENGINE_RELEASE), 'release').replace(/\n/g, '\r\n'), 'ascii');
  console.log(`Wrote the ${ENGINE_RELEASE.releaseTag} release assets to ${out}.`);
} else {
  console.error('usage: release-engine.ts sign --key <key> [--commit <sha>] | check | verify | assets <dir>');
  process.exit(2);
}
