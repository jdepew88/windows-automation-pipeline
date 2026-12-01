# Signing application engine releases (maintainers)

## Key

- Algorithm: Ed25519, used through `ssh-keygen -Y sign` (SSH signature format, namespace
  `wdb-engine-release`, principal `wdb-release`).
- Public key: [`release-signing/allowed_signers`](../../release-signing/allowed_signers); fingerprint
  `SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs` (created 2026-11-30).
- Private key: kept offline by the maintainer, outside the repository
  (`%USERPROFILE%\.wdb-release-signing\`, readable by that account only). It must never be committed,
  put into a package, the website, a CI secret or a generated profile. Keep an offline backup
  (for example an encrypted USB stick) and consider adding a passphrase (`ssh-keygen -p -f <key>`);
  signing then asks for it.
- Optional: also add the public key to the maintainer's GitHub account as an SSH **signing** key,
  so it is listed independently of this repository.

## Releasing an engine version

1. Change the engine (`src/engine/applications/scripts/`) and its version (`APP_ENGINE_VERSION`
   and `$script:EngineVersion`). Commit.
2. Sign, from the repository root (the engine sources must equal the commit being signed):

   ```text
   npx vite-node scripts/release-engine.ts sign --key %USERPROFILE%\.wdb-release-signing\wdb-release-ed25519
   ```

   This writes `release/application-engine/wdb-engine-release.json` (source commit, configuration
   schema, the SHA-256 of every engine file) and its signature, then verifies the signature with
   Windows' ssh-keygen. Commit both files.
3. `npm run build` refuses to build a site whose engine does not match the signed manifest, whose
   `allowed_signers` lacks the signing key, or (wherever `ssh-keygen` is available to the build)
   whose signature does not verify (`scripts/release-engine.ts check`). `npm run deploy` runs the
   same build.
4. After the merge, tag the source commit and publish the release assets:

   ```text
   git tag app-engine-1.9.0 <sourceCommit>
   npx vite-node scripts/release-engine.ts assets <folder>
   gh release create app-engine-1.9.0 <folder>/* --title "Application engine 1.9.0" --notes-file ...
   ```

   The assets are the three engine files exactly as packaged, the signed manifest, its signature,
   `allowed_signers` and `VERIFY.txt`. State the key fingerprint in the release notes.

A SHA-256 list next to an executable proves nothing by itself (whoever replaces one can replace the
other); the signature over the manifest, checked against a key obtained independently, is what
binds the files to the key holder.

## Rotation

1. Create the new key and add its line to `allowed_signers` with `valid-after="YYYYMMDD"`; give the
   old line `valid-before="YYYYMMDD"`. Both formats are accepted by `ssh-keygen -Y verify` and by
   the build check.
2. Sign the next release with the new key. Packages pin the key fingerprint of their release, so
   each package trusts exactly the key its release was signed with.
3. Publish the new fingerprint in the release notes, the README and on the website.

## Revocation

If a key is lost or exposed: add its public key line (`ssh-ed25519 AAAA...`) to
`release-signing/revoked_keys`, rotate to a new key, sign a new release and publish. New packages
then refuse anything signed with the revoked key. Packages built before the revocation cannot learn
of it (they verify offline); tell users to download the deployment again, and say so in the release
notes and on the website.
