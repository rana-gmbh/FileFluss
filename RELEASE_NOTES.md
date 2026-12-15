# FileFluss 1.8.2

**Copying a folder with subfolders to a cloud account no longer crashes FileFluss or leaves files behind** (Mac). Also: reconnecting an account takes one click, and the progress bar of an upload no longer reads 100% while most of it is still to come.

If you copied folders with subfolders to a cloud account with FileFluss 1.8.1 on a Mac, check that every file arrived, or copy those folders again with 1.8.2 and replace the copies on the account.

- **On a Mac:** FileFluss offers the update by itself. Or run `brew upgrade --cask filefluss`, or download `FileFluss-v1.8.2.dmg` below.
- **On Windows:** Help → Check for Updates… offers 1.8.2. Or download the installer or the portable version below.

## Improved

- **Reconnect fills in what FileFluss already knows.** When an account that signs in with a password (WebDAV, Nextcloud, SFTP, FTP, a Synology, QNAP or other NAS, WordPress, Koofr, GMX) asks to be signed in again, the form now holds the saved password as well as the server and user name, so one click on Reconnect is enough if nothing has changed. And if the saved sign-in can't be read at all, the form still shows the server and user name, and only the password has to be typed again. Editing an account in Settings still asks for the password. On the Mac and on Windows.

## Fixed

- **Copying a folder with subfolders to a cloud account no longer crashes FileFluss, and no file is left behind** (Mac, FileFluss 1.8.1 only). In 1.8.1 a subfolder could count as done while its last files were still on their way: at least one file per subfolder never arrived, and FileFluss crashed when the late ones finished. It happened with every cloud account, from a network drive as from this Mac, and only in the released app — a fault in how the Swift compiler optimizes one way of writing code, which FileFluss no longer uses. A check now keeps it out, and the transfer tests run on every change in a build optimized like the release. Thanks to the user who wrote in, and sent the crash reports that found it.
- **A folder's files go up in the order you see them** (Mac and Windows): "01", "02", … "10", as in the Finder and in Explorer, not in the order the drive happens to keep them, so the names under the progress bar follow the album.
- **Copying a folder to a cloud account no longer shows 100% after its first file** (Mac). Until FileFluss had counted the folder's files, it took the files that had arrived for all there are, so the bar was full and the line said "1 of 1 files" while the rest were still on their way. This showed most on a network drive, where counting takes longer. The bar now waits for the count, then reads "1 of 30 files", and goes by the bytes once their sizes are known. Downloads from services that can't tell a folder's size had the same fault. Windows already counted this way. Thanks to the user who wrote in.

## Download

| | File |
|---|---|
| **Mac**: Apple silicon and Intel, macOS 14 or later | `FileFluss-v1.8.2.dmg` |
| **Windows**: Intel or AMD (x64) | `FileFluss-Setup-1.8.2-x64.exe`, or portable: `FileFluss-1.8.2-x64-portable.zip` |
| **Windows**: ARM (Snapdragon, ARM64) | `FileFluss-Setup-1.8.2-arm64.exe`, or portable: `FileFluss-1.8.2-arm64-portable.zip` |

- The Mac app is signed by Rana GmbH and notarized by Apple. Open the DMG and drag FileFluss into Applications, or install it with Homebrew: `brew install --cask rana-gmbh/filefluss/filefluss`.
- The Windows installer needs no administrator rights and keeps FileFluss up to date by itself; the portable version runs from any folder and doesn't update itself. Both are signed by Rana GmbH. Windows 10 (version 2004) or Windows 11.
- `SHA256SUMS.txt` lists the checksum of every file in this release.

Something not working? [Open an issue](https://github.com/rana-gmbh/FileFluss/issues/new) and say whether it's the Mac or the Windows app.
