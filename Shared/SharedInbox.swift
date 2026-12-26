import Foundation

/// Files shared to BetterFiles, handed from the share extension to the app
/// through their App Group folder. Each share is one folder: hidden while it's
/// being filled, then renamed to its ID, so the app never sees half a share.
enum SharedInbox {
    struct Batch: Identifiable, Equatable {
        let id: UUID
        let folder: URL
        let files: [URL]
    }

    /// Opens the app after a share.
    static let openURL = URL(string: "betterfiles://shared")!

    static var root: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return container.appendingPathComponent("Shared Inbox", isDirectory: true)
    }

    // MARK: - Share extension

    static func begin(_ id: UUID) throws -> URL {
        guard let root else { throw CocoaError(.fileNoSuchFile) }
        let folder = root.appendingPathComponent(incomingPrefix + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A free place for `name`: two photos in one share can have the same name.
    static func place(_ name: String, in folder: URL) -> URL {
        var clean = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while clean.hasPrefix(".") { clean.removeFirst() }
        if clean.isEmpty { clean = "File" }
        let ext = (clean as NSString).pathExtension
        let base = ext.isEmpty ? clean : (clean as NSString).deletingPathExtension
        var url = folder.appendingPathComponent(clean)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return url
    }

    static func finish(_ id: UUID) throws {
        guard let root else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.moveItem(at: root.appendingPathComponent(incomingPrefix + id.uuidString),
                                         to: root.appendingPathComponent(id.uuidString))
    }

    static func cancel(_ id: UUID) {
        guard let root else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(incomingPrefix + id.uuidString))
    }

    // MARK: - App

    /// Shares waiting for a place, oldest first. `busy` are already being saved.
    static func waiting(except busy: Set<UUID>) -> [Batch] {
        guard let root else { return [] }
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        func created(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        return folders.sorted { created($0) < created($1) }.compactMap { folder in
            let name = folder.lastPathComponent
            if name.hasPrefix(incomingPrefix) {
                // The extension was closed part way. Give a slow one plenty of time first.
                if created(folder) < Date().addingTimeInterval(-86400) { try? fm.removeItem(at: folder) }
                return nil
            }
            guard let id = UUID(uuidString: name), !busy.contains(id) else { return nil }
            let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            guard !files.isEmpty else {
                try? fm.removeItem(at: folder)
                return nil
            }
            return Batch(id: id, folder: folder, files: files)
        }
    }

    static func remove(_ id: UUID) {
        guard let root else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString))
    }

    private static let incomingPrefix = "incoming-"
}
