# Consistent File Explorer folder views (schema 20)

Two independent File Explorer preferences, both on by default for new deployments (including the owner default). Profiles saved before schema 20 are migrated with both off, so they generate what they did before; an explicit choice in an imported schema 20 profile is kept.

| Setting | Profile field | What WDB writes |
|---|---|---|
| Turn off automatic file grouping | `explorer.disableAutoGrouping` | A per-user copy of Windows' folder type defaults (`HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\FolderTypes`, copied once from HKLM if absent), with `TopViews\{…}\GroupBy` cleared |
| Turn off automatic folder type detection | `explorer.disableFolderTypeDiscovery` | `HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders\Shell` `FolderType = NotSpecified` (REG_SZ) |

## Where and when it runs

Both run in `UserOnce.ps1`: as the deployment user, at the first sign-in, and never as SYSTEM or into the Default User hive.
- The folder type detection value lives in the user's classes hive (`UsrClass.dat`). That hive exists only after the user signs in for the first time.
- Explorer is restarted once afterwards, the same restart the classic context menu uses.
- Both writes are idempotent:
  - An existing per-user FolderTypes copy is never overwritten; WDB only clears GroupBy in it.
  - Running the scripts again changes nothing.

## Reference: WinSetView

[WinSetView](https://github.com/LesFerch/WinSetView) (MIT licence, © 2021 Les Ferch) was the technical reference. Its `src/WinSetView.ps1` and `Manual.md` (main branch, read 2026-12-05) show the following:
- **Global views.** WinSetView exports `HKLM\…\Explorer\FolderTypes` and imports it under HKCU: "Explorer will use HKCU key instead of HKLM key automatically". It then sets `GroupBy` on every `TopViews` subkey, and an empty value means no grouping.
- **Generic folders and detection.** `Bags\AllFolders\Shell` `FolderType = Generic`, which can also be `NotSpecified`, makes most folders General items. It "also disables automatic folder type discovery".
- **Dialogs.** Open and Save dialogs take the same FolderTypes defaults. WinSetView writes separate `ComDlg` / `ComDlgLegacy` bags only to give dialogs a *different* view, which WDB does not need.

No WinSetView code is included. WDB's scripts are its own: a `reg.exe copy`, plus a loop that changes only `GroupBy`.

## What is kept

- **Grouping that is structure, not file grouping:**
  - Home (pinned items, recent files),
  - the Start menu folder,
  - Gallery,
  - libraries (grouped by location).
- **Everything else in the folder views:** sort order, view modes, columns, icon sizes and thumbnails. Only `GroupBy` changes.
- **User control:** View › Group by still works in every folder, and a user's choice is saved per folder as usual.
- **Saved views:** existing saved views (Bags, BagMRU, Streams) are not deleted or reset, and no other Explorer preference changes.
- **Software:** nothing third-party is installed and no service is added.

Read-only check on Windows 11 (build 26320, development computer, nothing written):
- the default views that group are Downloads (by date modified), Searches (by type), and the search results and search connector types (by date and other properties);
- these 28 default views are the ones WDB clears.

## Limitations (Windows-imposed)

- **Detection has no separate switch.** Windows has no setting that only stops content-based retyping.
  - The `NotSpecified` default also makes folders without an explicit template open as General items, including Documents, Music, Pictures and Videos. General items opens in Details view by default in Windows 11.
  - Thumbnails still appear in the icon views, and Downloads keeps its own folder type.
  - A template chosen with "Customize this folder" is kept and takes precedence. However, Windows 11's "Also apply this template to all subfolders" has not worked since KB5008353 (WinSetView manual).
- **Saved views win.** A folder whose view was saved before UserOnce ran keeps that view. On a new profile UserOnce runs at the first sign-in, before folders are normally opened.
- **The copy is frozen.** Once the per-user FolderTypes copy exists, folder types added to HKLM by later Windows feature updates are not in it. Deleting the HKCU FolderTypes key returns Windows' defaults.
- **Dialogs need their own views to be absent.** Open and Save dialogs follow the same defaults only where they have no saved view of their own.
- **Health check.** It reads:
  - the copy (Downloads `CanonicalName = Downloads`),
  - the Downloads default view (`GroupBy` empty),
  - the `FolderType` value.

  These values are checked as written, not by looking at a rendered window. The empty-GroupBy check passes only together with the copy check, because an absent key also reads as empty.
- **No physical test yet.** Nothing here has been validated on a physical installation; deployment 7 is the first.
