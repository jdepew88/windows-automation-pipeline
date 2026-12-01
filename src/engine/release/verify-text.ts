import { RELEASE_NAMESPACE, RELEASE_PRINCIPAL, type ReleaseManifest } from './build';

/**
 * How to verify the application engine independently (VERIFY.txt in the package and in the GitHub
 * Release). The trust anchor is the public key published with the release tag: never the copy in the
 * package being checked, which an attacker who replaced the package could have replaced too.
 */
export function verifyText(m: ReleaseManifest, links: { release: string; source: string; publicKey: string; verifyGuide: string }, where: 'package' | 'release'): string {
  const dir = where === 'package' ? 'E:\\WindowsDeployment\\release\\' : '';
  const scripts = where === 'package' ? 'E:\\WindowsDeployment\\scripts\\applications\\' : '';
  const width = Math.max(...m.files.map((f) => f.name.length));
  return `Verifying the Windows Deployment Builder application engine ${m.version} (${m.releaseTag})
${'='.repeat(70)}

The application engine is the PowerShell code that installs the selected applications. It is the
same for every deployment; what to install is data (applications-config.json and
winget-packages.json). Each engine version is published as a signed release:

  Release     : ${links.release}
  Source code : ${links.source}
                (commit ${m.sourceCommit})
  Signer      : ${RELEASE_PRINCIPAL}, Ed25519 key ${m.signer.keyFingerprint}
  Guide       : ${links.verifyGuide}

Before it starts the engine, the deployment checks the signature with Windows' own
ssh-keygen.exe and every engine file against the signed SHA-256 digests, and does not run an
engine that fails. That check uses the public key inside this package, so it detects a damaged
engine or one from another release, but not a package someone changed deliberately (they could
replace the key too). To rule that out, check the signature yourself with the public key from
the release tag, as below.

1. Get the public key independently, not from this ${where === 'package' ? 'USB drive or ZIP' : 'download'}:
     ${links.publicKey}
   Save that one line as a file named allowed_signers. Its fingerprint must be
     ${m.signer.keyFingerprint}

2. Check the signature of the release manifest (Command Prompt, not PowerShell):
     C:\\Windows\\System32\\OpenSSH\\ssh-keygen.exe -Y verify -f allowed_signers -I ${RELEASE_PRINCIPAL} -n ${RELEASE_NAMESPACE} -s "${dir}wdb-engine-release.json.sig" < "${dir}wdb-engine-release.json"
   Expected:
     Good "${RELEASE_NAMESPACE}" signature for ${RELEASE_PRINCIPAL} with ED25519 key ${m.signer.keyFingerprint}
   Anything else: do not use this ${where === 'package' ? 'deployment' : 'download'}.

3. Check that the engine files are the signed ones (PowerShell):
     Get-FileHash "${scripts}<file>" -Algorithm SHA256
   Each hash must equal the "sha256" of that file in wdb-engine-release.json:
${m.files.map((f) => `     ${f.name.padEnd(width)}  ${f.sha256}`).join('\n')}

What a good result means: these engine files are exactly the ones the holder of the WDB release
key signed for ${m.releaseTag}. It does not mean the applications WinGet installs are safe: WinGet
checks each installer against the SHA-256 in its manifest, and the installation report
(C:\\ProgramData\\WindowsDeploymentBuilder\\Applications\\audit.txt) shows what was downloaded.
`;
}
