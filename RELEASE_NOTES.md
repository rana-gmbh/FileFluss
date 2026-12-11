# FileFluss 1.8.1

**You can now leave files and folders out of every sync by their name,** on the Mac and on Windows. Right-click one and choose **Exclude from Sync**, or list names and patterns such as `*.tmp` in **Settings → Sync**. **And on the Mac, apps now show their own icons and launch when you double-click them.**

- **On a Mac:** FileFluss offers the update by itself. Or run `brew upgrade --cask filefluss`, or download `FileFluss-v1.8.1.dmg` below.
- **On Windows:** Help → Check for Updates… offers 1.8.1. Or download the installer or the portable version below.

## Exclude files and folders from sync

A user keeps one folder in step between a Mac and a Windows PC through a NAS. FileFluss kept showing them a file they wanted left alone and copied it every time, and there was no way to stop it. Thanks to them for asking.

- **Right-click a file or folder and choose Exclude from Sync.** From then on, everything with that name is left out, in every folder and on both sides. **Include in Sync** takes it back. This works in the file lists, for folders on your computer and in every cloud account. In **Compare Folders**, right-click a row in the list of differences to exclude it there and then.
- **Settings → Sync lists the excluded names,** and you can add and remove them there. `*` stands for any run of characters and `?` for any single character, so `*.tmp` leaves out every file ending in .tmp. Upper and lower case don't matter. An exclusion is a name, not a path: it matches the file or folder itself at any depth.
- **An excluded item is never copied, replaced or deleted,** on either side, not even by Mirror. An excluded folder isn't opened at all, so nothing inside it is touched and a large one doesn't slow the calculation down.
- **Sync and Compare Folders say how many items they left out,** with **Edit Exclusions…** to go straight to the list.
- **If a pattern catches an item, its menu says so:** **Excluded from Sync** is shown greyed out, and pointing at it shows which pattern is responsible. Remove the pattern in Settings → Sync to include the item again.
- **Windows' and Office's helper files are excluded from the start:** `Thumbs.db`, `desktop.ini`, `~$*` (the lock files Word and Excel create while a document is open), `$RECYCLE.BIN` and `System Volume Information`. This also applies to sync rules you already have, so these files are no longer copied by them. **Restore Defaults** brings the list back if you've changed it; if you empty it, it stays empty.

## Apps open when you double-click them, and show their own icons

**Double-clicking an app now launches it** (Mac), as in Finder. FileFluss used to show an app as a folder and open it like one. Thanks to Wolfgang for asking.

- **Opening from the keyboard does the same:** ⌘↓, or Return in Commander Style. In the gallery, a double-click launches the app too.
- **Apps show their own icons** in the list and the gallery, instead of a folder. In search results they show the usual app icon.
- **To look inside an app, right-click it and choose Show Package Contents.**
- **Dragging files over an app no longer opens it** after a moment, as dragging over a folder does.
- **On Windows** a program already started with a double-click and showed its own icon, so nothing changes there.

## Download

| | File |
|---|---|
| **Mac**: Apple silicon and Intel, macOS 14 or later | `FileFluss-v1.8.1.dmg` |
| **Windows**: Intel or AMD (x64) | `FileFluss-Setup-1.8.1-x64.exe`, or portable: `FileFluss-1.8.1-x64-portable.zip` |
| **Windows**: ARM (Snapdragon, ARM64) | `FileFluss-Setup-1.8.1-arm64.exe`, or portable: `FileFluss-1.8.1-arm64-portable.zip` |

- The Mac app is signed by Rana GmbH and notarized by Apple. Open the DMG and drag FileFluss into Applications, or install it with Homebrew: `brew install --cask rana-gmbh/filefluss/filefluss`.
- The Windows installer needs no administrator rights and keeps FileFluss up to date by itself; the portable version runs from any folder and doesn't update itself. Both are signed by Rana GmbH. Windows 10 (version 2004) or Windows 11.
- `SHA256SUMS.txt` lists the checksum of every file in this release.

Something not working? [Open an issue](https://github.com/rana-gmbh/FileFluss/issues/new) and say whether it's the Mac or the Windows app.
