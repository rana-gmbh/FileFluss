# FileFluss 1.8.0

**Tools → Find Duplicates… finds the copies of your files** across your cloud services and folders, on the Mac and on Windows. **Full access to your whole Google Drive is back, for everyone.** **There are four new cloud services: IDrive, 115, TeraBox and Telegram.** **You can now pick single items from the keyboard,** the way Insert works in Total Commander. **And FileFluss now speaks French and Spanish.**

- **On a Mac:** FileFluss offers the update by itself. Or run `brew upgrade --cask filefluss`, or download `FileFluss-v1.8.0.dmg` below.
- **On Windows:** Help → Check for Updates… offers 1.8.0. Or download the installer or the portable version below.

## Find duplicate files

![Find Duplicates in FileFluss](https://github.com/rana-gmbh/FileFluss/raw/v1.8.0/Screenshots/FileFluss%20Find%20Duplicates.webp)

**Tools → Find Duplicates…** finds files that are copies of each other, across your cloud accounts and the folders on your computer, on the Mac and on Windows.

- **Tick where to look:** any of your connected accounts, the folder each panel shows, and any folder you add with **Add Folder…**. All of them are read at the same time, and you can cancel at any point and keep what was found.
- **Copies are grouped, with how sure FileFluss is.** Only files of the same size can be copies. **Identical** means their checksums match: FileFluss compares the checksums the services report (MD5 from Google Drive, Koofr and Jottacloud, SHA-1 from Box and 115, Dropbox's content hash, the checksums Nextcloud keeps) and reads the files on your computer to work out the same checksum, so a local file and its copy in Google Drive or Dropbox are recognised even under another name.
- **Likely** means the same name and size, but nothing could compare the contents, for example a file in Dropbox and one in Google Drive, or a service that reports no checksum. Turn on **Download files to confirm likely duplicates** and FileFluss downloads just the copies it can't otherwise compare, checks them byte for byte, and deletes the download again.
- **Sort the groups** by size, largest or smallest first, by the space the extra copies take, or by the number of copies. **Show** hides groups below 1 MB, 10 MB, 100 MB or 1 GB, and **Show likely duplicates** can be turned off.
- **For each copy:** Reveal in Panel opens its folder with the file selected; files on your computer can also be opened directly. **Delete…** asks first, and for a likely duplicate it reminds you that the contents weren't compared. A file on your computer goes to the Trash (the Recycle Bin on Windows); a file in a cloud account is deleted there. FileFluss checks first that the file hasn't changed since the scan, and the last copy of a group is never offered for deletion.
- **Placeholders aren't downloaded.** Files that iCloud Drive or OneDrive keep only in the cloud are listed, but not read.

## Google Drive with your own Google client

Google lets an app it hasn't verified give full Drive access to no more than 100 users. FileFluss's own Google client reached that limit, so new users could only add **Google Drive (Selected Folders)**, which sees just the folders you pick, one by one. For many of you that was too little.

**"Google Drive" can now sign in with a Google client of your own:** an OAuth client in your own Google Cloud project. It's free and takes about five minutes to set up. Because you're the only one using it, Google's limit of 100 users never gets in your way.

- **Add Account → Google Drive** now starts on **Own Google Client**. Paste the Client ID and Client Secret there. **How do I get a Client ID and Secret?** lists the five steps in Google Cloud Console, each linked to its page: create a project, enable the Google Drive API, set up Google Auth Platform with External as the audience, publish the app, and create an OAuth client of type Desktop app.
- **Publish the app so its status is In production.** While it's in Testing, Google ends the sign-in after 7 days.
- **Google warns that it hasn't verified the app** when you sign in. That's expected for your own client: choose Advanced and continue to your app.
- **A second Google Drive account is filled in** with the client you already use, so one client serves all your Google accounts.
- **If your project is missing something, FileFluss says what.** If the Google Drive API isn't enabled, or Drive was left unticked on Google's permission page, the account isn't added and FileFluss tells you which to fix. If Google doesn't accept the Client ID and Client Secret, FileFluss asks you to copy both again from the same client instead of reporting a wrong password.
- **Your client is kept with the account's sign-in,** in the Keychain on the Mac and encrypted for your Windows user on Windows, and is used every time the sign-in is renewed.

**Accounts you already have keep working as they are.** An account connected with FileFluss's client keeps using it, and **Sign In Again** always uses the client the account already has. To move an account to your own client, edit it and choose **Own Google Client**. There's no need to remove it, so its sync rules stay. **FileFluss Client** is still offered, but it only works for Google accounts that were connected with it before.

**Google Drive (Selected Folders)** stays as the option that needs no setup and has no user limit. It now points to "Google Drive" with your own client for anyone who needs the whole Drive.

## IDrive

**FileFluss now works with IDrive's Cloud Drive** ([idrive.com](https://www.idrive.com)), on the Mac and on Windows. It's the Cloud Drive of a personal IDrive account. It doesn't cover your computer backups or IDrive e2.

- **You sign in on IDrive's own login page,** in a window FileFluss opens when you click Connect. IDrive asks for a captcha there, and for your second factor if you've set one up. FileFluss never sees your password: it takes over once IDrive's web app has opened, and the window closes by itself.
- **IDrive has no public interface for apps,** so FileFluss uses the one IDrive's own web app uses.
- **Browse, copy and move, upload and download, rename, delete and create folders**, and the account shows how much of your storage is used.
- **Large files go up in pieces,** the way IDrive's web app sends them, and IDrive checks every finished file against its MD5 checksum.
- **Files keep their modification date** when you upload them.
- **Each sign-in starts afresh,** so a second IDrive account doesn't pick up the first one's session. If IDrive ends the sign-in, edit the account and choose **Re-authorize**.
- **On Windows** the sign-in window needs the Microsoft Edge WebView2 Runtime. It comes with Windows 10 and 11, so it's normally already there. If it's missing, FileFluss says so.

## 115

**FileFluss now works with 115** ([115.com](https://115.com)), on the Mac and on Windows.

- **You sign in with a QR code:** click Connect, then scan the code with the 115 app on your phone and confirm there.
- **With an AppID from 115's Open Platform,** FileFluss uses 115's official interface, and its sign-in renews itself. Enter the AppID in the optional field before you click Connect; **Open 115 Open Platform** takes you to where you get one.
- **Without an AppID,** FileFluss signs in the way 115's own apps do. 115 counts this as its Alipay mini program, so if you use that, it gets signed out there.
- **Browse, copy and move, upload and download, rename, delete and create folders**, and the account shows how much of your storage is used.
- **Files 115 already has are added without uploading them again,** as in 115's own apps.
- **115 turns away apps that call it too quickly,** so FileFluss spaces its calls out and waits when 115 asks it to.

## TeraBox

**FileFluss now works with TeraBox** ([terabox.com](https://www.terabox.com)), on the Mac and on Windows, and reaches your whole TeraBox drive.

- **You sign in on TeraBox's own website,** in a window FileFluss opens when you click Connect. TeraBox may ask for a captcha there. FileFluss never sees your password: it takes over once you're signed in, and the window closes by itself.
- **TeraBox's interface for apps would only reach a folder of FileFluss's own,** and TeraBox hands out access to it only on request. So FileFluss uses the interface TeraBox's own website uses. It isn't an official interface, so it may stop working when TeraBox changes its website.
- **Browse, copy and move, upload and download, rename, delete and create folders**, and the account shows how much of your storage is used.
- **Files TeraBox already has are added without uploading them again,** as on TeraBox's website.
- **Files keep their modification date** when you upload them.
- **TeraBox doesn't accept every name.** Names with `: ? | " < > *`, with most emoji or with control characters can't be stored there. FileFluss tells you which file or folder it is, so you can rename it.
- **Each sign-in starts afresh,** so a second TeraBox account doesn't pick up the first one's session. If TeraBox ends the sign-in, edit the account and choose **Re-authorize**.
- **On Windows** the sign-in window needs the Microsoft Edge WebView2 Runtime, as for IDrive.

## Telegram

**FileFluss now uses Telegram as cloud storage** ([telegram.org](https://telegram.org)), on the Mac and on Windows.

- **Your files are kept in Saved Messages and in channels you create.** The top level of the account lists Saved Messages and every channel you created; each is a folder. Creating a folder at the top level creates a new channel. Channels you only joined don't appear.
- **Folders inside work too.** Each file FileFluss uploads carries its path as its caption, such as `/Projects/2026/report.pdf`. Files you sent to Saved Messages or a channel yourself appear there under their own names.
- **Renaming and moving within a chat only changes captions,** so nothing is uploaded again. Copying and moving to another chat forwards the files, without uploading them again either.
- **Browse, copy and move, upload and download, rename, delete and create folders.** Telegram has no storage limit, only a limit per file: 2 GB, or 4 GB with Telegram Premium.
- **You need an api_id and api_hash of your own.** Sign in at [my.telegram.org](https://my.telegram.org/apps), open "API development tools" and create an app; **Open my.telegram.org** in the account form takes you there. Then enter your phone number, the login code Telegram sends to your Telegram app, and your cloud password if you've set up two-step verification.
- **FileFluss talks to Telegram directly,** over Telegram's own encrypted protocol (MTProto), the way Telegram's apps do. The sign-in is kept in the Keychain on the Mac and encrypted for your Windows user on Windows. FileFluss never stores your cloud password.

## Select single items from the keyboard

**Toggle Selection** selects or deselects the item at the cursor and leaves the rest of the selection as it is, as in Total Commander. Thanks to MilanMasek for asking for it ([#81](https://github.com/rana-gmbh/FileFluss/issues/81)).

- **Each press moves the cursor on to the next item.** Hold the key down to go through a run of items.
- **Once you've started, the cursor keys move only the cursor:** ↑ and ↓, Home and End, Page Up and Page Down, and ← and → in the gallery. Press Toggle Selection wherever you want to add or remove an item.
- **Esc, a click, Deselect All or another folder stops it,** and the selection stays as it is. If you deselect the last selected item, the item at the cursor becomes the selection, as in Total Commander.
- **Items you've already selected stay selected,** including ones you selected with ⇧ or ⌘ (Shift or Ctrl on Windows).
- **It works in the list and in the gallery,** for folders on your computer and in every cloud account.
- **The key is fn-Return on the Mac:** the keypad's Enter, if your keyboard has one. **On Windows it's Ctrl+Space in Explorer Style,** as in Explorer, **and Insert in Commander Style,** as in Total Commander. Space stays Quick Look. You'll also find the command in Edit → Toggle Selection, and you can give it any key in Settings → Keyboard Map, under Selection.
- **On the Mac,** the cursor is an outline around the row, or a border around the tile in the gallery. In the Keyboard Map, fn-Return and Insert (on a PC keyboard) can now be used for any command.
- **On Windows,** the cursor is the row with keyboard focus, the one with the border. Ctrl and the arrow keys move it without selecting anything, so the first press of Toggle Selection starts there.

## French and Spanish

**FileFluss is now available in French and Spanish,** on the Mac and on Windows, next to English, German and Simplified and Traditional Chinese.

- **Pick it in Settings → General → Language.** The window switches at once; on the Mac, the menu bar follows after a relaunch.
- **System Default picks it by itself** when French or Spanish is your system language.
- **The Windows installer speaks both languages too.**

## Safer connections

- **A self-signed certificate is trusted only while it stays the same** (Mac). With **Allow self-signed certificate** on, FileFluss accepted whatever certificate the server showed, every time, so someone on the network between you and your NAS could have presented their own and read your password. FileFluss now remembers the certificate it sees first. If the server later shows a different one, FileFluss doesn't connect; when you edit the account and connect again, it shows both fingerprints and asks whether to trust the new one. A certificate from a recognised authority is always accepted. This covers Seafile, Synology, QNAP, UGREEN, ASUSTOR and FTPS. Accounts you already have remember the certificate on their next connection. The Windows app already worked this way.
- **Your Synology password no longer appears in the server's logs** (Mac and Windows). FileFluss sent the user name and password to the NAS in the web address of the sign-in request, which DSM and any reverse proxy in front of it write to their access logs. They now go in the body of the request, as they already did for QNAP.
- **Web sign-ins leave nothing behind on the disk** (Windows). The windows for TeraBox, IDrive and the other services you sign in to on their own website now keep the session in memory only, as on the Mac. What an interrupted sign-in left behind is removed when FileFluss starts and quits.
- **Your GoPro's certificate is remembered** (Mac and Windows). FileFluss now keeps the certificate a camera on your network (COHN) shows the first time and refuses a different one later, even when the camera gets a new address. The Mac accepted any certificate from the camera; Windows trusted the first one seen after each start.
- **Sign-ins stay on the server they were made for** (Mac). If a NextCloud, Seafile, Koofr, Jottacloud or IDrive server redirects a request to another host or from HTTPS down to HTTP, FileFluss no longer sends your sign-in along.
- **The sign-in page FileFluss opens in your browser can only be reached from your own Mac** (Mac). It used to listen on your network too while it waited.
- **The support log masks passwords, tokens and cookies** (Mac and Windows), even when a server's answer is cut short in the log. Windows already masked most of them.
- **Editing an account warns about plain HTTP** (Mac), as adding one already did, when the server address starts with http:// and the password would travel unencrypted.

## Fixed

- **The space check before copying works as on the Mac** (Windows). With **Check available space before copy or move** on, files that the copy replaces now count as freeing their space, moving within one drive or one account is no longer checked, and the warning names the account the files are going to.

- **The index of a network drive is no longer lost when FileFluss restarts** (Mac). After a restart, an SMB or other network share indexed with **Tools → Index Current Source** was wrongly treated as a removed cloud account and its index was deleted. **Settings → Index Status** then said "No Indexed Sources". Disks without a volume UUID were affected the same way. An index that was already lost can't be brought back: index the drive once more after updating, and from then on it stays. Thanks to the user who tracked this down to the exact line. The Windows app wasn't affected.
- **The Kind column shows "Folder" in your language** (Mac). Folders and files without an extension were labelled "Folder" and "Document" in English, whatever language FileFluss was set to. The Windows app wasn't affected.
- **Copying or moving files from one cloud account to another is faster** (Mac and Windows). Each file now goes up to the other account as soon as it has come down, while the next ones are still downloading. Before, the Mac downloaded the whole selection before uploading anything, and Windows waited for each upload before starting the next download. The files still pass through this computer on the way, but only a few at a time, so a big transfer no longer needs room for all of it on your disk.
- **Changes you saved to a cloud file opened from FileFluss are no longer deleted** (Mac). When you opened such a file again, FileFluss replaced its local copy with the version from the account, even if you had edited the copy in another app in the meantime. The edited copy is now kept beside it as "Name (edited date).ext", and FileFluss tells you where it is. The Windows app already did this.
- **Removing a cloud account now also removes its sign-in** (Mac). Its tokens, passwords and keys used to stay in the Keychain after the account was gone. The Windows app already removed them, and now also makes sure a sign-in being renewed at that moment isn't saved again.
- **Renaming or moving a file on Amazon S3 no longer loses it when the copy fails** (Mac). S3 can report a failed copy as a success, and FileFluss then deleted the original. The Windows app already checked for this.
- **Large uploads no longer load the whole file into memory** (Mac and Windows). On the Mac, uploads to kDrive, Koofr, pCloud, Seafile, WordPress and Dropbox read the entire file into memory first, so a file of several gigabytes could slow the Mac down or fail. They now stream from disk. On Windows, IDrive and TeraBox no longer copy every piece of a large upload several times, and a large JSON file downloaded from IDrive goes straight to disk on both.
- **A Box file that isn't ready yet is no longer saved as an empty or wrong file** (Mac and Windows). Box sometimes answers a download with "not ready, try again shortly". FileFluss now waits as Box asks and tries again, and the file you already had stays untouched until the real one arrives.
- **A failed download no longer leaves pieces behind or removes the file it was replacing** (Mac). Downloads that a service refused left their partial data in the staging folder, and iCloud Drive and Google Drive deleted the old file before the new one was in place. The Windows app already worked this way.
- **Keep Both on upload no longer copies the file first** (Mac). The original goes up under its new name directly, so a large file no longer makes FileFluss pause while it's copied, and no copy is left behind.
- **Cancelling an archive before it starts no longer crashes FileFluss** (Mac), and a zip, tar or 7z that fails or is cancelled while being created is removed instead of left half-written.
- **Copy and paste between two cloud accounts works like dragging** (Mac). ⌘C and ⌘V now use the staging folder from Settings → Storage and upload each file as soon as it has come down, and a cut deletes only what arrived.
- **FileFluss stays responsive during heavy work** (Mac and Windows). Searching, indexing, storage analysis, finding duplicates, preparing a download over existing files and removing an offline index no longer hold up the window. Closing the storage analysis or the search stops the work behind it.
- **"This PC" appears at once even with a dead network drive** (Windows). Drives are checked side by side, and one that doesn't answer within three seconds is listed without its size instead of holding up the list.
- **Searching an offline index inside a folder finds everything in that folder** (Windows). Matches elsewhere on the drive could use up the result limit before the folder's own files were counted. On the Mac, an offline search with no offline drives no longer returns results from every drive.
- **Progress no longer runs past 100%** (Mac and Windows) when Synology, Drime, WordPress or Telegram send part of a file a second time.
- **Faster listings and transfers with many files** (Mac and Windows). Big GitHub repositories, Telegram chats, Mega accounts and Filen folders list much faster, Box lists large folders with the paging Box recommends, TeraBox can no longer get stuck listing a folder forever, finding duplicates reads only the start of files that can't match, and a copy of many folders lists several at once while it plans. Extracting tar, 7z and rar archives reads them one time fewer on the Mac.
- **Uploads and downloads move up to four files at once** (Mac and Windows). Between a cloud account and this computer, files went one at a time, so a folder of many small files waited for one round trip after another. Now up to four go side by side; a file of 64 MB or more still travels alone, so it gets the whole connection. Conflicts are still asked one at a time, Cancel stops every file under way, and a file that fails doesn't stop the others.
- **Copying on your Mac shows its progress and can be cancelled in the middle of a file** (Mac). Copying between folders, or moving to another disk, now shows bytes, speed and time left. The copy is made under a temporary name and gets its real name only once it's complete, so a cancelled or failed copy no longer leaves a half-copied folder that looks finished, and a file being replaced stays as it was. The Windows app already showed the progress.
- **A large upload no longer starts over after one failed piece** (Mac and Windows). When a piece of a large upload fails because the connection dropped, the service was busy or it asked FileFluss to slow down, that piece is sent again, up to three times, waiting as long as the service asks. Google Drive, OneDrive and Dropbox first check how much they already have and go on from there. This covers Google Drive, OneDrive, Dropbox, Filen, Internxt, IDrive, 115 and Telegram. Google Drive's own way of saying "slow down" is now recognised too, and when OneDrive's answer to the last piece is lost, FileFluss checks whether the file arrived instead of reporting a failed upload.
- **Encrypted uploads no longer load the whole file into memory** (Mac). Mega, Filen and Internxt read the entire file, and Mega and Internxt also its encrypted copy, into memory before uploading, and Mega and Internxt did the same when downloading. They now encrypt and decrypt a piece at a time from disk. The Windows app already worked this way.
- **A Telegram upload with a failed piece is no longer sent incomplete** (Windows). When nothing was showing the upload's progress, a piece that failed went unnoticed and the file was sent without it. The Mac wasn't affected.
- **Files uploaded to Mega carry their integrity check** (Mac). Mega files carry a checksum (MAC) that MEGA's apps and FileFluss use to check a file when it's downloaded. The Mac app left it empty, so files it uploaded couldn't be checked. It now sends the real one, as MEGA's apps and the Windows app do. Files uploaded before stay as they are and still download.
- **Cancel stops Telegram and Mega at once** (Mac). Cancelling a Telegram transfer could wait up to two minutes for the request under way, and Mega's security challenge kept every processor core busy until it was solved. Both now stop straight away, as on Windows.
- **kDrive notices folders deleted elsewhere** (Mac). After a folder was deleted in the browser or another app, FileFluss could still upload into it, or report a new folder as created when it wasn't. Opening the parent folder now updates what FileFluss knows, as on Windows.

## Download

| | File |
|---|---|
| **Mac**: Apple silicon and Intel, macOS 14 or later | `FileFluss-v1.8.0.dmg` |
| **Windows**: Intel or AMD (x64) | `FileFluss-Setup-1.8.0-x64.exe`, or portable: `FileFluss-1.8.0-x64-portable.zip` |
| **Windows**: ARM (Snapdragon, ARM64) | `FileFluss-Setup-1.8.0-arm64.exe`, or portable: `FileFluss-1.8.0-arm64-portable.zip` |

- The Mac app is signed by Rana GmbH and notarized by Apple. Open the DMG and drag FileFluss into Applications, or install it with Homebrew: `brew install --cask rana-gmbh/filefluss/filefluss`.
- The Windows installer needs no administrator rights and keeps FileFluss up to date by itself; the portable version runs from any folder and doesn't update itself. Both are signed by Rana GmbH. Windows 10 (version 2004) or Windows 11.
- `SHA256SUMS.txt` lists the checksum of every file in this release.

Something not working? [Open an issue](https://github.com/rana-gmbh/FileFluss/issues/new) and say whether it's the Mac or the Windows app.
