# BetterFiles

A faster, friendlier file manager for iPhone and iPad, built with SwiftUI.

BetterFiles works on top of the folders you already have. Add any folder from
iCloud Drive, On My iPhone, a USB drive or a network share, and BetterFiles keeps
access to it until you remove it.

## Features (v0.10)

- Add any number of folders as locations (security-scoped bookmarks)
- Folder rows show how many items each folder contains
- List and grid views with thumbnails for photos, videos, PDFs and documents, including files still in iCloud
- Swipeable full-screen gallery for photos and videos: pinch or double-tap to zoom, videos play inline, iCloud items download as you reach them
- Sort by name, date, size or kind; folders first; show hidden files
- Recursive search inside a folder and all its subfolders
- iCloud aware: see what isn't downloaded, download on tap, remove downloads
- Quick Look previews for documents, swiping between files
- Rename, duplicate, new folder, move, copy, share and delete, with multi-select
- Compress to ZIP or 7z, with or without a password (AES-256); uncompress ZIP, 7z and RAR
  (including password-protected and multi-part RAR). Tap an archive to extract it
- Get Info with folder sizes and an on-demand SHA-256 checksum
- Its own folder that also appears in the Files app under On My iPhone
- FTP servers: save as many as you like and open one with a tap. Browse, upload, download,
  rename, delete and make folders, with speed and time remaining
- On My iPhone works like in Files: device storage with every app folder merged in. iOS only
  shares the app folders you pick, so a tip at the top lets you add them (several at once)

### Verified copy and move

Copies and moves between locations never trust the file system blindly. For
each file BetterFiles:

1. Hashes the original (SHA-256) and checks there is enough free space
2. Copies it without ever overwriting (name clashes get "name 2")
3. Reads the copy back and compares hashes and size
4. For moves, re-hashes the original, renames it aside, hashes it once more
   and only then deletes it

Every step is journaled, so a transfer that is stopped, runs out of background
time or is killed resumes where it left off. A partial copy left by a crash is
replaced, never trusted. Each finished transfer leaves a receipt with every
file's checksum in Activity. Moves inside one location are instant renames.

### Keeps going in the background

On iOS 26 and later, copies, moves and duplicates run as a continued
processing task: you can leave the app and iOS shows the transfer's progress as
a Live Activity on the Lock Screen and in the Dynamic Island, where it can also
be stopped. A stopped transfer resumes from its journal next time. On earlier
versions, or when iOS declines the request, the app asks for the usual short
background time instead.

### FTP servers

Uploads and downloads use the same queue, journal and Live Activity as copies.
If the connection drops, BetterFiles reconnects and continues from where the
file stopped, in both directions (or resends it if the server can't resume).
If it can't get back in, an alert, or a notification when you're in another
app, says so and the job waits to be resumed. Nothing is ever overwritten.

FTP has no checksums, so these copies are checked by size only. Connections
aren't encrypted (no FTPS or SFTP yet). Passwords are kept in the Keychain.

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

### Self-test

Debug builds include an end-to-end self-test of the transfer engine and Recently
Deleted (crashes mid-move, corruption, source edits, partial copies, memory use
on a 200 MB file). Launch with `-BetterFilesSelfTest`; results are written to
`Documents/selftest.json`. To watch long transfers, launch once with
`-BetterFilesSlowTransfers` (remembered until `-BetterFilesFastTransfers`).

## How access works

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

`Config/Local.xcconfig` is gitignored, so your signing settings stay local.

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

## License

MIT. See [LICENSE](LICENSE).
