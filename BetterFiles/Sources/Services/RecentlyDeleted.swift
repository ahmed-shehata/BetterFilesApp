import Foundation

/// An item in BetterFiles' Recently Deleted.
struct TrashEntry: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    /// Folder the item came from, relative to its location root ("" = the root).
    var originalFolder: String
    var deletedAt: Date
    var isDirectory: Bool
    var size: Int64?
}

/// Deleting never erases. Items are moved into a hidden folder at the root of
/// their own location, so the move is an instant rename on the same storage
/// (an iCloud item stays in iCloud). They stay until restored or deleted forever.
enum RecentlyDeleted {
    static let folderName = ".BetterFiles Trash"
    private static let infoName = "info.json"

    static func trashFolder(in root: URL) -> URL {
        root.appendingPathComponent(folderName, isDirectory: true)
    }

    @discardableResult
    static func trash(_ url: URL, root: URL) throws -> TrashEntry {
        let details = FileDetails(of: url)
        let entry = TrashEntry(
            id: UUID(),
            name: url.lastPathComponent,
            originalFolder: relativePath(of: url.deletingLastPathComponent(), from: root) ?? "",
            deletedAt: Date(),
            isDirectory: details.isDirectory,
            size: details.size
        )
        let container = trashFolder(in: root).appendingPathComponent(entry.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        do {
            let info = try JSONEncoder.pretty.encode(entry)
            try info.write(to: container.appendingPathComponent(infoName), options: .atomic)
            try FileService.coordinateMove(from: url, to: container.appendingPathComponent(entry.name))
        } catch {
            try? FileManager.default.removeItem(at: container)
            throw error
        }
        return entry
    }

    static func entries(in root: URL) -> [(entry: TrashEntry, item: URL)] {
        let folder = trashFolder(in: root)
        guard let containers = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return []
        }
        return containers.compactMap { container in
            guard let data = try? Data(contentsOf: container.appendingPathComponent(infoName)),
                  let entry = try? JSONDecoder.iso.decode(TrashEntry.self, from: data) else { return nil }
            let item = container.appendingPathComponent(entry.name)
            guard FileManager.default.fileExists(atPath: item.path) else { return nil }
            return (entry, item)
        }
        .sorted { $0.entry.deletedAt > $1.entry.deletedAt }
    }

    /// Moves an item back to its original folder (recreated if needed).
    /// Returns the restored URL, which gets a numbered name if the original is taken.
    @discardableResult
    static func restore(_ entry: TrashEntry, root: URL) throws -> URL {
        let container = trashFolder(in: root).appendingPathComponent(entry.id.uuidString, isDirectory: true)
        let item = container.appendingPathComponent(entry.name)
        let parent = entry.originalFolder.isEmpty ? root : root.appendingPathComponent(entry.originalFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let target = FileService.uniqueURL(for: entry.name, in: parent, isDirectory: entry.isDirectory)
        try FileService.coordinateMove(from: item, to: target)
        try? FileManager.default.removeItem(at: container)
        return target
    }

    /// Puts `new` in the place of `old`, which goes to Recently Deleted. If the
    /// new one can't be put there, the old one comes back.
    static func replace(_ old: URL, with new: URL, root: URL) throws {
        let entry = FileManager.default.fileExists(atPath: old.path) ? try trash(old, root: root) : nil
        do {
            try FileService.coordinateMove(from: new, to: old)
        } catch {
            if let entry, !FileManager.default.fileExists(atPath: old.path) { _ = try? restore(entry, root: root) }
            throw error
        }
    }

    static func deleteForever(_ entry: TrashEntry, root: URL) throws {
        let container = trashFolder(in: root).appendingPathComponent(entry.id.uuidString, isDirectory: true)
        try FileService.coordinateRemove(container)
    }

    /// Path of `url` relative to `root`, or nil if it isn't inside it.
    static func relativePath(of url: URL, from root: URL) -> String? {
        let child = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard child.count >= base.count, Array(child.prefix(base.count)) == base else { return nil }
        return child.dropFirst(base.count).joined(separator: "/")
    }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
