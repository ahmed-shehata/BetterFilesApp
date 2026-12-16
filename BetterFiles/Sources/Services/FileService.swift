import Foundation

enum FileServiceError: LocalizedError {
    case invalidName
    case intoItself

    var errorDescription: String? {
        switch self {
        case .invalidName: "That name can't be used."
        case .intoItself: "A folder can't be moved or copied into itself."
        }
    }
}

/// Single file-system operations. Writes go through NSFileCoordinator so cloud
/// providers like iCloud Drive see them correctly. These can block on cloud
/// providers, so call them off the main thread. Copies and moves go through
/// `TransferEngine` instead.
enum FileService {
    /// Names BetterFiles uses internally; never shown in listings or search.
    static func isInternal(_ name: String) -> Bool {
        name == RecentlyDeleted.folderName || name.hasPrefix(".bf-")
    }

    static func list(_ directory: URL) throws -> [FileItem] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: FileItem.resourceKeys,
            options: []
        )
        return urls
            .filter { !isInternal($0.lastPathComponent) }
            .compactMap(FileItem.init(listingURL:))
            .map { item in
                guard item.isDirectory else { return item }
                var folder = item
                folder.childCount = visibleChildCount(of: item.url)
                return folder
            }
    }

    /// Number of visible items directly inside a folder, matching what the
    /// folder shows by default. Undownloaded iCloud files count too.
    static func visibleChildCount(of folder: URL) -> Int? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return names.reduce(0) { count, name in
            if isInternal(name) { return count }
            let isPlaceholder = name.hasPrefix(".") && name.hasSuffix(".icloud") && name.count > 8
            return name.hasPrefix(".") && !isPlaceholder ? count : count + 1
        }
    }

    static func createFolder(named name: String, in directory: URL) throws -> URL {
        let clean = try validated(name)
        let target = uniqueURL(for: clean, in: directory, isDirectory: true)
        try coordinateWrite(at: target, options: []) { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        return target
    }

    static func rename(_ url: URL, to newName: String) throws -> URL {
        let clean = try validated(newName)
        let target = url.deletingLastPathComponent().appendingPathComponent(clean)
        guard target.lastPathComponent != url.lastPathComponent else { return url }
        if FileManager.default.fileExists(atPath: target.path),
           target.path.lowercased() != url.path.lowercased() {
            throw CocoaError(.fileWriteFileExists)
        }
        try coordinateMove(from: url, to: target)
        return target
    }

    static func startDownloading(_ url: URL) throws {
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    static func removeDownload(_ url: URL) throws {
        try FileManager.default.evictUbiquitousItem(at: url)
    }

    /// Recursively searches for items whose name contains `query`.
    static func search(_ query: String, in root: URL, includeHidden: Bool, limit: Int = 1000) async -> [FileItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            searchSync(needle, in: root, includeHidden: includeHidden, limit: limit)
        }.value
    }

    /// Total size of a folder's contents. Undownloaded cloud files are skipped.
    static func folderSize(_ url: URL) async -> (bytes: Int64, files: Int) {
        await Task.detached(priority: .utility) {
            folderSizeSync(url)
        }.value
    }

    private static func searchSync(_ needle: String, in root: URL, includeHidden: Bool, limit: Int) -> [FileItem] {
        var results: [FileItem] = []
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: FileItem.resourceKeys,
            options: [.skipsPackageDescendants]
        ) else { return results }
        while let url = enumerator.nextObject() as? URL {
            if Task.isCancelled || results.count >= limit { break }
            if isInternal(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard let item = FileItem(listingURL: url) else { continue }
            if item.isHidden && !includeHidden {
                if item.isDirectory { enumerator.skipDescendants() }
                continue
            }
            if item.name.localizedCaseInsensitiveContains(needle) {
                results.append(item)
            }
        }
        return results
    }

    private static func folderSizeSync(_ url: URL) -> (bytes: Int64, files: Int) {
        var total: Int64 = 0
        var count = 0
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: []
        ) else { return (0, 0) }
        while let child = enumerator.nextObject() as? URL {
            if Task.isCancelled { break }
            if isInternal(child.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? child.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if values?.isDirectory == true { continue }
            total += Int64(values?.fileSize ?? 0)
            count += 1
        }
        return (total, count)
    }

    // MARK: - Helpers

    static func validated(_ name: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != ".", clean != "..", !clean.contains("/"), !clean.contains(":"),
              !isInternal(clean) else {
            throw FileServiceError.invalidName
        }
        return clean
    }

    /// Returns `name` in `directory`, or "name 2", "name 3"... if it's taken
    /// on disk or already in `reserved` (paths planned but not yet written).
    static func uniqueURL(for name: String, in directory: URL, isDirectory: Bool,
                          suffix: String? = nil, reserved: Set<String> = []) -> URL {
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let base = isDirectory ? name : (name as NSString).deletingPathExtension
        func make(_ stem: String) -> URL {
            directory.appendingPathComponent(ext.isEmpty ? stem : "\(stem).\(ext)", isDirectory: isDirectory)
        }
        func taken(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path) || reserved.contains(url.path)
        }
        let first = suffix.map { "\(base) \($0)" } ?? base
        var candidate = make(first)
        var index = 2
        while taken(candidate) {
            candidate = make("\(first) \(index)")
            index += 1
        }
        return candidate
    }

    static func coordinateWrite(at url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { url in
            do { try body(url) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }

    /// Atomic rename within the same storage.
    static func coordinateMove(from source: URL, to target: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var bodyError: Error?
        coordinator.coordinate(writingItemAt: source, options: .forMoving,
                               writingItemAt: target, options: .forReplacing,
                               error: &coordinationError) { from, to in
            do {
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            } catch {
                bodyError = error
            }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }

    /// Copies a file. Fails rather than overwriting if the target exists.
    static func coordinateCopy(from source: URL, to target: URL) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [],
                                       writingItemAt: target, options: [],
                                       error: &coordinationError) { from, to in
            do { try FileManager.default.copyItem(at: from, to: to) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }

    static func coordinateRemove(_ url: URL) throws {
        try coordinateWrite(at: url, options: .forDeleting) { url in
            try FileManager.default.removeItem(at: url)
        }
    }
}
