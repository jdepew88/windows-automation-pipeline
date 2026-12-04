# Start Menu Organizer: rules reference

The engine (`src/engine/start-menu/scripts/Organize-StartMenu.ps1`) is generic. Application knowledge lives in
`src/engine/start-menu/rules/start-menu-rules.json`; the owner's choices and the catalog in the configuration
(`start-menu-config.json`, contracts section 3). Patterns are .NET regular expressions, matched
case-insensitively. Lists of names are matched exactly (case-insensitively).

## 1. Pipeline (one inventory, one plan)

1. **Inventory** of the machine root (`CommonStartMenu`) and the target user's root (`Start Menu` of the
   target profile). Walked without following reparse points; every `.lnk`/`.url` is read once with
   WScript.Shell (parsing only). `desktop.ini` files are recorded per folder (never entries); other files
   are entries of type `other` (never changed, they keep their folder).
2. **Identity**: target executable file name -> `apps.<id>.match.targets`; else `match.names`. The
   **folder identity** comes from `match.folders` or from a sibling's identity.
3. **Classification** (first match wins, see section 3).
4. **Duplicates** among the remaining applications.
5. **Structure** (mode): what stays, what moves, where.
6. **Names** and **collisions**.
7. **Empty folders** after the plan.

Preview prints this plan. Apply executes exactly this plan after a verified backup.

## 2. Configuration options (each acts alone)

| Option | Effect when on | When off |
| --- | --- | --- |
| `removeUninstallers` | Uninstaller shortcuts removed | kept, reported with kind `uninstaller` |
| `removeDocumentation` | Manuals, help files, online documentation removed | kept |
| `removeLicenseReadme` | Readme / license / EULA / credits removed | kept |
| `removeReleaseNotes` | Release notes / change logs / what's new removed | kept |
| `removeWebsiteLinks` | Publisher website / support / forum links removed | kept |
| `removePromotional` | Publisher promotional links (Get Involved, Donate, Buy, Upgrade) removed | kept |
| `removeDuplicates` | Duplicates removed (section 4) | kept, reported |
| `flattenSingleAppFolders` | A folder with one remaining launcher: the launcher moves up (Flatten: Programs root; Categorize: its category) | stays |
| `flattenPublisherFolders` | `Publisher\Product\...` with two or more product folders: each product is handled as a top-level folder | the publisher folder is one unit |
| `removeEmptyFolders` | Folders empty after the plan (only `desktop.ini` left) removed, in every mode | kept |
| `simplifyNames` | Rule renames, trademark symbols, unique 64-bit labels, three-part version suffixes | names kept |
| `removePublisherPrefixes` | Publisher prefix removed through identity (section 6) | kept |
| `preserveCollections` | Multi-tool folders stay | flattened like single-application folders (only with `flattenSingleAppFolders`) |
| `aggressiveCleanup` | Alternate launch modes classified `remove` are removed | kept |

No configuration: mode `CleanOnly`, every option on, no categories, no catalog. A configuration without
`mode`: `Flatten`. `-Mode` on the command line wins.

## 3. Classification order

| # | Kind | Rule | Action |
| --- | --- | --- | --- |
| 1 | `outsidePrograms` | In the Start Menu root, outside `Programs` | skip (report only) |
| 2 | `startup` | `Programs\Startup\...` | protect (never changed) |
| 3 | `other` | Not `.lnk`/`.url` | skip |
| 4 | `protected` | `protected.folders` (first level), `protected.pinnedLinks` (machine Programs root), `protected.names`, `protected.namePatterns`, `protected.targetPatterns` (WDB) | protect |
| 5 | `systemProfileTarget` | Target matches `systemProfilePattern` | keep in place, listed in `systemProfileTargets`, never rewritten |
| 6 | variant | `apps.<id>.variants[]` of the identity or folder identity: `name` and/or `arguments` pattern | its `action` (`remove` -> kind `alternateLaunch`, or its `kind`) / `keep` with reason |
| 7 | `uninstaller` | Not an `appManagement` app; target file `uninstaller.targetFilePattern`; or `msiexec` + `/x`; or `apps.<id>.uninstallers[]`; or a verb-form name (`uninstaller.namePattern`: "Uninstall X", "Uninstall or Repair X", "X Uninstall") **plus** evidence (`argumentEvidence` or `targetEvidence`). A name alone never removes; a name ending in the noun "Uninstaller" never counts (IObit, HiBit, Wise Program Uninstaller are also `appManagement` rules). | remove |
| 8 | `pwa` | `website.pwaExecutables` + `--app-id`, or a browser + `--app=` | keep in place |
| 9 | web link | `.url` / `.lnk` to `http(s)`, a browser with a URL argument, or a `.lnk` to a `.url` file (URL read from it) | see below |
| 10 | documentation | Target extension in `documentation.extensions`, or a viewer (`hh.exe`, `notepad.exe` ...) opening one. At the Programs root only when the name says documentation (else `userDocument`, kept) | `documentation` / `licenseReadme` / `releaseNotes` |
| 11 | `unresolved` | Target file not found | keep in place, reported |
| 12 | `folderLink` | Target is a folder | keep in place |
| 13 | `app` | Everything else | keep / move / rename |

**Web links** are removed only when publisher-provided: the URL host belongs to an application's
`websites` (or a catalog `homepage`) and either the shortcut's folder identity is that application, or its
name mentions the application/publisher **and** is link-shaped (`publisherLinkNamePattern`,
`manualPattern`, `promotionalNamePattern`: "VeraCrypt Website"); or the shortcut is in an **application
folder** (a folder with an application rule, or a top-level folder holding at least one shortcut to a local
program, i.e. installer-made) and its name is link-shaped. User folders of bookmarks ("Dev links\MDN Web
Docs", "Social\My Discord Server") are never publisher links. Then: promotional name ->
`promotional`; documentation name -> `documentation` (online documentation); else `website`. Anything else
-> `userUrl`, kept in place.

**Target state** (`targetExists`): `yes`, `no`, `advertised` (MSI: `\Installer\{GUID}\`), `shell` (empty or
`::{...}` target), `url`, `unknown` (UNC, network or CD drives: never probed).

## 4. Duplicates

Same expanded target, same normalized arguments and same working folder: never the name. Only
applications with a verifiable target (`yes`, `url`); MSI advertised shortcuts are never compared (their
`TargetPath` is the product's shared icon in `C:\Windows\Installer\{GUID}\`, not the program). In one scope the shortcut kept is: a
protected one, then the shallowest, then the first by path. Across scopes the **all-users** shortcut stays
and the user copy is removed (other users only see the machine one, which is never removed for a user copy).
A broken machine target makes both `unresolved`: neither is removed. Different arguments (Chrome profiles,
MobaDiff `-diff`), versions or architectures are never duplicates.

## 5. Structure by mode

- **CleanOnly**: removals (and renames, `simplifyNames`); no moves. Empty folders go when
  `removeEmptyFolders` is on.
- **Flatten**: per top-level folder (never the protected ones):
  - one remaining launcher -> to the Programs root (`flattenSingleAppFolders`), **unless** it would lose
    its context: the application rule does not name the folder and no significant word is shared with any
    folder level (`naming.genericFolderWords` are ignored). Example: `Retro Racer [GOG.com]\Tools\Graphic
    Mode Setup` stays.
  - two or more -> a collection, kept (`preserveCollections`).
  - a publisher folder (no direct launcher, two or more product folders) -> each product folder separately
    (`flattenPublisherFolders`); a product collection moves up one level when that name is free.
- **Categorize**: as Flatten, but loose launchers go into `sortPrefix + categories[key]` (default names in
  `categoryNames`) or, with `grouping: "publisher"`, into a publisher folder when that publisher has two or
  more launchers in the scope. `rootApps` (rule or catalog ids) stay at the root. **Collections stay at the
  top level** (Windows 11 Start shows one folder level; a collection nested in a category would be merged
  into the category). Folders named like a category (or publisher, in publisher grouping) are containers:
  their launchers are re-evaluated, which keeps a second run idempotent. No category folder is created
  without a launcher.

Each shortcut stays in its own scope: user shortcuts never move into the machine root and vice versa.
Never moved: protected, pinned, Startup, PWA, user URLs, user documents, folder links, unresolved,
SYSTEM-profile targets, and shortcuts whose name is localized by `desktop.ini` (`[LocalizedFileNames]`).

Category resolution: catalog entry (`packageIdentifier` in the rule's `wingetIds`, catalog `id` = rule id,
or `detectNames`/`displayName` = the name or its leading words) -> rule `category` -> `publisherCategories`
-> `categoryHints` (target patterns) -> `applications`. No keyword guessing from names.

## 6. Names

Only the file name changes (target, arguments, working folder, icon and scope never change; `.url` keeps
`.url`). In order:

1. Trademark symbols removed (`naming.trademarkPattern`).
2. Rule rename (`apps.<id>.rename`): `7-Zip File Manager` -> `7-Zip`, `HWiNFO 64` -> `HWiNFO`,
   `Win32DiskImager` -> `Win32 Disk Imager`, `Virtual CloneDrive` -> `VirtualCloneDrive`, calibre.
3. 64-bit labels (`architectureStripPattern`: x64, 64-bit, 64 bit, (x64) ...) removed **only when no other
   shortcut would get the same name** (Voicemeeter / Voicemeeter x64 keep theirs). 32-bit, x86 and ARM labels
   are never removed. `IDLE (Python 3.12 64-bit)` -> `IDLE (Python 3.12)`.
4. Three-part version suffixes (`1.8.2`) removed when the shorter name is unique. Two-part versions
   (`Python 3.12`, `FreeCAD 1.0`) stay.
5. Publisher prefix (`removePublisherPrefixes`): `publisherPrefixes[]` entry whose `prefix` starts the name
   **and** whose `publishers` contains the shortcut's identified publisher (rule or catalog). Never the first
   word of an unknown application. `keep` lists names that keep the prefix.
6. Publisher grouping: inside a publisher folder the publisher prefix is dropped (same `keep` list).

A name that would collide with an existing shortcut or folder keeps the original name; when that also
collides, the shortcut stays where it is. Every collision is reported. Case-only renames are not made.

**Decisions**: `Microsoft Edge` keeps its name and place (WDB pins it by its path,
`%ALLUSERSPROFILE%\...\Programs\Microsoft Edge.lnk`). `Microsoft Teams`, `Microsoft Store`,
`Microsoft To Do`, `Microsoft 365`, `Google Earth (Pro)` keep their prefixes (the prefix is part of the
product name, and `Teams` alone is ambiguous).

## 7. Collections (rules)

| Rule | Members kept | Removed |
| --- | --- | --- |
| `putty` | PuTTY, PuTTYgen, Pageant, PSFTP | manual, web site |
| `git` | Git Bash, Git CMD, Git GUI | FAQs, release notes |
| `libreoffice` | LibreOffice, Writer, Calc, Impress, Draw, Base, Math | Safe Mode (aggressive only) |
| `calibre` | calibre, E-book viewer, E-book editor, LRF viewer | Get Involved, User Manual |
| `python` | one collection per version (3.12, 3.13, 3.14 never merged): interpreter, IDLE | Manuals, Module Docs |
| `postgresql` | pgAdmin 4, SQL Shell, Stack Builder, configuration tools | documentation |
| `mobaxterm` | MobaXterm, MobaDiff, MobaTextEditor | website |
| `voicemeeter` | x86 and x64 launchers (different targets: both stay, labels kept) | - |
| `veracrypt` | VeraCrypt, VeraCryptExpander | website, user guide, uninstaller (`VeraCrypt Setup.exe /u`) |
| `inkscape` | Inkscape, Inkview | - |
| `klite` | codec tools | MPC-HC / MediaInfo only when the target is identical to another shortcut |

## 8. Alternate launch modes (`aggressiveCleanup`)

| Variant | Action | Why |
| --- | --- | --- |
| VLC skinned interface | remove | View > Skinned interface switches it |
| VLC reset preferences | remove | Tools > Preferences > Reset Preferences |
| REAPER reset configuration / create new project / ReWire / audio configuration | remove | Same functions in REAPER's menus and preferences |
| BleachBit debugging terminal | remove | Debug console of the same program |
| Playnite Safe Mode | remove | `--safestartup`; Playnite offers it after a failed start |
| SABnzbd SafeMode | remove | Troubleshooting start; command line equivalent |
| Viber Compatibility Mode | remove | Only for graphics-driver problems |
| ScummVM console (`(?<!no)console`; `ScummVM (with console)`) | remove | The normal launcher stays |
| SUPERAntiSpyware alternate start | **keep** | Runs a renamed copy that malware cannot block; no other launcher |
| PeaZip contextual actions (`-add2...`, `-ext2...`) | remove | Need selected files; the context menu does the same |
| TreeSize administrator mode | remove | Run as administrator on the main shortcut does the same |
| ONLYOFFICE document creation (`--new:`) | remove | The start page creates documents |
| CPU-Z Edit Config File | remove | Opens cpuz.ini in Notepad |
| Node.js Install Additional Tools | remove | One-time setup script; it stays in the Node.js folder |
| LibreOffice Safe Mode | remove | Help > Restart in Safe Mode |
| Python Module Docs (kind `documentation`) | remove (option `removeDocumentation`) | pydoc web server |

Accessibility tools and Windows troubleshooting shortcuts are protected (section 3) and never reach this
table.

## 9. Protected

Folders: Accessibility, Accessories, Administrative Tools, Windows Tools, Windows Administrative Tools,
System Tools, Startup, Windows PowerShell, Maintenance, Windows Accessories, Windows Ease of Access,
Windows System, Windows Deployment Builder. Names: File Explorer, Settings, Microsoft Store, Control Panel,
Windows Security, Microsoft Edge, Command Prompt, Run, Task Manager, Narrator, Magnifier, On-Screen
Keyboard, Windows PowerShell (ISE), Windows Terminal, Recovery Drive. Pinned links (machine Programs root):
Microsoft Edge, File Explorer, Settings, Control Panel, Microsoft Store. WDB: names `Windows Deployment
Builder` / `WDB ...`, targets or arguments containing `WindowsDeploymentBuilder`. Packaged apps are never
touched (no shortcut file).

## 10. Adding an application

```json
"myapp": {
  "displayName": "My App", "publisher": "Contoso", "category": "utilities", "wingetIds": ["Contoso.MyApp"],
  "match": { "targets": ["myapp.exe"], "names": ["^My App$"], "folders": ["^My App$"] },
  "rename": { "My App 64-bit Edition": "My App" },
  "websites": ["contoso.example"],
  "uninstallers": [ { "target": "^MyAppSetup\\.exe$", "arguments": "/uninstall" } ],
  "variants": [ { "id": "myapp-safe", "name": "safe mode", "arguments": "--safe", "action": "remove", "reason": "..." } ],
  "collection": { "members": ["My App", "My App Tool"] },
  "appManagement": false
}
```

`appManagement: true` marks uninstall managers (Revo Uninstaller, BCUninstaller, Geek Uninstaller): their
own launchers are never classified as uninstallers (their `Uninstall <tool>` shortcuts still are).
