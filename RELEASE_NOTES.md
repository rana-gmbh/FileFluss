# FileFluss 2.0

**FileFluss 2.0 brings a new user interface and the long-awaited encryption,** on the Mac and on Windows.

- **A modernized main window in three layouts.** Two of them are new, and one click switches between them, so the window fits what you are working on.
- **Encryption with Cryptomator.** Files are encrypted before they leave your computer, in an open format that doesn't tie you to FileFluss.

**On a Mac,** FileFluss offers the update by itself. Or run `brew upgrade --cask filefluss`, or download `FileFluss-v2.0.0.dmg` below. **On Windows,** Help → Check for Updates… offers 2.0.0. Or download the installer or the portable version below.

## A new user interface

The window is calmer and easier to read, in light and in dark mode, and everything it could do it still does. The pictures show the Mac; the Windows app has the same layouts.

### Three layouts for the main window

**Traditional**, the default, is the window you know, modernized: a sidebar beside each panel and one toolbar.

![The Traditional layout: a sidebar on each side and two panels](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20Traditional%20layout.webp)

**Bridge** is new. It has one sidebar, which goes with the active panel. Copy, Move, Sync, Compare and Swap sit between the two panels, right where the files cross over.

![The Bridge layout: one sidebar, and the actions between the two panels](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20Bridge%20layout.webp)

**Command** is new too, and made for working from the keyboard. It has no sidebars, so the panels get the whole width. Favorites, drives, cloud accounts and vaults sit above each panel; transfers, folder sizes and a row of actions with their shortcuts sit below.

![The Command layout in dark mode: accounts above the panels, actions with their shortcuts below](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20Command%20layout.webp)

**Switch with one click.** Three icons beside Back and Forward, one for each layout, stand where the title was. A change applies right away: open folders, selections and running transfers stay as they are. So you can sort files in Bridge and go back to Traditional a moment later.

### Adding a cloud account

![The new window for adding a cloud account, with the services sorted into sections](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20cloud%20accounts%202.webp)

No more scrolling through a long list. The services are sorted into sections: cloud storage, NAS, other protocols, and code and devices. Type in the search field to find one by name. The services you are already connected to have a check mark, and you sign in in the same window.

### A much cleaner Settings window

![The new Settings window, open at Appearance with the three layouts](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20Settings.webp)

Everything has its place now: General, Appearance, Cloud Accounts, Sync, Storage, Index Status and Keyboard Map. Under **Appearance** you choose the layout, and you can turn the three icons in the main window off there. To remove a cloud account, click **…** next to it.

### A new app icon

<img src="https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/FileFluss/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" alt="The new FileFluss icon: a cloud of frosted glass in front of a green folder">

The icon follows the cleaner design: a cloud of frosted glass in front of a green folder, lighter than before. On the Mac it still follows light and dark mode.

### Also new in the window

- **On drop: Ask, Copy or Move.** One switch replaces the two buttons Copy Mode and Move Mode. FileFluss still starts with Ask every time. On the Mac the switch is in the menu bar as well.
- **How full an account or drive is** shows as a small bar at the foot of each panel.
- **An account that needs signing in again says so:** click **Sign in** beside its name.
- **If you had arranged the toolbar yourself** (Mac): each layout has a toolbar of its own, so please arrange it once more with a right-click → Customize Toolbar….

## Encryption with Cryptomator

The long-awaited encryption is here: FileFluss can now encrypt what you store in the cloud, so that the service only holds data it can't read.

We didn't want to invent a format of our own that locks you in. FileFluss uses the vault format of [Cryptomator](https://cryptomator.org), an established open-source solution that encrypts every file and every file name. **A vault you create in FileFluss opens in Cryptomator on any computer or phone, and a vault made with Cryptomator opens in FileFluss.** Cryptomator itself doesn't have to be installed.

And we wanted it to be as easy as copying a file.

### Drop, choose a password, done

![Copy Encrypted: FileFluss creates a vault in the folder and copies the files into it](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20Copy%20Encrypted.webp)

Drop files on a cloud folder, from your computer or from another account, and choose **Copy Encrypted…** when FileFluss asks whether to move or copy them. FileFluss uses the vault in that folder, or creates one if there is none.

### You see at a glance what is encrypted

![A folder with two vaults: Client files is open and has a green, open lock, Tax records is locked and has a dark lock. The open vault is shown on the right](https://github.com/rana-gmbh/FileFluss/raw/v2.0.0/Screenshots/FileFluss%20Vaults.webp)

**A vault's folder carries a lock:** dark while the vault is locked, green and open while it is unlocked. Open the folder, enter the password, and you work with the files as anywhere else: browse, open, preview, copy, rename, move and delete them. Whatever you put in is encrypted on the way, and on the account it stays encrypted. **Lock** in the bar above the list closes the vault again.

### Good to know

- **Unlock without opening the folder:** right-click it and choose **Unlock Vault…** or **Lock Vault**. FileFluss marks the vaults it created or has opened, and those it came across while indexing an account.
- **Vaults in the sidebar:** every vault you have opened is listed under **Vaults**, with a lock that shows whether it is open. Click one to open it. Right-click it to **Lock** it, **Forget Password** or **Remove from List**. You can drop files on a vault that is unlocked.
- **Sync into a vault:** when the destination of a sync is a cloud folder, the Sync window offers **Encrypt with Cryptomator**. It finds, unlocks or creates the vault in that folder, and the sync then fills the vault instead of the folder. A panel that is already inside an unlocked vault syncs its files directly.
- **A locked vault is never synced.** If one side of a sync is a vault that isn't unlocked, its card says so and offers **Unlock…**. Until it is unlocked nothing is calculated or started, so Mirror can't delete or replace the encrypted files.
- **Choose the password with care.** It needs at least 8 characters. Nobody can recover the files if the password is lost, not even with Cryptomator.
- **Passwords are kept only if you tick Remember password:** on the Mac in the Keychain, on Windows encrypted for your Windows user account. Every vault is locked when FileFluss starts; a vault whose password is kept opens by itself when you open its folder. If a kept password no longer works, because it was changed in Cryptomator, FileFluss forgets it and asks again.
- **Rename or move a vault's folder**, or a folder around it, like any other: in a panel, also to another account, or on the account's drive in the Finder or in Explorer. The vault stays encrypted, stays in the sidebar, keeps its password, and stays open if it was. **A copy you make in a panel** is a vault of its own, locked, with the same password. On Windows, a vault merges with a folder of the same name only if that is a copy of the same vault. **A vault you delete** leaves the sidebar; FileFluss remembers it and its password for 90 days, in case you restore it from the service's trash.
- **Files are decrypted when they leave an open vault:** when you copy or move files or folders out of it, when you sync it to another place, and when you copy or move the vault's folder itself to your computer, copy it in the Finder or in Explorer, or pack it into an archive. To copy or move the encrypted files to your computer instead, lock the vault first.
- **See what is actually stored:** **Show Encrypted Files**, where FileFluss asks for the password, shows the encrypted files for that one visit. Open the vault again and it asks for its password.
- **What a vault can't do:** files inside a vault can't be shared with a link, show no thumbnails, and their names are kept out of the offline search index.
- **Which vaults open:** vaults with a password, made by Cryptomator 1.6 or later (vault format 8). Vaults whose key is kept by Cryptomator Hub can't be opened. FileFluss opens vaults on cloud accounts; a vault on your computer's own disk opens in Cryptomator.
- **Not on IDrive:** IDrive refuses folder names with a full stop, and a vault needs them for every folder inside it. FileFluss therefore creates no vaults there and says why.

## Fixed

- **pCloud: copying a folder to another place in the same account now works.** Until now it failed with "Server error (HTTP 2208)" and copied nothing.
- **Sign in again right where the error is.** When a cloud account can't be opened and the service doesn't say why, as Drime did with "Server error (HTTP 500)", the panel now offers **Sign In Again** beside **Try Again**. You no longer have to remove the account and add it again. Its sync rules and favorites stay.
- **The offline search index is no longer lost with the account list.** If the list of cloud accounts was damaged or missing when FileFluss started, it treated every account as removed and deleted what it had indexed. The index now stays. If yours is already gone, right-click the account and choose **Index for Offline Search…**.
- **Long file names arrive in full.** Names of more than 200 characters were cut when a file was downloaded. On the Mac this also happened between two accounts, and the file could lose its extension. Names of up to 230 characters now stay as they are.
- **On the Mac: when a cloud service refuses a folder, its files stay where they are.** IDrive, for example, takes no folder name with a full stop, such as `v1.0`. FileFluss assumed the folder was already there and sent the files anyway, also when moving. It now looks first: if the folder isn't there, nothing in it is copied, the transfer names the folder and the reason, and a move keeps the originals.

## Download

| | File |
|---|---|
| **Mac**: Apple silicon and Intel, macOS 14 or later | `FileFluss-v2.0.0.dmg` |
| **Windows**: Intel or AMD (x64) | `FileFluss-Setup-2.0.0-x64.exe`, or portable: `FileFluss-2.0.0-x64-portable.zip` |
| **Windows**: ARM (Snapdragon, ARM64) | `FileFluss-Setup-2.0.0-arm64.exe`, or portable: `FileFluss-2.0.0-arm64-portable.zip` |

- The Mac app is signed by Rana GmbH and notarized by Apple. Open the DMG and drag FileFluss into Applications, or install it with Homebrew: `brew install --cask rana-gmbh/filefluss/filefluss`.
- The Windows installer needs no administrator rights and keeps FileFluss up to date by itself; the portable version runs from any folder and doesn't update itself. Both are signed by Rana GmbH. Windows 10 (version 2004) or Windows 11.
- `SHA256SUMS.txt` lists the checksum of every file in this release.

Something not working? [Open an issue](https://github.com/rana-gmbh/FileFluss/issues/new) and say whether it's the Mac or the Windows app.
