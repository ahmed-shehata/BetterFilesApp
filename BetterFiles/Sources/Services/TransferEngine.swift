import Foundation

/// One step of a transfer job, persisted in the job's journal.
struct TransferItem: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        /// Create a folder at the destination.
        case directory
        /// Verified file copy (and, for moves, verified removal of the source).
        case file
        /// Atomic rename inside one location; no data is copied.
        case rename
    }

    enum State: String, Codable {
        case pending
        /// Copy written and read back identical; source not yet removed.
        case verified
        case done
        case failed
    }

    var id = UUID()
    var kind: Kind
    var source: String
    var destination: String
    var size: Int64 = 0
    var state: State = .pending
    var sha256: String?
    /// Temporary name of a source being removed, so an interruption can put it back.
    var quarantine: String?
    var note: String?
}

/// A copy or move of one or more items, journaled so it can resume after an
/// interruption. When finished it doubles as the receipt.
struct TransferJob: Codable, Identifiable, Hashable {
    enum Operation: String, Codable {
        case copy, move, duplicate
        /// Make an archive (`format`) of `sources` in `destinationFolder`.
        case compress
        /// Extract the archive in `sources[0]` into `destinationFolder`.
        case extract

        var isArchive: Bool { self == .compress || self == .extract }
    }

    var id = UUID()
    var operation: Operation
    var sources: [String]
    var destinationFolder: String
    var sourceRoot: String
    var destinationRoot: String
    /// Archive format for `.compress` (an `ArchiveFormat` raw value).
    var format: String?
    /// Archive jobs with a password. The password itself is never saved.
    var isProtected: Bool?
    /// How the destination is shown, e.g. an app's name instead of "Documents".
    var destinationName: String?
    var items: [TransferItem] = []
    var planned = false
    var createdAt = Date()
    var finishedAt: Date?

    var isMove: Bool { operation == .move }

    var title: String {
        let count = sources.count == 1 ? "“\(URL(fileURLWithPath: sources[0]).lastPathComponent)”" : "\(sources.count) items"
        let folder = destinationName ?? URL(fileURLWithPath: destinationFolder).lastPathComponent
        switch operation {
        case .copy: return "Copy \(count) to \(folder)"
        case .move: return "Move \(count) to \(folder)"
        case .duplicate: return "Duplicate \(count)"
        case .compress:
            let lock = isProtected == true ? " with password" : ""
            return "Compress \(count) to \(ArchiveFormat(rawValue: format ?? "")?.title ?? "ZIP")\(lock)"
        case .extract: return "Uncompress \(count)"
        }
    }

    var fileCount: Int { items.filter { $0.kind != .directory }.count }
    var failedCount: Int { items.filter { $0.state == .failed }.count }
    var doneCount: Int { items.filter { $0.kind != .directory && $0.state == .done }.count }
    var totalBytes: Int64 { items.filter { $0.kind == .file }.reduce(0) { $0 + $1.size } }
}

enum TransferError: LocalizedError {
    case verificationFailed
    case sourceChanged
    case notEnoughSpace(needed: Int64, available: Int64)
    case missingSource

    var errorDescription: String? {
        switch self {
        case .verificationFailed:
            "The copy didn't match the original, so the original was kept. The bad copy is in Recently Deleted."
        case .sourceChanged:
            "The original changed during the transfer, so it was kept alongside the verified copy."
        case .notEnoughSpace(let needed, let available):
            "Not enough free space: needs \(Format.size(needed)), \(Format.size(available)) available."
        case .missingSource:
            "The original is no longer there."
        }
    }
}

/// Where journals and receipts live.
enum TransferStore {
    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    static var jobs: URL { support.appendingPathComponent("Jobs", isDirectory: true) }
    static var receipts: URL { support.appendingPathComponent("Receipts", isDirectory: true) }

    static func save(_ job: TransferJob) throws {
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        let data = try JSONEncoder.pretty.encode(job)
        try data.write(to: jobs.appendingPathComponent("\(job.id.uuidString).json"), options: .atomic)
    }

    static func finish(_ job: TransferJob) throws {
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        let data = try JSONEncoder.pretty.encode(job)
        try data.write(to: receiptURL(job), options: .atomic)
        try? FileManager.default.removeItem(at: jobs.appendingPathComponent("\(job.id.uuidString).json"))
    }

    static func discard(_ job: TransferJob) {
        try? FileManager.default.removeItem(at: jobs.appendingPathComponent("\(job.id.uuidString).json"))
    }

    static func receiptURL(_ job: TransferJob) -> URL {
        receipts.appendingPathComponent("\(job.id.uuidString).json")
    }

    static func unfinished() -> [TransferJob] {
        load(from: jobs).filter { $0.finishedAt == nil }
    }

    static func allReceipts() -> [TransferJob] {
        load(from: receipts).sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }
    }

    private static func load(from folder: URL) -> [TransferJob] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { try? JSONDecoder.iso.decode(TransferJob.self, from: Data(contentsOf: $0)) }
    }
}

/// Runs one transfer job synchronously. Call from a background task; it checks
/// for cancellation between steps and journals every state change, so a
/// cancelled or killed job can resume where it stopped.
///
/// For every file: hash the source, check free space, copy without overwriting,
/// read the copy back and compare hashes. For moves, re-hash the source, rename
/// it to a temporary name, hash once more and only then delete it.
final class TransferEngine {
    struct Progress: Sendable {
        var filesDone = 0
        var filesTotal = 0
        var bytesDone: Int64 = 0
        var bytesTotal: Int64 = 0
        var current = ""
        /// Size of the file being worked on, and how far through it we are (0...1).
        var currentSize: Int64 = 0
        var currentFraction: Double = 0
        /// What is happening to `current` ("Verifying", "Compressing"...).
        var verb = "Verifying"

        /// Overall progress, including the part of the current file already done.
        var overallFraction: Double {
            if bytesTotal > 0 {
                let done = Double(bytesDone) + Double(currentSize) * currentFraction
                return min(1, done / Double(bytesTotal))
            }
            guard filesTotal > 0 else { return 0 }
            return min(1, (Double(filesDone) + currentFraction) / Double(filesTotal))
        }
    }

    private(set) var job: TransferJob
    private let onProgress: (Progress) -> Void
    private let fm = FileManager.default

    /// Test hooks (self-test only).
    var forceVerifiedCopy = false
    var hookAfterCopy: ((URL) throws -> Void)?
    var hookAfterVerify: ((TransferItem) throws -> Void)?

    // Progress within the current file: every hash pass and the copy is a phase.
    private var progress = Progress()
    private var phase = 0
    private var phases = 1
    private var lastReport = Date.distantPast

    init(job: TransferJob, onProgress: @escaping (Progress) -> Void = { _ in }) {
        self.job = job
        self.onProgress = onProgress
    }

    @discardableResult
    func run() throws -> TransferJob {
        if !job.planned {
            try plan()
            job.planned = true
            try TransferStore.save(job)
        }
        progress = Progress(filesTotal: job.fileCount, bytesTotal: job.totalBytes)
        progress.filesDone = job.items.filter { $0.kind != .directory && ($0.state == .done || $0.state == .failed) }.count
        progress.bytesDone = job.items.filter { $0.kind == .file && ($0.state == .done || $0.state == .failed) }
            .reduce(0) { $0 + $1.size }

        for index in job.items.indices {
            let item = job.items[index]
            if item.state == .done || item.state == .failed { continue }
            if Task.isCancelled { try TransferStore.save(job); throw CancellationError() }

            progress.current = URL(fileURLWithPath: item.source).lastPathComponent
            progress.currentSize = item.kind == .file ? item.size : 0
            progress.currentFraction = 0
            phase = 0
            // Copy: hash, copy, read back. Move adds: re-hash, hash in quarantine.
            phases = job.isMove ? 5 : 3
            report(force: true)
            do {
                switch item.kind {
                case .directory: try runDirectory(index)
                case .rename: try runRename(index)
                case .file: try runFile(index)
                }
            } catch is CancellationError {
                try? TransferStore.save(job)
                throw CancellationError()
            } catch {
                job.items[index].state = .failed
                job.items[index].note = error.localizedDescription
            }
            try TransferStore.save(job)
            if item.kind != .directory {
                progress.filesDone += 1
                progress.bytesDone += item.kind == .file ? job.items[index].size : 0
            }
            progress.currentSize = 0
            progress.currentFraction = 0
            report(force: true)
        }

        if job.isMove { removeEmptySourceFolders() }
        job.finishedAt = Date()
        try TransferStore.finish(job)
        return job
    }

    // MARK: - Progress

    /// Sends progress at most 5 times a second (always when `force`).
    private func report(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.2 else { return }
        lastReport = now
        onProgress(progress)
    }

    private func advance(phaseFraction: Double) {
        let fraction = (Double(phase) + min(1, phaseFraction)) / Double(max(phases, 1))
        progress.currentFraction = min(1, max(progress.currentFraction, fraction))
        report()
    }

    /// Coordinated hash that reports progress as one phase of the current file.
    private func hash(_ url: URL) throws -> FileHasher.Digest {
        let size = max(progress.currentSize, 1)
        defer { phase += 1; advance(phaseFraction: 0) }
        return try FileHasher.coordinatedSHA256(of: url) { [self] bytes in
            advance(phaseFraction: Double(bytes) / Double(size))
        }
    }

    // MARK: - Planning

    private func plan() throws {
        let destinationFolder = URL(fileURLWithPath: job.destinationFolder, isDirectory: true)
        let sameLocation = job.sourceRoot == job.destinationRoot && !forceVerifiedCopy
        var reserved = Set<String>()
        var items: [TransferItem] = []

        for path in job.sources {
            let source = URL(fileURLWithPath: path)
            guard fm.fileExists(atPath: source.path) else {
                items.append(TransferItem(kind: .file, source: path, destination: "", state: .failed,
                                          note: TransferError.missingSource.localizedDescription))
                continue
            }
            let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory, isInside(destinationFolder, source) {
                throw FileServiceError.intoItself
            }
            let target = FileService.uniqueURL(
                for: source.lastPathComponent, in: destinationFolder, isDirectory: isDirectory,
                suffix: job.operation == .duplicate ? "copy" : nil, reserved: reserved
            )
            reserved.insert(target.path)

            if job.isMove && sameLocation {
                items.append(TransferItem(kind: .rename, source: path, destination: target.path))
            } else if isDirectory {
                items.append(TransferItem(kind: .directory, source: path, destination: target.path))
                items.append(contentsOf: planTree(source, into: target))
            } else {
                let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                items.append(TransferItem(kind: .file, source: path, destination: target.path, size: size))
            }
        }
        job.items = items
    }

    private func planTree(_ source: URL, into target: URL) -> [TransferItem] {
        let base = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents.count
        var items: [TransferItem] = []
        guard let enumerator = fm.enumerator(at: source, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
            return items
        }
        while let child = enumerator.nextObject() as? URL {
            if FileService.isInternal(child.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let components = child.resolvingSymlinksInPath().standardizedFileURL.pathComponents.dropFirst(base)
            let destination = components.reduce(target) { $0.appendingPathComponent($1) }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                items.append(TransferItem(kind: .directory, source: child.path, destination: destination.path))
            } else {
                items.append(TransferItem(kind: .file, source: child.path, destination: destination.path,
                                          size: Int64(values?.fileSize ?? 0)))
            }
        }
        return items
    }

    // MARK: - Steps

    private func runDirectory(_ index: Int) throws {
        let target = URL(fileURLWithPath: job.items[index].destination, isDirectory: true)
        if !fm.fileExists(atPath: target.path) {
            try FileService.coordinateWrite(at: target, options: []) { url in
                try self.fm.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }
        job.items[index].state = .done
    }

    private func runRename(_ index: Int) throws {
        let source = URL(fileURLWithPath: job.items[index].source)
        let target = URL(fileURLWithPath: job.items[index].destination)
        if !fm.fileExists(atPath: source.path), fm.fileExists(atPath: target.path) {
            job.items[index].state = .done   // finished before an interruption
            return
        }
        try FileService.coordinateMove(from: source, to: target)
        guard fm.fileExists(atPath: target.path) else { throw TransferError.verificationFailed }
        job.items[index].note = "Moved within the same location"
        job.items[index].state = .done
    }

    private func runFile(_ index: Int) throws {
        let source = URL(fileURLWithPath: job.items[index].source)
        let target = URL(fileURLWithPath: job.items[index].destination)

        // Put back a source left mid-removal by an interruption.
        if let quarantine = job.items[index].quarantine {
            let quarantined = URL(fileURLWithPath: quarantine)
            if fm.fileExists(atPath: quarantined.path), !fm.fileExists(atPath: source.path) {
                try FileService.coordinateMove(from: quarantined, to: source)
            }
            job.items[index].quarantine = nil
            try TransferStore.save(job)
        }

        if job.items[index].state == .pending {
            guard fm.fileExists(atPath: source.path) else { throw TransferError.missingSource }
            let original = try hash(source)
            job.items[index].sha256 = original.hash
            job.items[index].size = original.size
            progress.currentSize = original.size

            if fm.fileExists(atPath: target.path) {
                // Left by an interrupted run. Keep it if it's already identical.
                let existing = try? FileHasher.coordinatedSHA256(of: target)
                if existing != original {
                    try RecentlyDeleted.trash(target, root: URL(fileURLWithPath: job.destinationRoot))
                    job.items[index].note = "Replaced an incomplete copy from an interrupted run (kept in Recently Deleted)"
                    try copy(source, to: target, size: original.size)
                }
            } else {
                try copy(source, to: target, size: original.size)
            }

            let readBack = try hash(target)
            guard readBack == original else {
                _ = try? RecentlyDeleted.trash(target, root: URL(fileURLWithPath: job.destinationRoot))
                throw TransferError.verificationFailed
            }
            job.items[index].state = .verified
            try TransferStore.save(job)
            try hookAfterVerify?(job.items[index])
        }

        if job.isMove {
            try removeVerifiedSource(index, source: source, target: target)
        }
        job.items[index].state = .done
    }

    private func copy(_ source: URL, to target: URL, size: Int64) throws {
        try checkSpace(for: size, at: target.deletingLastPathComponent())
        defer { phase += 1; advance(phaseFraction: 0) }
        try FileService.coordinateCopy(from: source, to: target)
        // Keep the original's dates on our own new copy.
        if let attributes = try? fm.attributesOfItem(atPath: source.path),
           let modified = attributes[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
        }
        try hookAfterCopy?(target)
    }

    private func removeVerifiedSource(_ index: Int, source: URL, target: URL) throws {
        guard let expected = job.items[index].sha256 else { throw TransferError.verificationFailed }
        guard fm.fileExists(atPath: source.path) else {
            // Removed before an interruption; confirm the copy is still good.
            guard try FileHasher.coordinatedSHA256(of: target).hash == expected else { throw TransferError.verificationFailed }
            return
        }
        guard try hash(source).hash == expected else { throw TransferError.sourceChanged }

        let quarantine = source.deletingLastPathComponent()
            .appendingPathComponent(".bf-removing-\(UUID().uuidString.prefix(8))-\(source.lastPathComponent)")
        job.items[index].quarantine = quarantine.path
        try TransferStore.save(job)
        try FileService.coordinateMove(from: source, to: quarantine)
        do {
            guard try hash(quarantine).hash == expected else { throw TransferError.sourceChanged }
            try FileService.coordinateRemove(quarantine)
        } catch {
            _ = try? FileService.coordinateMove(from: quarantine, to: source)
            job.items[index].quarantine = nil
            throw error
        }
        job.items[index].quarantine = nil
    }

    private func checkSpace(for size: Int64, at folder: URL) throws {
        let needed = size * 3 + 32 * 1024 * 1024
        guard let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else { return }
        if available < needed {
            throw TransferError.notEnoughSpace(needed: needed, available: available)
        }
    }

    /// After a move, remove source folders that are now empty, deepest first.
    /// Folders that still contain anything (failed or new files) are kept.
    private func removeEmptySourceFolders() {
        let folders = job.items
            .filter { $0.kind == .directory }
            .map { URL(fileURLWithPath: $0.source, isDirectory: true) }
            .sorted { $0.pathComponents.count > $1.pathComponents.count }
        for folder in folders {
            guard let contents = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
            if contents.isEmpty || contents == [".DS_Store"] {
                try? FileService.coordinateRemove(folder)
            }
        }
    }

    private func isInside(_ candidate: URL, _ folder: URL) -> Bool {
        let a = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        let b = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return a == b || a.hasPrefix(b + "/")
    }
}
