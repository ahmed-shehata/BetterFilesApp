# BetterFiles

A faster, friendlier file manager for iPhone and iPad, built with SwiftUI.

BetterFiles works on top of the folders you already have. Add any folder from
iCloud Drive, On My iPhone, a USB drive or a network share, and BetterFiles keeps
access to it until you remove it.

## Features (v0.1)

- Add any number of folders as locations (security-scoped bookmarks)
- List and grid views with thumbnails
- Sort by name, date, size or kind; folders first; show hidden files
- Recursive search inside a folder and all its subfolders
- iCloud aware: see what isn't downloaded, download on tap, remove downloads
- Quick Look previews with swiping between files
- Rename, duplicate, new folder, move, copy, share and delete
- Multi-select with bulk move, copy, share and delete
- Get Info with folder sizes
- Its own folder that also appears in the Files app under On My iPhone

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

## License

MIT. See [LICENSE](LICENSE).
