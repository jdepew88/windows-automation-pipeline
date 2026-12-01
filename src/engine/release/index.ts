import manifestText from '../../../release/application-engine/wdb-engine-release.json?raw';
import signatureText from '../../../release/application-engine/wdb-engine-release.json.sig?raw';
import allowedSignersText from '../../../release-signing/allowed_signers?raw';
import revokedKeysText from '../../../release-signing/revoked_keys?raw';
import { APP_CONFIG_SCHEMA_VERSION, RELEASE_NAMESPACE, RELEASE_PRINCIPAL, ReleaseManifestSchema, buildReleaseManifest, engineReleaseFiles, type ReleaseManifest } from './build';

export * from './build';

/** The committed release: the signed manifest, its signature and the trust files, as shipped. */
export const RELEASE_TEXT = {
  manifest: manifestText,
  signature: signatureText,
  allowedSigners: allowedSignersText,
  revokedKeys: revokedKeysText,
} as const;

export const ENGINE_RELEASE: ReleaseManifest = ReleaseManifestSchema.parse(JSON.parse(manifestText));

/** Links that never change after a deployment was generated (a tag and a commit, never main). */
export const releaseLinks = (m: ReleaseManifest = ENGINE_RELEASE) => ({
  release: `${m.sourceRepository}/releases/tag/${m.releaseTag}`,
  source: `${m.sourceRepository}/tree/${m.sourceCommit}/src/engine/applications/scripts`,
  publicKey: `${m.sourceRepository}/blob/${m.releaseTag}/release-signing/allowed_signers`,
  verifyGuide: `${m.sourceRepository}/blob/${m.releaseTag}/docs/deployment-transparency/verify-engine.md`,
});

/** One allowed_signers line of the release signer (optionally bounded in time, for key rotation). */
const KEY_LINE = new RegExp(`^${RELEASE_PRINCIPAL} namespaces="${RELEASE_NAMESPACE}"(,valid-after="\\d{8}")?(,valid-before="\\d{8}")? ssh-ed25519 [A-Za-z0-9+/=]+$`);

/**
 * Whether the committed signed manifest describes the engine this build ships: same version, same
 * configuration schema, same files and digests. The build fails when it does not (npm run build), so
 * a site whose packages would fail engine verification is never published.
 */
export function engineReleaseCheck(engineVersion: string): { ok: boolean; problems: string[] } {
  const problems: string[] = [];
  const m = ENGINE_RELEASE;
  if (manifestText !== manifestText.trim() || /\r/.test(manifestText) || /[^\x20-\x7e\n]/.test(manifestText)) problems.push('the signed manifest must be ASCII with LF line ends and no surrounding whitespace');
  if (m.version !== engineVersion) problems.push(`the signed release is engine ${m.version}, the package ships engine ${engineVersion}`);
  if (m.configSchemaVersion !== APP_CONFIG_SCHEMA_VERSION) problems.push(`the signed release reads configuration schema ${m.configSchemaVersion}, not ${APP_CONFIG_SCHEMA_VERSION}`);
  const current = buildReleaseManifest({ version: m.version, sourceCommit: m.sourceCommit, keyFingerprint: m.signer.keyFingerprint, createdUtc: m.createdUtc });
  // ASCII only: the verifier's text hash (BOM, trim, line ends) is exact for ASCII; Windows PowerShell 5.1 reads a BOM-less copy as ANSI.
  for (const f of engineReleaseFiles()) if (/[^\t\r\n\x20-\x7e]/.test(f.content)) problems.push(`${f.name} contains non-ASCII characters`);
  if (JSON.stringify(current.files) !== JSON.stringify(m.files)) problems.push(`the engine files differ from the signed release ${m.releaseTag}: sign a new release (scripts/release-engine.ts)`);
  if (!/^-----BEGIN SSH SIGNATURE-----\n[A-Za-z0-9+/=\n]+\n-----END SSH SIGNATURE-----$/.test(signatureText)) problems.push('the release signature is not a trimmed SSH signature');
  if (!allowedSignersText || !allowedSignersText.split('\n').every((l) => KEY_LINE.test(l))) problems.push('release-signing/allowed_signers must hold only ed25519 keys of the release signer for the release namespace');
  return { ok: problems.length === 0, problems };
}
