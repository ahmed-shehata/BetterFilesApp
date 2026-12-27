import Foundation

/// An item's size, dates and kind. iOS refuses a whole request for details when
/// it can't answer part of it, so this falls back to asking for less, then to
/// the file system. A missing size must never pass for an empty file, or a
/// folder for a file.
struct FileDetails {
    private(set) var isDirectory = false
    /// Nil for folders, or if it couldn't be read.
    private(set) var size: Int64?
    private(set) var modified: Date?
    private(set) var created: Date?
    /// Why something is missing.
    private(set) var problem: String?

    /// Ask a directory enumerator for these, so reading them later is free.
    static let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]

    /// Uses what a listing already fetched. For a file that may have changed
    /// since, use `init(current:)`.
    init(of url: URL) {
        self.init(of: url, values: Self.values(of: url, Set(Self.keys)))
    }

    /// Reads everything again.
    init(current url: URL) { self.init(of: url, values: nil) }

    init(of url: URL, values: URLResourceValues?) {
        if let values { fill(from: values) }
        if isComplete { return }
        // A new URL, because the given one remembers earlier answers.
        if let values = Self.values(of: URL(fileURLWithPath: url.path), Set(Self.keys)) { fill(from: values) }
        if isComplete { return }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            isDirectory = isDirectory || attributes[.type] as? FileAttributeType == .typeDirectory
            if !isDirectory { size = size ?? (attributes[.size] as? NSNumber)?.int64Value }
            modified = modified ?? attributes[.modificationDate] as? Date
            created = created ?? attributes[.creationDate] as? Date
        } catch {
            let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            problem = [error.localizedDescription, cause.map { "(\($0.localizedDescription), \($0.code))" }].compactMap { $0 }.joined(separator: " ")
        }
    }

    private var isComplete: Bool { modified != nil && (isDirectory || size != nil) }

    private mutating func fill(from values: URLResourceValues) {
        isDirectory = isDirectory || values.isDirectory == true
        size = size ?? values.fileSize.map(Int64.init)
        modified = modified ?? values.contentModificationDate
        created = created ?? values.creationDate
    }

    #if DEBUG
    /// Self-test: act as if iOS refused every request for details.
    nonisolated(unsafe) static var refusesValues = false
    #endif

    static func values(of url: URL, _ keys: Set<URLResourceKey>) -> URLResourceValues? {
        #if DEBUG
        if refusesValues { return nil }
        #endif
        return try? url.resourceValues(forKeys: keys)
    }
}
