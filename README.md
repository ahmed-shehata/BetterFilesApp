<p align="center">
  <img src="docs/images/icon.png" width="144" alt="BetterFiles app icon">
</p>

<h1 align="center">BetterFiles</h1>

<p align="center">
  A faster, friendlier file manager for iPhone and iPad.<br>
  Native SwiftUI, open source, and careful with your files.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS%20%7C%20iPadOS-17%2B-1f6bff" alt="iOS and iPadOS 17 or newer">
  <img src="https://img.shields.io/badge/Swift-SwiftUI-f05138" alt="Built with SwiftUI">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-2ea44f" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#building">Building</a> ·
  <a href="#acknowledgements">Acknowledgements</a>
</p>

<p align="center">
  <img src="docs/images/home.png" width="250" alt="Home screen with locations and saved servers">
  &nbsp;
  <img src="docs/images/on-my-iphone.png" width="250" alt="On My iPhone with app folders merged in">
  &nbsp;
  <img src="docs/images/ftp-download.png" width="250" alt="Downloading a movie from an FTP server">
</p>

BetterFiles works on top of the folders you already have. Add any folder from
iCloud Drive, On My iPhone or a USB drive, and BetterFiles keeps access to it
until you remove it. Connect to a Mac, PC, NAS or FTP server and use it the same way.

## Features

**Browse**

- Add any number of folders as locations, with an iPad layout that has a proper sidebar
- List and grid views with thumbnails, item counts, sorting and hidden files
- Swipeable full-screen gallery for photos and videos, with zoom and inline playback
- Search inside a folder and all its subfolders. File names are remembered on
  your device, so later searches answer right away and only reread what changed
- On My iPhone shows device storage with your app folders merged in. iOS only shares the
  app folders you pick, so a tip at the top helps you add them
- iCloud aware: see what isn't downloaded, download on tap, remove downloads

**Copy and move**

- [Verified copies](#verified-copy-and-move): every file is checked with SHA-256
- Asks when a name is taken: replace, keep both or skip. Folders can be merged
- Add folders you use often to Favorites, on your device or a server
- Make a new folder while choosing where to copy or move, here or on a server
- Moves within the same storage are instant where iOS allows it
- [Interrupted transfers resume](#keeps-going-in-the-background) where they left off, with a
  Live Activity on iOS 26 and later
- Alerts when a copy fails or a connection drops
- [Recently Deleted](#recently-deleted) for every location

**Servers**

- Connect over SMB (Mac, Windows, NAS) or FTP, at home or [through Tailscale](#servers)
- Save as many [servers](#servers) as you like and open one with a tap
- Copy or move files and whole folders to, from and between servers, with speed and time remaining
- Tap a file to preview it without copying it first: text, photos, PDFs and more
- Share files to other apps straight from a server
- Dropped connections reconnect and continue, in both directions
- Something slow? Turn on detailed logs in Settings and share them. They have no names or addresses

**Archives**

- [Compress](#compress-and-uncompress) to ZIP or 7z, with or without a password (AES-256)
- Uncompress ZIP, 7z and RAR, including password-protected and multi-part RAR

**And the rest**

- [Share sheet](#sharing-to-betterfiles): send files from any app straight to a folder or server
- Rename, duplicate, new folder, share and delete, with multi-select
- Get Info with full folder sizes and an on-demand SHA-256 checksum

## How it works

### Verified copy and move

Copies and moves between locations never trust the file system blindly. For
each file BetterFiles:

1. Checks there is enough free space for one copy
2. Copies it while hashing the original (SHA-256), without ever overwriting
   (if you choose Replace, the old file stays until the new copy is verified, then
   goes to Recently Deleted). Copies to other storage go to a hidden file
   first and get their real name only once complete
3. Reads the copy back and compares hashes and size
4. For moves, checks the original still has the same size and date, renames it
   aside and only then deletes it

Every step is journaled, so a transfer that is stopped, runs out of background
time or is killed resumes where it left off. A partial copy left by a crash is
replaced, never trusted. Each finished transfer leaves a receipt with every
file's checksum in Activity. Moves on the same storage are instant renames.

### Keeps going in the background

On iOS 26 and later, copies, moves and duplicates run as a continued
processing task: you can leave the app and iOS shows the transfer's progress as
a Live Activity on the Lock Screen and in the Dynamic Island, where it can also
be stopped. A stopped transfer resumes from its journal next time. On earlier
versions, or when iOS declines the request, the app asks for the usual short
background time instead.

iOS can end that task at any time, and a server drops the connection when the app
is suspended. So transfers to and from servers play silent audio instead, which
keeps the app running. It mixes with other audio and only plays during a
transfer. iOS ignores Live Activity changes from an app that plays audio, so
until you open the app again, the Live Activity counts down by itself.

Keep Running in Background in Settings has another way: location. The Live
Activity then stays up to date, and iOS shows that location is in use. The app
throws the positions away. It can also be turned off. If you plan to publish a
build on the App Store, remove both: Apple doesn't allow background audio or
location for this.

When iOS doesn't show one, as with server transfers, BetterFiles shows its own
Live Activity, on iOS 17 and later. It has the
speed, time left, amount copied and file count, and can pause or stop the
transfer. While you use other apps, the Dynamic Island shows progress and speed.

### Servers

BetterFiles connects to SMB 2 and SMB 3 servers, which is what Macs, Windows PCs and most
NAS boxes use, and to FTP servers. iOS doesn't let apps mount a network drive for the
whole device, so servers appear in BetterFiles only.

To reach a server away from home, connect Tailscale (or another VPN) on your device and add
the server by its Tailscale name or 100.x address.

Uploads and downloads use the same queue, journal and Live Activity as copies.
If the connection drops, BetterFiles reconnects and continues from where the
file stopped, in both directions (or resends it if the server can't resume).
If it can't get back in, an alert, or a notification when you're in another
app, says so and the job waits to be resumed. Files are only
replaced if you say so, once the new one has fully arrived. A file replaced on a server
can't be recovered.

The screen stays awake during a transfer, so auto-lock doesn't cut it off. If iOS
pauses the app after you lock the device or leave, the transfer continues by itself
when you come back.

Copies between two servers are downloaded to your device one file at a time, uploaded, and then
removed from it. Settings can change that to uploading while downloading, which stores nothing
on your device. Files that don't fit always go that way. Moves within one server are renames, so they're instant where the server allows it. Other moves delete each
original only after checking that its copy arrived with exactly the same size. If a server
doesn't give sizes, the original stays.

Servers don't offer checksums, so these copies are checked by size only. FTP isn't
encrypted (no FTPS or SFTP yet). SMB never sends the password itself (Macs are logged in to with
Kerberos when they offer it, like Apple's own apps do), and encrypts files
when the shared folder requires it. SMB 1 isn't supported because it's unsafe. Passwords
are kept in the Keychain.

### Sharing to BetterFiles

Pick BetterFiles in any app's share sheet and it opens at "Save here", with your
recent places one tap away. The share extension only collects the files; the app
does the saving, so it's checked, resumable and works with servers too. If you
leave before choosing a place, the files wait until you're back.

### Compress and uncompress

Compress any items (or a multi-selection) to ZIP or 7z from the context menu.
New archives are read back in full and every checksum is checked before the
archive is kept; extraction checks every checksum too and refuses items that
would land outside their folder. Work happens in a temporary folder, so a
stopped or failed run leaves nothing half-written behind. One item extracts as
itself; several go into a folder named after the archive. Archives use the same
queue as copies, so they show progress in the Dynamic Island and keep running in
the background.

Passwords use AES-256. 7z with a password also encrypts the file names; ZIP
keeps names visible (as every ZIP tool does). Passwords are never saved, so an
interrupted password job has to be started again.

RAR archives can be extracted (including passwords, encrypted names and
multi-part `.part1.rar` sets) but not created: the RAR format's licence only
permits extracting.

### Recently Deleted

Deleting never erases. Items move to a hidden folder at the root of their own
location (so an iCloud item stays in iCloud) and stay there until you restore
them or delete them forever. Restoring recreates missing folders.

### How access works

iOS apps are sandboxed. BetterFiles uses the system folder picker, so it can only
see folders you choose. It stores a bookmark for each one, so access survives
restarts. It cannot read other apps' private data.

## Building

Requirements: Xcode 16 or newer, iOS 17 or newer.

```sh
# Optional: regenerate the project after changing project.yml
xcodegen generate

# Device builds: add your own team and bundle ID
cp Config/Local.xcconfig.example Config/Local.xcconfig
open BetterFiles.xcodeproj
```

`Config/Local.xcconfig` is gitignored, so your signing settings stay local. The app
and its share extension use an App Group named `group.<your bundle ID>`, which Xcode
registers for you with automatic signing.

### Self-test

Debug builds include an end-to-end self-test of the transfer engine and Recently
Deleted (crashes mid-move, corruption, source edits, partial copies, memory use
on a 200 MB file). Launch with `-BetterFilesSelfTest`; results are written to
`Documents/selftest.json`. To watch long transfers, launch once with
`-BetterFilesSlowTransfers` (remembered until `-BetterFilesFastTransfers`).

## Acknowledgements

- [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) (MIT) for ZIP
- [ZipArchive / SSZipArchive](https://github.com/ZipArchive/ZipArchive) (MIT) for password-protected ZIP
- [PLzmaSDK](https://github.com/OlehKulykov/PLzmaSDK) (MIT), based on Igor Pavlov's public-domain
  [LZMA SDK](https://www.7-zip.org/sdk.html), for 7z. Vendored in `Packages/PLzmaSDK` with a small
  patch so folders are stored (see `PATCHES.md` there)
- UnRAR by Alexander Roshal for RAR extraction, vendored in `Packages/CUnrar` (build setup from
  [Unrar.swift](https://github.com/mtgto/Unrar.swift), MIT). UnRAR licence: "UnRAR source code may
  be used in any software to handle RAR archives without limitations free of charge, but cannot be
  used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which
  is proprietary. Distribution of modified UnRAR source code in separate form or as a part of other
  software is permitted, provided that full text of this paragraph, starting from "UnRAR source
  code" words, is included in license, or in documentation if license is not available, and in
  source code comments of resulting package." Full text: `Packages/CUnrar/Sources/CUnrar/license.txt`
- [libsmb2](https://github.com/sahlberg/libsmb2) by Ronnie Sahlberg and contributors for SMB, under
  the [LGPL 2.1](Packages/CSMB2/Sources/CSMB2/libsmb2/LICENCE-LGPL-2.1.txt) or later. Its source is in
  `Packages/CSMB2` with a few small changes, each marked "BetterFiles", so you can change it and
  rebuild the app

## License

MIT. See [LICENSE](LICENSE).
