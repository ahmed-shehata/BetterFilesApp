import Foundation

/// A folder in one of the added locations, listed in the sidebar to open directly.
/// Kept as a place and a path inside it, because iOS can move the location itself.
struct FolderFavorite: Identifiable, Codable, Hashable {
    var id = UUID()
    var place: RecentDestination.Place
    var path: String
}

extension LocationStore {
    /// Where a folder is, below the root of its location. Nil if it isn't inside `root`.
    func place(of folder: URL, root: URL) -> (place: RecentDestination.Place, path: String)? {
        guard let path = Self.path(of: folder, inside: root) else { return nil }
        if Self.plain(root) == Self.plain(appFolder) { return (.appFolder, path) }
        guard let location = locations.first(where: { url(for: $0).map(Self.plain) == Self.plain(root) }) else { return nil }
        return (.location(location.id), path)
    }

    /// The other way around. Doesn't check that the folder exists.
    func folder(at place: RecentDestination.Place, path: String) -> (folder: URL, root: URL)? {
        let root: URL
        switch place {
        case .appFolder: root = appFolder
        case .location(let id):
            guard let location = locations.first(where: { $0.id == id }), let url = url(for: location) else { return nil }
            root = url
        case .server: return nil
        }
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (trimmed.isEmpty ? root : root.appendingPathComponent(trimmed, isDirectory: true), root)
    }

    func folder(of favorite: FolderFavorite) -> (folder: URL, root: URL)? { folder(at: favorite.place, path: favorite.path) }

    // MARK: - Favorites

    func favorite(_ folder: URL) -> FolderFavorite? {
        favorites.first { self.folder(of: $0).map { Self.plain($0.folder) } == Self.plain(folder) }
    }

    func toggleFavorite(_ folder: URL, root: URL) {
        if let favorite = favorite(folder) {
            removeFavorite(favorite)
        } else if let (place, path) = place(of: folder, root: root) {
            favorites.append(FolderFavorite(place: place, path: path))
        }
    }

    func removeFavorite(_ favorite: FolderFavorite) { favorites.removeAll { $0.id == favorite.id } }

    /// Follows a folder that was renamed or moved, including favorites inside it.
    func folderMoved(_ old: URL, to new: URL) {
        favorites = favorites.compactMap { favorite in
            guard let folder = folder(of: favorite)?.folder, let inside = Self.path(of: folder, inside: old) else { return favorite }
            let target = inside.isEmpty ? new : new.appendingPathComponent(inside, isDirectory: true)
            // Added folders can be inside each other: the closest one wins.
            let roots = [appFolder] + locations.compactMap { url(for: $0) }
            guard let (place, path) = roots.compactMap({ self.place(of: target, root: $0) }).min(by: { $0.path.count < $1.path.count }) else { return nil }
            var favorite = favorite
            favorite.place = place
            favorite.path = path
            return favorite
        }
    }

    /// Drops favorites that were just deleted.
    func foldersDeleted(_ folders: [URL]) {
        favorites.removeAll { favorite in
            guard let folder = folder(of: favorite)?.folder else { return false }
            return folders.contains { Self.path(of: folder, inside: $0) != nil }
        }
    }

    /// Updates favorites after a move away from this device's folders.
    func filesMoved(_ job: TransferJob) {
        guard job.isMove, job.remoteSource == nil else { return }
        for item in job.items where item.state == .done && item.kind != .file {
            let source = URL(fileURLWithPath: item.source)
            // A folder stays when something in it couldn't be moved.
            guard !FileManager.default.fileExists(atPath: item.source) else { continue }
            if job.operation.isToServer {
                foldersDeleted([source])
            } else {
                folderMoved(source, to: URL(fileURLWithPath: item.destination))
            }
        }
    }

    // MARK: - Paths

    /// iOS gives the same folder with and without "/private", so leave it out.
    private static func plain(_ url: URL) -> String {
        let path = "/" + url.path.split(separator: "/").joined(separator: "/")
        return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    /// The path below `root`, empty for `root` itself, or nil if it's somewhere else.
    private static func path(of folder: URL, inside root: URL) -> String? {
        let folder = plain(folder), root = plain(root)
        if folder == root { return "" }
        return folder.hasPrefix(root + "/") ? String(folder.dropFirst(root.count + 1)) : nil
    }
}
