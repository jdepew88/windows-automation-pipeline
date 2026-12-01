# Deployment transparency and the signed application engine

Windows Deployment Builder (WDB) is open source. This page explains what a deployment installs,
where the software comes from, what code runs on the computer, how to check that code yourself,
and what the protections do and do not guarantee.

- [verify-engine.md](verify-engine.md): check a deployment's engine independently, step by step.
- [release-signing.md](release-signing.md): how engine releases are signed, key rotation and revocation.
- [audit-schema.md](audit-schema.md): the installation report (`audit.json`, `audit.txt`).

## What a deployment installs, and from where

You choose applications on the website (profiles, single applications, removals). Before you
download the package, **Review Install** (Deployment package page, and the Final Review of Quick
Deployment) lists the effective selection: each application once, with its exact WinGet identity
(`Mozilla.Firefox`), source (the WinGet community repository or the Microsoft Store), version
constraint (normally "latest available"), scope, whether it installs unattended, how its
installation is verified, its known limitations and which profile selected it.

The website never downloads an installer. On the target computer WinGet resolves each package
from its manifest in the WinGet community repository (`github.com/microsoft/winget-pkgs`): the
manifest names the installer URL, the installer type and its SHA-256. WinGet refuses an
installer whose SHA-256 differs from the manifest. For most packages WDB first runs
`winget download` (download-first), checks the file's SHA-256 against WinGet's manifest itself,
then hands the verified file to `winget install`. Microsoft Store packages and packages that need a
person are installed by `winget install` directly.

Review Install keeps three kinds of information apart:

| | Where it comes from |
|---|---|
| **Planned** | The website: package, source, version constraint, verification, limitations. |
| **Known only on the target computer** | Installer URL, file name, SHA-256, the version WinGet actually offers, whether the application is already installed. |
| **Confirmed during the deployment** | The installation report on the target computer (below). |

"Last seen in winget-pkgs" is the version WDB found when it last checked the catalog, with the date
of that check; WinGet may install a newer one.

## What the deployment JSON contains

`applications-config.json` and `winget-packages.json` describe **what** to install, as data:
package identifiers, sources, an optional version, scope, the catalog's installation evidence
(Apps & Features names, files, app packages) and timing limits. They contain no commands. The
engine (engine 1.9.0):

- accepts only the fields it defines; an entry with any other field is refused and reported;
- validates every identifier, source, version and scope against strict patterns and checks every
  WinGet argument again before it runs WinGet (`[A-Za-z0-9._+-]` tokens, fixed options);
- starts WinGet with an argument list, never through a shell; nothing in the configuration is ever
  evaluated (`Invoke-Expression` or similar is not used anywhere in the engine);
- refuses an Additional Software entry whose file name is a path, whose installer arguments contain
  quotes or shell characters, or whose download address carries a user name or password. Such
  entries run only when their SHA-256 matches and they carry a valid Authenticode signature.

`Windows-Deployment-Builder.json` (the reusable profile at the root of the ZIP) is a website
profile, not something the deployment runs.

## The engine: fixed, versioned, signed

The application engine (`ApplicationEngine.ps1`, `WinGetBootstrap.ps1`,
`Install-ApplicationEngine.ps1`, and the settings-restore library `WdbMigration.ps1` when a
deployment restores application settings) is the same for every deployment; WDB never generates
the engine from the applications you select. (The one script the engine writes at run time is a
fixed wrapper that runs `winget` as the signed-in user, built only from validated tokens.) Each engine version is published as a GitHub Release (tag
`app-engine-<version>`) with a release manifest listing the SHA-256 of every engine file, the
source commit and the configuration schema it reads. The manifest is signed with the WDB release
key (Ed25519, `ssh-keygen -Y sign`, namespace `wdb-engine-release`). The private key is kept
offline by the maintainer: it is not in the repository, a package, the website or a CI system.

Every deployment package carries, under `WindowsDeployment\`:

```text
scripts\applications\ApplicationEngine.ps1 (and the two other engine files)
release\wdb-engine-release.json      signed release manifest
release\wdb-engine-release.json.sig  its signature
release\allowed_signers              the WDB release public key
release\VERIFY.txt                   how to check it yourself
```

and its `deployment-manifest.json` pins the exact release (`engineRelease`: version, tag, source
commit, key fingerprint, the manifest's SHA-256). The Deployment package page links to the exact
source commit and release tag of the engine a package uses, never to `main`.

**Before the engine starts** (first launch, every relaunch by the monitor, every recovery-tool
action that would run it, and before the recovery tool even loads its code), the deployment
verifies the copy in its staged package. The installer copies those verified files into
`C:\ProgramData\WindowsDeploymentBuilder\Applications` (Administrators only) and checks each copy;
the scheduled task then runs that copy at sign-in and hourly without checking it again. The
deployment:

1. checks that the release manifest is the one the package was built with (SHA-256);
2. checks its signature with **Windows' own `ssh-keygen.exe`** (`C:\Windows\System32\OpenSSH`,
   verified to be signed by Microsoft): the verifier is not taken from the package;
3. requires the signing key to be the pinned WDB release key, honouring `revoked_keys`;
4. requires the signed release to be exactly the pinned version and configuration schema (no
   silent substitution of another engine, newer or older);
5. checks every engine file against the signed SHA-256 (line ends normalised, as Windows Setup
   writes the copies it extracts from the answer file), and that the installer it is about to
   start is one of them;
6. refuses a package whose engine is 1.9.0 or later but names no signed release.

All of this works offline; GitHub is never contacted during installation. It takes about 0.2 s.

**What this check is, and what it is not.** The check uses what the package itself contains: the
pinned key fingerprint, the public key and the verifier's own code are package files. It reliably
detects a damaged or changed engine, an engine from another release, and a package that mixes
files of different builds. It is **not** a defence against someone who deliberately edits the
package: whoever can change the engine can change the package's manifest and key as well, and
then the package is internally consistent again. The security boundary is the **independent**
check of the package with the key published at the release tag ([verify-engine.md](verify-engine.md)),
which VERIFY.txt and the website's "Signed application engine" card lead to.

**When verification fails** the engine is not run, nothing is downloaded instead, and there is no
switch that skips the check. The application stage is reported as not started with the reason (for example
`EngineModified`, `SignatureInvalid`, `UntrustedKey`, `VersionMismatch`, `MissingFiles`,
`VerifierUnavailable`) in the progress window, the deployment monitor, the activity log and the
final report. Windows Update and the other stages continue. Do not use that package: download the
deployment again from the website, or check it as described in `VERIFY.txt`. If the Windows
OpenSSH client was removed, add it again (Settings > System > Optional features > OpenSSH Client)
and run the recovery tool.

## During the installation: progress, details and the installation report

The progress window and the deployment monitor show a plain summary, for example
**Installing applications - 80 of 160**, the current application, and the counts verified,
failed and waiting. **Show details** (monitor) or **D** (progress window) adds, per application:
publisher, exact package ID and source, requested and resolved version, installer URL and file
name (as WinGet's manifest states them), cache file, expected and actual SHA-256, the hash check,
the publisher signature of exe and msi installers, the installation method, timing, what it waits
for, the result, and a timeline of real state changes:

```text
14:32:08  Queued: winget package Mozilla.Firefox (latest available version)
14:32:10  Download started (winget download winget:Mozilla.Firefox)
14:32:24  Download completed: Firefox Setup 133.0.exe 133.0 (64.2 MB, 14 s)
14:32:24  SHA-256 verified against WinGet's manifest (...); publisher signature valid (Mozilla Corporation)
14:32:31  Installing: Attempt 1.
14:32:31  WinGet installation started with the verified download
14:32:54  WinGet installation ended: exit code 0 after 23 s
14:32:56  Installation verification passed: ...
```

(Illustrative; the real timeline has the real times.) Windows Update keeps its own lines; the
timeline of an application only shows that application.

The engine writes the report to `C:\ProgramData\WindowsDeploymentBuilder\Applications\audit.txt`
and `audit.json` (when something changed, at most every 15 seconds, and at the end).
**Save detailed log** (monitor) and **L** (progress window, saves to the desktop) export it.
Nothing is invented: an installer WinGet downloaded itself during the installation shows
"WDB recorded no URL or hash" (WinGet still checked its hash). A downloaded file is never called
verified unless its SHA-256 matched WinGet's manifest, and a successful `winget install` exit code
is reported separately from the installation verification.

Secrets: the report is built from an allowlist of fields, not from raw command output (the
messages it carries are the engine's own, a few of which quote WinGet). Every text is cleaned
(control, invisible and direction-changing characters removed) and masked (`password=`, `token=`,
`key=`, product keys, user names and passwords in URLs, credential-like query parameters such as
`sig=` or `X-Amz-Signature=`, and the user name in `C:\Users\<name>` paths); downloaded files are
shown by file name. Verification notes can still name the Windows account the applications were
installed for. The monitor and the progress window read the report again through a second
allowlist.

Cost (measured on a desktop PC): the engine verification takes about 0.2 s per launch. The audit
adds one Authenticode check per downloaded exe or msi (about 0.3 s per 100 MB, reading a file that
was just hashed) and, when something changed, a JSON and text write at most every 15 seconds
(about 0.5 s for 160 applications with a dozen events each; about 1 MB of JSON). No extra WinGet
query is made per package, and downloads keep running in their own processes meanwhile.

## What these protections do and do not guarantee

| Threat | What helps | What remains |
|---|---|---|
| Network interception (installers) | WinGet's SHA-256 check against the manifest; WDB's own check of downloaded files | Relies on the manifest from the WinGet source (served over HTTPS and signed by Microsoft for the default source). HTTPS alone does not prove who published an installer. |
| Modified configuration JSON | Strict schema, no commands, argument allowlist, refusal of unknown package fields; the data folder must be a plain local folder (the deployment's own) and task names plain names | A modified configuration can still select different (valid) packages or change limits and timing. Unknown top-level fields are ignored, not refused. Check the ZIP you use. |
| Malicious package identifiers | Identifier and source patterns; structured process start | A valid identifier of an unwanted package is installed like any other. |
| Damaged, mixed or naively changed engine | Signed release, checked with Windows' ssh-keygen before every start | A deliberate edit of the package can also change its manifest and key (next row). |
| Package deliberately changed or replaced (engine, manifest, signature and key together) | Not detectable from inside the package. **Verify independently** with the key published at the release tag ([verify-engine.md](verify-engine.md)); the website and VERIFY.txt show the fingerprint. | Users who skip the independent check trust whoever gave them the ZIP. |
| Compromised website JavaScript | Same as above: the package could be built with another key; the published fingerprint and the GitHub release reveal it | Build packages only from the official site, and verify. |
| Compromised GitHub account or release assets | The private key is not on GitHub; an attacker cannot sign a release | They could publish a different key on GitHub. Compare the fingerprint in several places (release notes, this repository at the tag, the website). |
| Compromised signing key | Rotation and revocation (`revoked_keys`) for new packages and for independent checks | Each package trusts exactly the key its release was signed with; packages built before the revocation still trust it. Tags can be moved: compare the fingerprint, not just the link. |
| Malicious upstream software | None from WDB: WinGet installs what the publisher released | Signatures and hashes show that a file is the one published, not that it is safe. |
| A compromised or malicious target computer | None | An administrator on the target computer can change anything after verification. |

Nothing here makes a deployment impossible to compromise; it makes the engine and the installed
software verifiable and the installation record honest.

Not covered by engine signing (they are part of the deployment package and its own SHA-256
manifest): the orchestrator, the Windows Update, driver, Office and health engines, and the
Application Manager download. They may follow the same release process later.
