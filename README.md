# FileFluss

A dual-panel file manager for **macOS and Windows** that lets you conveniently handle files across cloud storage providers.

> **Native on macOS and Windows.** FileFluss is a native app on the Mac (Apple silicon and Intel) and on Windows 10 and 11 (Intel/AMD and ARM). Both apps have the same features and are released together. **[Download the latest version](https://github.com/rana-gmbh/FileFluss/releases/latest)** for Mac or Windows.

![FileFluss main window](Screenshots/FileFluss%20main.webp)

## What FileFluss does

FileFluss puts a left and a right panel side by side. Each panel can show a local folder or a connected cloud account, and the two are independent — even when you have the same cloud account loaded in both panels you can browse to different folders on each side. Drag and drop, copy, move, sync, compare, search — all between the two panels, with native performance on the Mac and on Windows.

## Features

### Two independent panels

- Open a different local folder, cloud account, or favourite on each side.
- Same cloud account on both panels? They navigate independently — and dragging between them does an **in-cloud** move/copy without re-uploading.
- Per-panel sidebar with favourites, locations, and connected cloud accounts.
- Active panel is marked with a thin accent line; toolbar actions and shortcuts target it.

### Three layouts

The main window comes in three layouts with the same functions. Switch between them with the three icons beside Back and Forward, or in Settings → Appearance; it applies right away, and open folders and running transfers stay as they are. If you prefer the window's title to the icons, turn off **Show layout switcher in the main window** in Settings → Appearance.

**Traditional** (the default): a sidebar beside each panel and one toolbar.

![Traditional layout](Screenshots/FileFluss%20Traditional%20layout.webp)

**Bridge**: one sidebar for the active panel, with Copy, Move, Sync, Compare and Swap between the panels.

![Bridge layout](Screenshots/FileFluss%20Bridge%20layout.webp)

**Command**: no sidebars. Favourites, drives and accounts sit above each panel; transfers, folder sizes and actions below.

![Command layout](Screenshots/FileFluss%20Command%20layout.webp)

### Multi-cloud, in one place

Connect once in Settings → Cloud Accounts and the account appears in both panels' sidebars.

![Cloud accounts](Screenshots/FileFluss%20cloud%20accounts%202.webp)

- Google Drive
- Dropbox
- OneDrive (Microsoft)
- Box
- iCloud Drive
- pCloud
- kDrive (Infomaniak)
- Mega (with 2FA)
- Koofr
- Filen (filen.io)
- Internxt (internxt.com — end-to-end encrypted)
- Jottacloud (jottacloud.com)
- Drime (drime.cloud — French cloud storage)
- 115 (115.com — sign in by scanning a QR code in the 115 app)
- IDrive (idrive.com Cloud Drive — sign in on IDrive's own login page)
- TeraBox (terabox.com — sign in on TeraBox's own login page)
- Telegram (files in Saved Messages and in channels you create — needs an api_id and api_hash of your own)
- NextCloud
- Seafile
- Synology Drive
- Synology C2
- QNAP (File Station, with 2-step verification)
- UGREEN NAS (via its WebDAV service)
- ASUSTOR NAS (via its WebDAV service)
- GitHub (read-only — browse repositories and back them up as ZIP snapshots)
- GoPro cameras (over USB, the camera's Wi-Fi or your home network)
- WordPress (Media Library)
- GMX Cloud (MediaCenter)
- AWS S3
- Generic S3-compatible (Hetzner Object Storage, MinIO, Wasabi, Backblaze B2, Cloudflare R2, DigitalOcean Spaces, …)
- WebDAV
- SFTP
- FTP and FTPS

Cloud-to-cloud transfers, Google Workspace files auto-converted to DOCX/XLSX/PPTX on download, modification dates preserved.

- **Used / free storage** at a glance — most accounts surface their quota in the status bar and as a sidebar tooltip.
- **Edit credentials in place** from Settings → Cloud Accounts; no need to remove and re-add an account when a password changes.
- **Remove from FileFluss** as an opt-in context-menu entry on each cloud account in the sidebar.

### Encrypt with Cryptomator

![Copy Encrypted](Screenshots/FileFluss%20Copy%20Encrypted.webp)

Put files into a [Cryptomator](https://cryptomator.org) vault on any cloud account except IDrive, which refuses the folder names a vault needs: they are encrypted before they leave your computer. Cryptomator itself doesn't have to be installed.

- Drop files on a cloud folder and choose **Copy Encrypted…**, or tick **Encrypt with Cryptomator** in the Sync window. If the folder has no vault yet, FileFluss creates one.
- **Open a vault by opening its folder** and entering its password, then browse, open, copy, rename and delete the files as anywhere else.
- **A vault's folder carries a lock**: dark while the vault is locked, green and open while it is unlocked.
- Vaults made in FileFluss open in Cryptomator on other devices, and vaults with a password made by Cryptomator 1.6 or later open in FileFluss.
- Nobody can recover the files if the password is lost, not even with Cryptomator.

![A folder with a locked and an open vault](Screenshots/FileFluss%20Vaults.webp)

### Gallery view

![Gallery view](Screenshots/FileFluss%20Gallery%20mode.webp)

Switch any panel from the list to a **gallery of thumbnails** and browse through your photos, wherever they are. Images, videos, PDFs and documents show a real preview, in local folders and in cloud accounts alike: Dropbox, Box, pCloud, Google Drive, OneDrive, kDrive, Nextcloud, Seafile, Synology Drive and GoPro supply their own previews, and on every other account images and PDFs are fetched once and drawn locally.

- Flip from photo to photo with Quick Look and the arrow keys.
- Make the thumbnails bigger or smaller with ⌘+ / ⌘- (Ctrl+Plus / Ctrl+Minus on Windows).
- Each panel remembers its own choice, so one side can be a gallery while the other stays a list.
- Previews are cached, so a folder you've seen once shows them at once.

### Colour tags

Give files and folders **Finder's seven colour tags**, in local folders and in every cloud account, from the right-click menu. Tagged items show colour dots, and a tagged folder takes the colour of its tag.

- On the Mac, local files and iCloud Drive use **Finder's own tags**, so Finder and FileFluss always agree.
- **MEGA and kDrive** keep the tags as their own labels, so they show up in those services' apps too.
- Every other account keeps the tags in FileFluss, and they travel with a file when you copy, move or sync it.

### Archives, right in the panel

![Browsing an archive](Screenshots/FileFluss%20archives.webp)

- Double-click a **ZIP, RAR, 7z or TAR** archive and it opens in the panel like a folder — locally and on any cloud account.
- **Preview** files inside with Quick Look, open them, or **drag single files and folders out** to the other panel or to Finder. Nothing is unpacked until you ask for it.
- **Extract Here** or **Extract to the other panel** from the right-click menu, following Finder's rule for one item versus several.
- **Compress** to ZIP, 7-Zip, TAR.GZ, TAR.BZ2 or TAR.XZ. On a cloud account the archive is downloaded, packed or unpacked, and the result uploaded beside it.

### Back up your GitHub repositories

![GitHub repositories](Screenshots/FileFluss%20GitHub%20integration.webp)

- Connect GitHub with a personal access token: the panel lists owners, then repositories, with private ones marked.
- Each repository is available as browsable files and as a **snapshot ZIP** of its default branch.
- Drag the snapshots onto Dropbox, a NAS or any other account, and your repositories are backed up — an ordinary panel-to-panel copy.
- Read-only by design: nothing can be deleted on GitHub from FileFluss.

### Open With

![Open With submenu](Screenshots/FileFluss%20Open%20with%20dialogue.webp)

- Right-click → **Open With**, like Finder: the default app first, every other app that can open the selection, and *Other…* to pick any app.
- Works on cloud drives too — open a cloud file directly in the app of your choice. Mounted accounts open the file in place; otherwise it's downloaded first.
- Works inside archives as well: the entry is unpacked first.

### Share files with a link

![Share files](Screenshots/FileFluss%20Share%20Files.webp)

Right-click a file on a supported cloud account → **Share Link**. FileFluss asks the provider to make it shareable and puts the link straight on your clipboard.

- Optional **password** and **expiry date**, offered only where that account can actually honour them.
- Every link is fetched anonymously before you hand it out, so you find out here — not from the recipient — if it only works while signed in.
- Copy an existing link again, change its password or expiry, or stop sharing entirely.
- Dropbox, Google Drive, OneDrive, Box, Drime, pCloud, kDrive, Koofr, Jottacloud, NextCloud, QNAP, Seafile, Synology C2, Synology Drive, WordPress, AWS S3 and S3-compatible storage.

### Find Duplicates

![Find Duplicates](Screenshots/FileFluss%20Find%20Duplicates.webp)

**Tools → Find Duplicates…** finds the copies of your files across your cloud accounts and the folders on your computer.

- Tick where to look: any connected account, the folders the panels show, and any folder you add. All of them are read at the same time.
- **Identical** copies have matching checksums. FileFluss uses the checksums the services report and works out the same ones for local files, so a file on your computer and its copy in Google Drive or Dropbox are recognised even under another name.
- **Likely** copies share name and size where nothing can compare the contents. Optionally FileFluss downloads just those and checks them byte for byte.
- Sort by size, by the space the extra copies take or by the number of copies, and hide small files.
- Reveal any copy in its panel, or delete it. FileFluss checks that it hasn't changed since the scan, and the last copy of a group is never offered for deletion.

### Storage Analysis

![Storage Analysis](Screenshots/FileFluss%20Storage%20Analysis.webp)

A separate window that finds what is eating your space — on any cloud account or local folder.

- Folder tree sorted by size, plus a list of the largest individual files.
- Scan a whole account or target a single subfolder.
- Results fill in progressively while the scan runs, so a 2 TB account is useful long before it finishes.
- Jump straight from any row to that folder or file in the panel, and delete it there.

### Transfer details

![Transfer details](Screenshots/FileFluss%20Transfer%20Details.webp)

Transfers say what they are doing: the file currently moving, the live speed, and the estimated time left.

- **Details** during a transfer shows the current file's own progress bar, the download/upload phase on cloud-to-cloud copies, and the items finished so far.
- A **Transfers** button in the toolbar carries overall progress and drops down every transfer in both panels — useful when the sidebar is icon-only or scrolled.
- Figures appear only when they are genuinely measured; nothing is invented for operations that can't report progress.

### Mount cloud accounts in Finder

![Mount in Finder](Screenshots/FileFluss%20Mount%20in%20Finder.webp)

Mount any connected cloud account as a drive in **Finder** and use it from every app on your Mac — not just inside FileFluss.

- Open a cloud document straight into Word, Preview, or Photos; attach files from any Save/Open dialog; drag into Mail.
- Mount and unmount from the sidebar, with a one-click **Reveal in Finder**.
- A local read cache makes reopening files instant, and mounts are cleaned up on quit.

### Multiple languages

![Multiple languages](Screenshots/FileFluss%20Multilanguage%20Chinese.webp)

FileFluss is fully localized in **English, German, French, Spanish, Simplified Chinese, and Traditional Chinese**. Pick your language in Settings → General — the window updates immediately and the menu bar follows after a quick relaunch. By default it follows your macOS system language.

### Offline Mode & offline search

![Offline Mode](Screenshots/FileFluss%20Offline%20Mode.webp)

Index any connected cloud account once and you keep browsing — and searching — even when you're offline.

- Right-click an indexed cloud account in the sidebar → **Go Offline** / **Go Online** to flip the flag on the fly.
- Offline accounts serve their cached file tree from the local search index, so file names and folder structure stay available without a connection.
- Universal search (⌘F) covers every connected cloud account and indexed drive at once, including offline accounts.

### Index Status

![Index Status](Screenshots/FileFluss%20Index%20Status.webp)

Settings → Index Status lists every indexed source with last-indexed date, file and folder counts, total bytes, and a per-source refresh button. Renames in the sidebar are reflected here immediately; removing an account drops its indexed rows so they don't linger.

### Customizable keyboard shortcuts

![Keyboard Map](Screenshots/FileFluss%20Keyboard%20Map.webp)

Settings → Keyboard Map lets you remap every common file-manager command. Start from one of two presets — **Finder Style** (Explorer Style on Windows) or **Commander Style**, modelled on Total Commander — and change any command you like. Single keys (`F5` to copy, `F6` to move) or full modifier chords (`⌘C` / `⌃X`) are all supported.

### Cache management

![Cache location](Screenshots/FileFluss%20Cache%20Location.webp)

Settings → Storage shows a live cache size and offers a one-click *Clear*. Optional auto-management on launch prunes entries older than N days, then enforces a size cap. Slider + numeric field for the max size, and a separate slider for auto-delete age.

**Choose where the cache lives.** Downloads are staged through this folder. If you're copying large files from a cloud account to an external drive on a Mac with limited internal storage, point the cache at a folder on that external drive — big transfers then stay off your internal disk. Defaults to the system temporary folder, and falls back to it automatically if the chosen folder isn't available. Cloud-to-cloud transfers are staged here too, and are measured against this volume's free space before they begin.

### Drag & drop, with shortcuts

- Drop files between panels — a *Move or Copy?* prompt asks once.
- Drop directly onto a folder row, the table background, or **any breadcrumb in the path bar** — files land where you expect.
- Drop onto a **favourite or a cloud account in the sidebar** to send files there without opening it first.
- **Spring-loaded folders**: rest a drag on a sidebar row or a folder for a moment and it opens, so you can carry on into a subfolder — the same as Finder.
- Right-click → *Copy to Other Panel* / *Move to Other Panel* for the no-prompt version.
- Side-by-side conflict resolution dialog with newer/older labels and Apply-to-All.

### On drop: Ask, Copy or Move

A switch for when you're in the flow and don't want the *Move or Copy?* prompt every time:

- **Ask** asks each time.
- **Copy** makes every drag & drop a copy.
- **Move** makes every drag & drop a move.

It is back on Ask after a relaunch, so a forgotten Move can't quietly move files the next time.

### Sync

![FileFluss Sync](Screenshots/FileFluss%20sync.webp)

Make one folder match another — local↔local, local↔cloud, or cloud↔cloud.

- **Newer** — copy files that are newer on the source.
- **Mirror** — make the destination identical, including deletes (with explicit confirmation).
- **Additive** — only copy files that are missing; never overwrite.

A pre-flight plan shows file counts, total bytes, and direction before a single byte moves. Byte-weighted progress so a single large file doesn't stall the bar. Cancel any transfer with confirmation.

**Both ends of the space question.** The plan shows what the destination has free and, when the files have to cross this Mac on the way, how much room they need *here* — a cloud-to-cloud transfer is downloaded in full before anything is uploaded, so a healthy cloud quota says nothing about a nearly full SSD. The figure depends on the shape of the transfer: cloud to cloud needs the whole thing at once, cloud to local needs only the largest single item (and nothing at all when it lands on the volume it staged on), local to cloud streams from the file and needs nothing. When space is short, the warning names which disk is short, because freeing space on your Mac and freeing space in an account are not the same errand.

For copy and move, the check is opt-in — *Check available space before copy or move* in Settings → General, off by default because measuring sizes costs a moment. One case is always checked, switch or no switch: a cloud-to-cloud transfer that cannot fit in the staging folder stops before it starts and names the disk, rather than failing half way with a disk-full error.

### Compare Folders

![FileFluss Compare](Screenshots/FileFluss%20compare.webp)

A non-destructive side-by-side diff of two folders.

- Color-coded statuses: **Different**, **Only on Left**, **Only on Right**, **Identical**.
- **Collapsible folders** — a folder that exists only on one side, or contains many differing files, shows a single summary row that you expand to drill in.
- **Filter chips** narrow to one status (e.g. show only differences).
- **Compare Date** — opt-in checkbox flagging files whose size matches but modification date differs, with both modify and create timestamps and a *Left newer* / *Right newer* badge.
- **Compare Again** — runs against the panels' *current* folders. Browsing the panels while the compare window is open does not retrigger the scan, so no surprise re-enumerations of cloud trees.
- The compare window is movable and resizable, so you can keep both panels visible behind it.

### Universal search

![FileFluss Search](Screenshots/FileFluss%20search.webp)

Search the active local folder and every connected cloud account at once.

- Press **⌘F** or click Search in the toolbar.
- Results stream in per source as each one responds.
- **Double-click** a result to navigate the active panel to its folder.
- **Right-click** to open a result explicitly in the Left or Right panel — the search window stays open so you can pick more.
- Movable, resizable window; size and position remembered across launches.

### Open files like local

- Double-click a file in any panel — local or cloud — and it opens in the system default app (Word, Preview, Photos, etc.).
- Cloud files are downloaded to a temp cache the first time, so reopening is instant.
- **Quick Look** with Space, just like Finder.
- Local image and PDF rows show a real Quick Look thumbnail of the file content; cloud files show a colourful generic icon based on the extension.

### Other niceties

- Folder size calculation in the background, never blocking the UI.
- Favourites pin frequently-used local and cloud folders to the sidebar — drag any folder onto Favorites with a row-reorder-style insertion indicator.
- **Independently resizable sidebars**, each collapsible to an icon-only mode.
- **Finder-style row size toggle** (View → row size, or `⌘+` / `⌘-`).
- **Auto-Resize Name column** toggle per panel (right-click the Name column header).
- Hidden-files toggle per panel.
- Customisable toolbar (right-click → Customize Toolbar…).
- Light/Dark app icon variants — the dock icon swaps live when macOS toggles appearance.
- Built-in **FileFluss Help** under the Help menu (⌘?).

## Privacy

FileFluss has no servers: no account, no analytics, no telemetry, no crash reporting. Your files stay on your computer and on the services you connect. The only request FileFluss makes on its own is the update check against GitHub, which you can switch off.

See [PRIVACY.md](PRIVACY.md) for what is stored where, and what leaves your computer.

## Requirements

- **Mac:** macOS 14.0 (Sonoma) or later, Apple silicon or Intel
- **Windows:** Windows 10 (version 2004) or Windows 11, Intel/AMD (x64) or ARM (ARM64)

## Installation

### Mac: Homebrew (recommended)

```bash
brew trust rana-gmbh/filefluss && brew install --cask rana-gmbh/filefluss/filefluss
```

This auto-taps `rana-gmbh/filefluss` and installs the cask in one step. To upgrade later: `brew upgrade --cask filefluss`.

Homebrew asks you to trust a tap that isn't one of its own before it will load anything from it, which is what the first half does — once per machine, stored in `~/.homebrew/trust.json`. On **Homebrew older than 5.1.15** there is no `brew trust` command and none is needed; install with the second half on its own:

```bash
brew install --cask rana-gmbh/filefluss/filefluss
```

That form also works on newer Homebrew, because naming the cask in full counts as permission for that one command — but `brew upgrade --cask filefluss` later uses the short name and can be refused, so trusting the tap once is worth it.

### Mac: Manual

Download the latest DMG from the [Releases](https://github.com/rana-gmbh/filefluss/releases/latest) page and drag FileFluss.app into your Applications folder.

### Windows

Download the installer for your PC from the [Releases](https://github.com/rana-gmbh/filefluss/releases/latest) page: `FileFluss-Setup-<version>-x64.exe` for Intel or AMD processors, `…-arm64.exe` for ARM (Snapdragon). The installer needs no administrator rights. If you'd rather not install anything, the portable zip runs from any folder. Both are signed by Rana GmbH.

### Updates

FileFluss updates itself, on the Mac and on Windows. It checks for new versions on launch and installs them with your confirmation; every update is signed and verified before it is applied. Turn it off in Settings → General. On Windows, Help → Check for Updates… looks for one right away. The portable Windows version doesn't update itself.

## Building from source

FileFluss uses [XcodeGen](https://github.com/yonaskolb/XcodeGen) to generate the Xcode project.

```bash
brew install xcodegen
xcodegen generate
xcodebuild build -project FileFluss.xcodeproj -scheme FileFluss -destination 'platform=macOS'
```

The Windows app (C#, .NET, WPF) lives in [`windows/`](windows/); see [windows/README.md](windows/README.md) for how to build and test it.

## Credits

- App icon (Light & Dark variants) after a design by [@JohnnyFireOne](https://github.com/JohnnyFireOne) — thank you.
- File-type icons — [redbooth/free-file-icons](https://github.com/redbooth/free-file-icons), © 2009 Teambox Technologies, S.L. (MIT License).

## Support

If you want to support the FileFluss project, please consider [buying me a coffee](https://buymeacoffee.com/robertrudolph).

## Contributors

FileFluss is written by Robert Rudolph at Rana GmbH, with help from the people in [CONTRIBUTORS.md](CONTRIBUTORS.md). Pull requests are welcome — that file says what makes one easy to accept.

## License

FileFluss is released under the [GNU General Public License v3.0](LICENSE).

Copyright &copy; 2026 Rana GmbH.
