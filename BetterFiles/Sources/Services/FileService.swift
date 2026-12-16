import Foundation

enum FileServiceError: LocalizedError {
    case invalidName
    case sameLocation
    case intoItself

    var errorDescription: String? {
        switch self {
        case .invalidName: "That name can't be used."
        case .sameLocation: "The item is already in that folder."
        case .intoItself: "A folder can't be moved or copied into itself."
        }
    }
}

/// File-system operations. Writes go through NSFileCoordinator so cloud
/// providers like iCloud Drive see them correctly.
enum FileService {
    static func list(_ directory: URL) throws -> [FileItem] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: FileItem.resourceKeys,
            options: []
        )
        return urls.compactMap(FileItem.init(listingURL:))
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

    static func duplicate(_ url: URL) throws -> URL {
        let directory = url.deletingLastPathComponent()
        let target = uniqueURL(for: url.lastPathComponent, in: directory, isDirectory: url.hasDirectoryPath, suffix: "copy")
        try coordinateCopy(from: url, to: target)
        return target
    }

    static func copy(_ urls: [URL], to directory: URL) throws {
        for url in urls {
            try checkDestination(directory, for: url)
            let target = uniqueURL(for: url.lastPathComponent, in: directory, isDirectory: url.hasDirectoryPath)
            try coordinateCopy(from: url, to: target)
        }
    }

    static func move(_ urls: [URL], to directory: URL) throws {
        for url in urls {
            try checkDestination(directory, for: url)
            if url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                throw FileServiceError.sameLocation
            }
            let target = uniqueURL(for: url.lastPathComponent, in: directory, isDirectory: url.hasDirectoryPath)
            try coordinateMove(from: url, to: target)
        }
    }

    /// Moves items to the trash where the location supports it, otherwise deletes them.
    static func delete(_ urls: [URL]) throws {
        for url in urls {
            try coordinateWrite(at: url, options: .forDeleting) { url in
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } catch {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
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
        guard !clean.isEmpty, clean != ".", clean != "..", !clean.contains("/"), !clean.contains(":") else {
            throw FileServiceError.invalidName
        }
        return clean
    }

    /// Returns `name` in `directory`, or "name 2", "name 3"... if it's taken.
    static func uniqueURL(for name: String, in directory: URL, isDirectory: Bool, suffix: String? = nil) -> URL {
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let base = isDirectory ? name : (name as NSString).deletingPathExtension
        func make(_ stem: String) -> URL {
            directory.appendingPathComponent(ext.isEmpty ? stem : "\(stem).\(ext)", isDirectory: isDirectory)
        }
        let first = suffix.map { "\(base) \($0)" } ?? base
        var candidate = make(first)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = make("\(first) \(index)")
            index += 1
        }
        return candidate
    }

    private static func checkDestination(_ directory: URL, for url: URL) throws {
        let source = url.standardizedFileURL.path
        let dest = directory.standardizedFileURL.path
        if dest == source || dest.hasPrefix(source + "/") {
            throw FileServiceError.intoItself
        }
    }

    private static func coordinateWrite(at url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { url in
            do { try body(url) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }

    private static func coordinateMove(from source: URL, to target: URL) throws {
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

    private static func coordinateCopy(from source: URL, to target: URL) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [],
                                       writingItemAt: target, options: .forReplacing,
                                       error: &coordinationError) { from, to in
            do { try FileManager.default.copyItem(at: from, to: to) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }
}
