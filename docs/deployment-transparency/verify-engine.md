# Verify a deployment's application engine yourself

This checks that the engine in a deployment ZIP or on a prepared USB drive is exactly the one the
WDB release key signed. You need Windows 10 1809 or later (the OpenSSH client is part of Windows;
`C:\Windows\System32\OpenSSH\ssh-keygen.exe`) and nothing else.

**The point of doing this by hand:** the deployment checks its engine automatically before it
runs it, but with the public key that is inside the package. Someone who replaced the whole package
could replace that key as well. Here you use the key published with the release instead.

## 1. Get the public key, not from the package

Open the release tag named in `WindowsDeployment\release\VERIFY.txt` (for example
`app-engine-1.9.0`) on GitHub and its public key:

```text
https://github.com/jdepew88/windows-automation-pipeline/blob/app-engine-1.9.0/release-signing/allowed_signers
```

Save that single line as a file called `allowed_signers`. Its fingerprint must be the one shown on
the website's Deployment package page ("Signed application engine") and in the release notes:

```text
SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs
```

To see the fingerprint of the key you saved: save the line's last two words as `key.pub` and run
`ssh-keygen -l -f key.pub`.

## 2. Check the signature

In **Command Prompt** (the `<` redirection is a Command Prompt feature), with the USB drive as `E:`:

```bat
C:\Windows\System32\OpenSSH\ssh-keygen.exe -Y verify -f allowed_signers -I wdb-release -n wdb-engine-release -s "E:\WindowsDeployment\release\wdb-engine-release.json.sig" < "E:\WindowsDeployment\release\wdb-engine-release.json"
```

The only good answer is:

```text
Good "wdb-engine-release" signature for wdb-release with ED25519 key SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs
```

On a drive where the files were copied from the answer file by Windows Setup (`C:\Windows\Setup\Scripts`),
line ends differ; check the ZIP or the USB drive instead.

## 3. Check the engine files

In PowerShell:

```powershell
Get-FileHash E:\WindowsDeployment\scripts\applications\*.ps1 -Algorithm SHA256
Get-Content E:\WindowsDeployment\release\wdb-engine-release.json
```

Every file the signed manifest lists must have the `"sha256"` it states (`WdbMigration.ps1` is there
only when the deployment restores application settings). `VERIFY.txt` lists them too. The same files are attached to the GitHub Release; their hashes are identical.

## 4. Read the source

The signed manifest names the source commit (`sourceCommit`). The code at
`https://github.com/jdepew88/windows-automation-pipeline/tree/<sourceCommit>/src/engine/applications/scripts`
is the engine you just checked (the package files add CRLF line ends and a UTF-8 byte order mark).

## What a good result does not mean

It shows that the engine is the signed one. It does not check the applications: WinGet checks each
installer against the SHA-256 in its manifest, and the installation report on the target computer
(`C:\ProgramData\WindowsDeploymentBuilder\Applications\audit.txt`) records what was downloaded and
installed. See [README.md](README.md) for what the protections do and do not cover.
