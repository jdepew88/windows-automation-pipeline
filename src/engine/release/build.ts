import { z } from 'zod';
import engineSource from '../applications/scripts/ApplicationEngine.ps1?raw';
import bootstrapSource from '../applications/scripts/WinGetBootstrap.ps1?raw';
import installerSource from '../applications/scripts/Install-ApplicationEngine.ps1?raw';
import migrationSource from '../migration/scripts/WdbMigration.ps1?raw';
import { sha256, utf8 } from '../deployment/sha256';

/**
 * The signed application engine release (docs/deployment-transparency/README.md).
 *
 * The engine (ApplicationEngine.ps1, WinGetBootstrap.ps1, Install-ApplicationEngine.ps1) is the same
 * for every deployment: what a deployment installs is data (applications-config.json and
 * winget-packages.json), never generated code. Each engine version is published as a GitHub Release
 * whose manifest (release/application-engine/wdb-engine-release.json) lists the SHA-256 of every
 * engine file and is signed with the WDB release key (ssh-keygen -Y sign, Ed25519; the private key
 * is kept offline by the maintainer and is never in the repository, a package or the website).
 *
 * Every deployment carries the engine, the signed manifest, its signature and the trusted public key
 * under WindowsDeployment\release\. Before the engine is started, the deployment checks the
 * signature with Windows' own ssh-keygen.exe and the engine files against the signed digests, and
 * does not run an engine that fails. Independently of the package, anyone can check the same files
 * against the public key published with the release tag (VERIFY.txt).
 */

export const RELEASE_COMPONENT = 'application-engine';
/** ssh-keygen -Y sign/verify namespace: a signature made for anything else never verifies here. */
export const RELEASE_NAMESPACE = 'wdb-engine-release';
/** The signer identity (the principal in allowed_signers). */
export const RELEASE_PRINCIPAL = 'wdb-release';
export const RELEASE_REPOSITORY = 'https://github.com/jdepew88/windows-automation-pipeline';
export const RELEASE_MANIFEST_FORMAT = 'windows-deployment-builder/engine-release';
/** Where the release files sit in the package (and, embedded, in the answer file). */
export const RELEASE_DIR = 'release';
export const RELEASE_MANIFEST_FILE = 'wdb-engine-release.json';
export const RELEASE_SIGNATURE_FILE = 'wdb-engine-release.json.sig';
export const ALLOWED_SIGNERS_FILE = 'allowed_signers';
export const REVOKED_KEYS_FILE = 'revoked_keys';
/** The applications-config.json schema this engine reads (applicationsConfig().schemaVersion). */
export const APP_CONFIG_SCHEMA_VERSION = 1;

const crlf = (s: string): string => s.replace(/\r?\n/g, '\r\n');

/** Bytes as the package ships them: .ps1 files are UTF-8 with a BOM (Windows PowerShell 5.1). */
export function encodeScript(content: string): Uint8Array {
  const body = utf8(content);
  const out = new Uint8Array(body.length + 3);
  out.set([0xef, 0xbb, 0xbf]);
  out.set(body, 3);
  return out;
}

/** What the answer-file extraction writes, hashed (LF, trimmed, UTF-8): Get-WddTextHash. */
export const releaseTextHash = (content: string): string => sha256(utf8(content.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n').trim()));

export interface EngineReleaseFile {
  name: string;
  /** Path inside WindowsDeployment\ (forward slashes). */
  packagePath: string;
  content: string;
  /** false: in a package only when needed (WdbMigration.ps1 with a settings restore); verified whenever it is there. */
  required: boolean;
}

/** The engine files of a release, exactly as the deployment package contains them. */
export function engineReleaseFiles(): EngineReleaseFile[] {
  return [
    { name: 'ApplicationEngine.ps1', packagePath: 'scripts/applications/ApplicationEngine.ps1', content: crlf(engineSource), required: true },
    { name: 'WinGetBootstrap.ps1', packagePath: 'scripts/applications/WinGetBootstrap.ps1', content: crlf(bootstrapSource), required: true },
    { name: 'Install-ApplicationEngine.ps1', packagePath: 'scripts/applications/Install-ApplicationEngine.ps1', content: crlf(installerSource), required: true },
    // The settings-restore library the engine loads when a deployment restores application settings.
    { name: 'WdbMigration.ps1', packagePath: 'scripts/applications/WdbMigration.ps1', content: crlf(migrationSource), required: false },
  ];
}

const Sha = z.string().regex(/^[0-9A-F]{64}$/);
export const ReleaseManifestSchema = z
  .object({
    format: z.literal(RELEASE_MANIFEST_FORMAT),
    formatVersion: z.literal(1),
    component: z.literal(RELEASE_COMPONENT),
    version: z.string().regex(/^\d+\.\d+\.\d+$/),
    releaseTag: z.string().regex(/^app-engine-\d+\.\d+\.\d+$/),
    sourceRepository: z.literal(RELEASE_REPOSITORY),
    sourceCommit: z.string().regex(/^[0-9a-f]{40}$/),
    configSchemaVersion: z.number().int().min(1),
    createdUtc: z.string(),
    signer: z.object({ principal: z.literal(RELEASE_PRINCIPAL), namespace: z.literal(RELEASE_NAMESPACE), keyFingerprint: z.string().regex(/^SHA256:[A-Za-z0-9+/]{43}$/) }).strict(),
    files: z
      .array(
        z
          .object({
            name: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9.-]{0,63}\.ps1$/),
            packagePath: z.string().regex(/^scripts\/applications\/[A-Za-z0-9][A-Za-z0-9.-]{0,63}\.ps1$/),
            size: z.number().int().positive(),
            sha256: Sha,
            textSha256: Sha,
            required: z.boolean(),
          })
          .strict(),
      )
      .min(1),
  })
  .strict();
export type ReleaseManifest = z.infer<typeof ReleaseManifestSchema>;

/** Builds the (unsigned) manifest for the current engine sources; the release script signs it. */
export function buildReleaseManifest(opts: { version: string; sourceCommit: string; keyFingerprint: string; createdUtc: string }): ReleaseManifest {
  return ReleaseManifestSchema.parse({
    format: RELEASE_MANIFEST_FORMAT,
    formatVersion: 1,
    component: RELEASE_COMPONENT,
    version: opts.version,
    releaseTag: `app-engine-${opts.version}`,
    sourceRepository: RELEASE_REPOSITORY,
    sourceCommit: opts.sourceCommit,
    configSchemaVersion: APP_CONFIG_SCHEMA_VERSION,
    createdUtc: opts.createdUtc,
    signer: { principal: RELEASE_PRINCIPAL, namespace: RELEASE_NAMESPACE, keyFingerprint: opts.keyFingerprint },
    files: engineReleaseFiles().map((f) => {
      const bytes = encodeScript(f.content);
      return { name: f.name, packagePath: f.packagePath, size: bytes.length, sha256: sha256(bytes), textSha256: releaseTextHash(f.content), required: f.required };
    }),
  });
}

/** The manifest text as signed: ASCII JSON, LF line ends, no surrounding whitespace (it survives answer-file extraction byte for byte). */
export const manifestToText = (m: ReleaseManifest): string => JSON.stringify(m, null, 2);

