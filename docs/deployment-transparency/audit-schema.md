# Installation report schema (`audit.json`, schema 1)

Written by the application engine (1.9.0 and later) to
`C:\ProgramData\WindowsDeploymentBuilder\Applications\audit.json`, together with `audit.txt` (the
same content as text). Built from allowlisted fields; every text is cleaned and secrets are masked.
Fields that WDB did not observe are empty or `null`; nothing is filled in by guess.

```text
format          "windows-deployment-builder/application-audit"
schemaVersion   1
generatedUtc    ISO 8601
engine          { component: "application-engine", version, verification: null | {
                  status: Verified | NotPinned | Failed, message, releaseTag, keyFingerprint, atUtc } }
summary         { total, installedAndVerified, installing, failed, attention, notAttempted, skipped, waiting, current }
packages[]      one per selected application (applications you left out are not listed):
  key               "<source>:<id>" (lower case)
  name, publisher   from the configuration (publisher: the catalog's, may be empty)
  packageIdentifier, source
  planned           { version: "latest" | pinned version, scope, method }      <- from the configuration
  status            engine status (Pending, Installing, Succeeded, AlreadyInstalled, Failed, ...)
  phase             Download not started | Downloading | Hash verified, waiting for installation |
                    Waiting for installation | Installing | Verification pending | Installed and verified |
                    Verification failed | Failed | Requires attention | Restart required | Not attempted | Skipped
  verification      Verified | Pending | Failed | NotApplicable | ""
  resolvedVersion   the version installed or downloaded (observed)
  installMethod     cache (winget install with the verified download) | online (WinGet downloaded it) | ""
  attempts, exitCode, message, waitingReason
  download          observed by WDB's download-first step (recorded = true), else empty:
                    { status, recorded, installerUrl (from WinGet's manifest; credentials removed),
                      fileName, cacheFile, bytes, expectedSha256 (manifest), actualSha256 (file),
                      hashStatus: Verified | Mismatch | "", signature: null | { status, signer },
                      startedUtc, endedUtc, seconds }
  install           { startedUtc, endedUtc, seconds }     (winget install, all attempts)
  events[]          { atUtc, text }: real changes of state, at most 40 (the first 8 and the latest)
additionalSoftware[]  { id, name, status, message, events[] }
notes[]           how to read planned versus observed fields
```

`signature.status` is the Windows Authenticode result for exe and msi installers
(`Valid`, `NotSigned`, `HashMismatch`, `UnknownError`, ...) or `NotChecked` for other types. It is
recorded for information: many legitimate installers are unsigned, and the SHA-256 check against
WinGet's manifest is the integrity check.
