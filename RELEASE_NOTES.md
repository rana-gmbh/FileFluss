# FileFluss 2.0.1

**Fixed on Windows: the menu beside a cloud account in Settings can be read again.** The Mac app has no changes of its own.

- **On a Mac:** FileFluss offers the update by itself. Or run `brew upgrade --cask filefluss`, or download `FileFluss-v2.0.1.dmg` below.
- **On Windows:** Help → Check for Updates… offers 2.0.1. Or download the installer or the portable version below.

## Fixed

- **On Windows: the … menu in Settings → Cloud Accounts showed empty boxes instead of its entries.** Edit…, Rename… and Remove are readable again. Thanks to Axel for reporting it.

## Download

| | File |
|---|---|
| **Mac**: Apple silicon and Intel, macOS 14 or later | `FileFluss-v2.0.1.dmg` |
| **Windows**: Intel or AMD (x64) | `FileFluss-Setup-2.0.1-x64.exe`, or portable: `FileFluss-2.0.1-x64-portable.zip` |
| **Windows**: ARM (Snapdragon, ARM64) | `FileFluss-Setup-2.0.1-arm64.exe`, or portable: `FileFluss-2.0.1-arm64-portable.zip` |

- The Mac app is signed by Rana GmbH and notarized by Apple. Open the DMG and drag FileFluss into Applications, or install it with Homebrew: `brew install --cask rana-gmbh/filefluss/filefluss`.
- The Windows installer needs no administrator rights and keeps FileFluss up to date by itself; the portable version runs from any folder and doesn't update itself. Both are signed by Rana GmbH. Windows 10 (version 2004) or Windows 11.
- `SHA256SUMS.txt` lists the checksum of every file in this release.

Something not working? [Open an issue](https://github.com/rana-gmbh/FileFluss/issues/new) and say whether it's the Mac or the Windows app.
