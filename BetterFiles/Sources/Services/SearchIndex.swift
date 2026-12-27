import CryptoKit
import Foundation

/// The names of everything in one location, saved on this device so a search can
/// answer before looking at the folders again.
///
/// It's only ever a head start: `FolderSearch` checks every folder and corrects it.
final class SearchIndex: @unchecked Sendable {
    /// What was in one folder when it was last read.
    struct Folder: Codable, Sendable {
        /// The folder's own date (nanoseconds). It changes when something is added, removed or renamed.
        var modified: Int64
        var readAt: Date
        /// Names joined with "/", which no name can contain. Much faster to load than a list.
        private var names: String
        private var flags: Data

        struct Entry: Sendable {
            var name: String
            var isDirectory = false
            var isHidden = false
            /// A folder that acts as one file.
            var isPackage = false
        }

        init(modified: Int64, readAt: Date, entries: [Entry]) {
            self.modified = modified
            self.readAt = readAt
            names = entries.map(\.name).joined(separator: "/")
            flags = Data(entries.map { ($0.isDirectory ? 1 : 0) | ($0.isHidden ? 2 : 0) | ($0.isPackage ? 4 : 0) })
        }

        var entries: [Entry] {
            // By bytes: a name starting with an accent would otherwise merge with the "/".
            zip(names.utf8.split(separator: UInt8(ascii: "/")), flags).map { name, flag in
                Entry(name: String(decoding: name, as: UTF8.self), isDirectory: flag & 1 != 0, isHidden: flag & 2 != 0, isPackage: flag & 4 != 0)
            }
        }

        /// Quick check before splitting the names.
        func mayContain(_ query: String) -> Bool { names.localizedStandardContains(query) }
    }

    private struct Saved: Codable {
        var version = 1
        var folders: [String: Folder]
    }

    private let file: URL
    private let lock = NSLock()
    private var folders: [String: Folder] = [:]
    private var hasChanges = false
    private var isRemoved = false
    private var lastSave = Date()

    // MARK: - Finding and removing indexes

    /// Replaced in tests.
    nonisolated(unsafe) static var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Search Index", isDirectory: true)
    private nonisolated(unsafe) static let open = NSCache<NSString, SearchIndex>()

    /// The index for a location, loaded from disk the first time. Can take a moment.
    static func index(for root: URL) -> SearchIndex {
        let file = file(for: root)
        if let index = open.object(forKey: file.path as NSString) { return index }
        let index = SearchIndex(file)
        open.setObject(index, forKey: file.path as NSString)
        return index
    }

    /// Forgets a location that was removed from the app.
    static func remove(_ root: URL) { remove(file: file(for: root)) }

    /// Forgets every location except these.
    static func removeAll(except roots: [URL]) {
        let keep = Set(roots.map { file(for: $0).lastPathComponent })
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !keep.contains(name) {
            remove(file: directory.appendingPathComponent(name))
        }
    }

    private static func remove(file: URL) {
        if let index = open.object(forKey: file.path as NSString) {
            // A search may still be using it, and mustn't save it again.
            index.lock.withLock { index.isRemoved = true }
            open.removeObject(forKey: file.path as NSString)
        }
        try? FileManager.default.removeItem(at: file)
    }

    private static func file(for root: URL) -> URL {
        var path = root.standardizedFileURL.path
        // iOS moves the app's own folder when it updates.
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        if path.hasPrefix(home) { path = "~" + path.dropFirst(home.count) }
        let name = SHA256.hash(data: Data(path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".plist")
    }

    // MARK: - Contents

    private init(_ file: URL) {
        self.file = file
        if let data = try? Data(contentsOf: file), let saved = try? PropertyListDecoder().decode(Saved.self, from: data), saved.version == 1 {
            folders = saved.folders
        }
    }

    /// `path` is relative to the location; the location itself is "".
    func folder(_ path: String) -> Folder? { lock.withLock { folders[path] } }

    /// Everything known at or below a folder.
    func folders(below path: String) -> [String: Folder] {
        lock.withLock { path.isEmpty ? folders : folders.filter { Self.isInside($0.key, path) } }
    }

    func store(_ folder: Folder, at path: String) {
        lock.withLock {
            folders[path] = folder
            hasChanges = true
        }
    }

    /// After a complete scan: drops folders below `path` that no longer exist.
    func keepOnly(_ found: Set<String>, below path: String, includingHidden: Bool) {
        lock.withLock {
            let gone = folders.keys.filter { key in
                Self.isInside(key, path) && !found.contains(key) && (includingHidden || !("/" + key).contains("/."))
            }
            guard !gone.isEmpty else { return }
            gone.forEach { folders[$0] = nil }
            hasChanges = true
        }
    }

    /// Saves if something changed, at most every few seconds unless `now`.
    func save(now: Bool) {
        let saved: Saved? = lock.withLock {
            guard hasChanges, !isRemoved, now || Date().timeIntervalSince(lastSave) > 10 else { return nil }
            hasChanges = false
            lastSave = Date()
            return Saved(folders: folders)
        }
        guard let saved else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(saved) else { return }
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        // It can always be made again, so it doesn't belong in backups.
        var folder = Self.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        lock.withLock {
            if !isRemoved { try? data.write(to: file, options: .atomic) }
        }
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        folder.isEmpty || path == folder || path.hasPrefix(folder + "/")
    }

    static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
}
