# BitLocker without a compatible TPM

This guide comes with deployments that turn on **Allow BitLocker without a compatible TPM**
(Setup > Drive encryption). It explains what WDB configured, what it deliberately did not do, and how to
encrypt the system drive yourself and keep the recovery information safe.

## What WDB configured

One Group Policy setting, written during Windows configuration (the specialize pass):

    Computer Configuration > Administrative Templates > Windows Components > BitLocker Drive Encryption >
    Operating System Drives > Require additional authentication at startup
      = Enabled, with "Allow BitLocker without a compatible TPM" ticked

The registry values are the ones the Group Policy editor writes for that choice (policy
`ConfigureAdvancedStartup` in Windows' `VolumeEncryption.admx`), under
`HKLM\SOFTWARE\Policies\Microsoft\FVE`:

| Value | Data | Meaning |
|---|---|---|
| UseAdvancedStartup | 1 | The policy is enabled |
| EnableBDEWithNoTPM | 1 | BitLocker may be used without a compatible TPM |
| UseTPM | 2 | TPM-only startup: allowed (the policy default) |
| UseTPMPIN | 2 | TPM + PIN: allowed (default) |
| UseTPMKey | 2 | TPM + startup key: allowed (default) |
| UseTPMKeyPIN | 2 | TPM + PIN + startup key: allowed (default) |

The four TPM options stay at "allowed", so a computer that does have a TPM can still use it.
If a startup-authentication policy already exists, WDB leaves it unchanged.

The health report lists the policy as configured. It records protector *types* only, never keys.

## What WDB does not do

- It does not start encryption, add protectors or suspend or resume BitLocker.
- It does not create, ask for, store or transmit a startup password, USB startup key or recovery password.
- It does not clear, disable, take ownership of or otherwise change a TPM, and does not change Secure Boot,
  even when the Windows 11 Setup TPM or Secure Boot check was bypassed.
- It does not change Windows' own automatic device encryption (that is a separate setting, Security >
  "Prevent automatic device encryption").

**Bypassing the TPM check is not the same thing.** The Windows 11 Setup bypass only lets Setup continue on
hardware without TPM 2.0. BitLocker still refuses to run without a TPM unless this policy is set. The two
options are independent: choose either, both or neither.

**Editions:** BitLocker Drive Encryption is in Windows 11 (and 10) Pro, Pro for Workstations, Enterprise and
Education. Windows Home has only device encryption, which needs a TPM; on Home the policy has no effect.

## When to encrypt

Encryption is a manual task for after the deployment. Wait until:

1. Windows Update has finished and no restart is pending;
2. drivers, applications and Office are installed;
3. you have read the deployment report and the health report and are satisfied with them.

A deployment that is still restarting, updating or installing is not the time to add a startup password.

## Turning BitLocker on

Control Panel > System and Security > BitLocker Drive Encryption > **Turn on BitLocker** for the
Windows drive. Without a TPM, Windows offers two ways to unlock the drive at each start:

- **Enter a password** (a startup password)
- **Insert a USB flash drive** (a USB startup key)

Then it asks how to back up the recovery key, and whether to encrypt used space only or the entire drive.
For a freshly installed drive, "used disk space only" is quicker and sufficient.
Run the BitLocker system check when offered: it restarts once to prove the startup method works before
encrypting.

Command-line check of the result (shows protector types and status, never the key unless you ask for it):

    manage-bde -status C:

## Unlock methods compared

**Startup password.** Typed before Windows starts, on a simple pre-boot screen. Use a long passphrase.
The pre-boot screen uses a basic keyboard layout, so avoid characters that move between layouts.
Without a TPM there is no hardware limit on guessing attempts against a copied disk, so length matters more
than with a TPM PIN.

**USB startup key.** A small key file (`.BEK`) on an ordinary USB flash drive, needed at every start.
The firmware must be able to read USB drives before Windows starts. Anyone holding the flash drive can
start the computer, so keep it separate from the computer, and keep a recovery password in case it is lost.

**TPM-backed encryption** (for computers that have, or later get, a TPM). The TPM releases the key only when
the start-up chain is unchanged, and limits PIN guessing. TPM + PIN is the strongest common choice; TPM alone
starts without any prompt. This guide's policy keeps these options allowed.

## Recovery password and backups

When BitLocker is turned on, Windows creates a **48-digit recovery password**. You need it when the
startup password is forgotten, the USB key is lost, or hardware or firmware changes trigger recovery.
Without it, the data cannot be recovered. Keep at least two copies, in different places, never only on the
encrypted drive:

- **Printed offline copy.** "Print the recovery key". Store the paper somewhere safe and away from the computer.
- **Saved file in an encrypted archive.** "Save to a file" (on another drive), then keep that file inside an
  encrypted archive (for example 7-Zip with AES-256) or a password manager's secure note. The archive's own
  password must be remembered separately; delete the unencrypted copy afterwards.
- **Microsoft account (optional).** Windows offers "Save to your Microsoft account" when you are signed in with
  one; the key is then listed at https://aka.ms/myrecoverykey. WDB's default local account does not upload it.
  This is optional.

WDB never puts a recovery password in its reports, telemetry, diagnostics exports, shared profiles or any
remote service. Do not paste one into a support request or an exported diagnostics folder.

## Hardware security keys

BitLocker's operating-system pre-boot protectors are the TPM (alone or with a PIN and/or startup key), a
startup password, a USB startup key and the recovery password. Standard **FIDO2/U2F security keys** (such as
a YubiKey used for website sign-in) are not BitLocker pre-boot protectors and do not replace a TPM: BitLocker
does not ask them for anything before Windows starts, and Windows Hello (including fingerprint) is only
available after Windows has started. BitLocker's smart-card protector applies to data drives, not the
Windows drive.

WDB has not verified, and does not claim, that a YubiKey with a fingerprint reader, or a USB drive with its
own hardware encryption (for example a keypad drive), works as a startup-key store. A startup key must be on a
drive the firmware sees as ordinary USB storage at power-on. Test any such device with a recovery password at
hand before relying on it.

## Undoing the policy

Set the Group Policy back to "Not configured" (`gpedit.msc`), or delete the six values above. This does not
decrypt a drive that is already encrypted; use "Turn off BitLocker" for that.
