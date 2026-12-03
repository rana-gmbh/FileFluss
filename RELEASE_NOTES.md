# FileFluss 1.7.1

**Full access to your whole Google Drive is back, for everyone,** on the Mac and on Windows. **And you can now pick single items from the keyboard,** the way Insert works in Total Commander.

- **On a Mac:** FileFluss offers the update by itself. Or run `brew upgrade --cask filefluss`, or download `FileFluss-v1.7.1.dmg` below.
- **On Windows:** Help → Check for Updates… offers 1.7.1. Or download the installer or the portable version below.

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

## Fixed

- **The index of a network drive is no longer lost when FileFluss restarts** (Mac). After a restart, an SMB or other network share indexed with **Tools → Index Current Source** was wrongly treated as a removed cloud account and its index was deleted. **Settings → Index Status** then said "No Indexed Sources". Disks without a volume UUID were affected the same way. An index that was already lost can't be brought back: index the drive once more after updating, and from then on it stays. Thanks to the user who tracked this down to the exact line. The Windows app wasn't affected.

## Download

| | File |
|---|---|
| **Mac**: Apple silicon and Intel, macOS 14 or later | `FileFluss-v1.7.1.dmg` |
| **Windows**: Intel or AMD (x64) | `FileFluss-Setup-1.7.1-x64.exe`, or portable: `FileFluss-1.7.1-x64-portable.zip` |
| **Windows**: ARM (Snapdragon, ARM64) | `FileFluss-Setup-1.7.1-arm64.exe`, or portable: `FileFluss-1.7.1-arm64-portable.zip` |

- The Mac app is signed by Rana GmbH and notarized by Apple. Open the DMG and drag FileFluss into Applications, or install it with Homebrew: `brew install --cask rana-gmbh/filefluss/filefluss`.
- The Windows installer needs no administrator rights and keeps FileFluss up to date by itself; the portable version runs from any folder and doesn't update itself. Both are signed by Rana GmbH. Windows 10 (version 2004) or Windows 11.
- `SHA256SUMS.txt` lists the checksum of every file in this release.

Something not working? [Open an issue](https://github.com/rana-gmbh/FileFluss/issues/new) and say whether it's the Mac or the Windows app.
