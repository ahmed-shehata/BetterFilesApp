import Foundation
import OSLog

/// One step of a transfer job, persisted in the job's journal.
struct TransferItem: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        /// Create a folder at the destination.
        case directory
        /// Verified file copy (and, for moves, verified removal of the source).
        case file
        /// Atomic rename inside one location or server; no data is copied.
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
    /// The source's modification date when it was copied. A move removes the
    /// source only if it's unchanged. Missing in journals from older builds,
    /// which then re-hash the source instead. Seconds since 2001 as a number:
    /// journals store dates to the whole second, which is too coarse here.
    var modifiedTime: Double?
    /// To a server: part of this file may already be there. Renames: it may already have happened.
    var started: Bool?
    /// The user chose to replace the file at `destination`. The new one is
    /// completed under a temporary name first, so the old one stays until then.
    var replaces: Bool?
    var note: String?

    var isReplacing: Bool { replaces == true }

    /// Where a copy that replaces a file on this device is made.
    var replacementURL: URL {
        URL(fileURLWithPath: destination).deletingLastPathComponent().appendingPathComponent(".bf-replacing-\(id.uuidString)")
    }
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
        /// Copy from the server `serverID`; sources are paths on it.
        case download
        /// Copy to the server `serverID`; destinations are paths on it.
        case upload
        /// Copy from the server `sourceServerID` to `serverID`, which can be the same one.
        case relay

        var noun: String {
            switch self {
            case .copy, .duplicate: "Copy"
            case .move: "Move"
            case .compress: "Compress"
            case .extract: "Uncompress"
            case .download: "Download"
            case .upload: "Upload"
            case .relay: "Copy"
            }
        }

        var isRemote: Bool { self == .download || self == .upload || self == .relay }
        /// Whether the files end up on a server.
        var isToServer: Bool { self == .upload || self == .relay }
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
    /// The app's container when the job was saved, to follow it if iOS moves it.
    var homePath: String?
    /// How the destination is shown, e.g. an app's name instead of "Documents".
    var destinationName: String?
    /// The saved server a download or upload uses.
    var serverID: UUID?
    /// The server a `.relay` copies from.
    var sourceServerID: UUID?
    /// Moves to or from a server: delete each original once its copy is confirmed.
    var removesSource: Bool?
    /// The share these files came from. Its copies are cleared once they're saved.
    var sharedBatch: UUID?
    var items: [TransferItem] = []
    var planned = false
    var createdAt = Date()
    var finishedAt: Date?

    var isMove: Bool { operation == .move || removesSource == true }
    var noun: String { isMove ? "Move" : operation.noun }
    /// The saved server the originals are on.
    var remoteSource: UUID? { operation == .download ? serverID : sourceServerID }

    /// What is being moved: "Photos", or "3 items".
    var shortName: String {
        sources.count == 1 ? URL(fileURLWithPath: sources[0]).lastPathComponent : "\(sources.count) items"
    }

    var title: String {
        let count = sources.count == 1 ? "“\(URL(fileURLWithPath: sources[0]).lastPathComponent)”" : "\(sources.count) items"
        let folder = destinationName ?? URL(fileURLWithPath: destinationFolder).lastPathComponent
        if sharedBatch != nil { return "Save \(count) to \(folder)" }
        if isMove { return "Move \(count) to \(folder)" }
        switch operation {
        case .copy, .relay: return "Copy \(count) to \(folder)"
        case .move: return ""  // Handled above.
        case .duplicate: return "Duplicate \(count)"
        case .compress:
            let lock = isProtected == true ? " with password" : ""
            return "Compress \(count) to \(ArchiveFormat(rawValue: format ?? "")?.title ?? "ZIP")\(lock)"
        case .extract: return "Uncompress \(count)"
        case .download: return "Download \(count) to \(folder)"
        case .upload: return "Upload \(count) to \(folder)"
        }
    }

    /// Copies here are compared by checksum. Servers offer none, so those are only checked by size.
    var doneWord: String { operation.isRemote ? (isMove ? "moved" : "copied") : "verified" }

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
    case replacementFailed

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
        case .replacementFailed:
            "The new copy didn't match the original, so nothing was replaced."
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

    static func journalURL(_ id: UUID) -> URL {
        jobs.appendingPathComponent("\(id.uuidString).json")
    }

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
        job.items.filter { $0.state == .pending }.forEach { RemoteEngine.removePartial($0, of: job) }
        if !job.operation.isRemote { job.items.forEach(TransferEngine.removeReplacement) }
        try? FileManager.default.removeItem(at: jobs.appendingPathComponent("\(job.id.uuidString).json"))
    }

    static func receiptURL(_ job: TransferJob) -> URL {
        receipts.appendingPathComponent("\(job.id.uuidString).json")
    }

    static func unfinished() -> [TransferJob] {
        load(from: jobs).filter { $0.finishedAt == nil }.map { job in
            var job = job
            if job.rebaseToCurrentContainer() { try? save(job) }
            return job
        }
    }

    static func allReceipts() -> [TransferJob] {
        load(from: receipts).sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }
    }

    private static func load(from folder: URL) -> [TransferJob] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { try? JSONDecoder.iso.decode(TransferJob.self, from: Data(contentsOf: $0)) }
    }
}

// MARK: - App container moves

extension TransferJob {
    /// iOS can move the app's own container (a new folder ID) when the app is
    /// updated, which leaves a saved job pointing at paths that no longer exist.
    /// Moves the job's paths into the current container. Returns true if any changed.
    ///
    /// Older journals didn't record the container, so it's worked out from a
    /// path that's missing at its old place but present in the current container.
    mutating func rebaseToCurrentContainer() -> Bool {
        let home = Self.withoutPrivate(NSHomeDirectory())
        let oldHome: String
        if let homePath {
            oldHome = Self.withoutPrivate(homePath)
        } else if let inferred = inferOldHome(current: home) {
            oldHome = inferred
        } else {
            homePath = home
            return false
        }
        guard oldHome != home else { return false }

        func map(_ path: String) -> String {
            let plain = Self.withoutPrivate(path)
            guard plain == oldHome || plain.hasPrefix(oldHome + "/") else { return path }
            return home + plain.dropFirst(oldHome.count)
        }
        sources = sources.map(map)
        destinationFolder = map(destinationFolder)
        sourceRoot = map(sourceRoot)
        destinationRoot = map(destinationRoot)
        for index in items.indices {
            items[index].source = map(items[index].source)
            if !items[index].destination.isEmpty { items[index].destination = map(items[index].destination) }
            if let quarantine = items[index].quarantine { items[index].quarantine = map(quarantine) }
        }
        homePath = home
        return true
    }

    private func inferOldHome(current: String) -> String? {
        let pattern = #"^(.*/Containers/Data/Application/[0-9A-Fa-f-]{36})(/.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let fm = FileManager.default
        for path in [sourceRoot, destinationRoot, destinationFolder] + sources {
            let plain = Self.withoutPrivate(path)
            let range = NSRange(plain.startIndex..., in: plain)
            guard let match = regex.firstMatch(in: plain, range: range),
                  let containerRange = Range(match.range(at: 1), in: plain),
                  let restRange = Range(match.range(at: 2), in: plain) else { continue }
            let container = String(plain[containerRange])
            guard container != current, !fm.fileExists(atPath: path),
                  fm.fileExists(atPath: current + plain[restRange]) else { continue }
            return container
        }
        return nil
    }

    private static func withoutPrivate(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }
}

/// Runs one transfer job synchronously. Call from a background task; it checks
/// for cancellation between steps and journals every state change, so a
/// cancelled or killed job can resume where it stopped.
///
/// Moves on the same storage are renamed, like Files does: no data moves.
/// Otherwise, for every file: copy it while hashing (other storage) or hash and
/// clone it (same storage), read the copy back and compare. For moves, check the
/// source is unchanged (same size and date), rename it to a temporary name and
/// only then delete it.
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
        /// Current speed, for transfers over a network.
        var bytesPerSecond: Double?
        /// How many times each byte crosses the network: 2 if it's downloaded and then uploaded.
        var passes: Double = 1
        /// Something the user should know while the job keeps trying.
        var problem: String?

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

    /// Set once an instant rename was refused, so the rest is copied.
    private var renameFellBack = false
    /// Why a move is copying instead of renaming, shown on its receipt.
    private var copyReason: String?

    /// Asks about names that are taken. Without it, both are kept.
    var resolveNames: NameResolver?

    /// Test hooks (self-test only).
    var forceVerifiedCopy = false
    /// Self-test: treat every location as separate storage (no renames, streamed copies).
    var treatAsOtherStorage = false
    var hookAfterCopy: ((URL) throws -> Void)?
    var freeSpace: (URL) -> Int64? = FileService.freeSpace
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
        if job.homePath == nil { job.homePath = NSHomeDirectory() }
        if !job.planned {
            try plan()
            job.planned = true
            try TransferStore.save(job)
        }
        progress = Progress(filesTotal: job.fileCount, bytesTotal: job.totalBytes)
        progress.filesDone = job.items.filter { $0.kind != .directory && ($0.state == .done || $0.state == .failed) }.count
        progress.bytesDone = job.items.filter { $0.kind == .file && ($0.state == .done || $0.state == .failed) }
            .reduce(0) { $0 + $1.size }

        var index = 0
        while index < job.items.count {
            defer { index += 1 }
            let item = job.items[index]
            if item.state == .done || item.state == .failed { continue }
            if Task.isCancelled { try TransferStore.save(job); throw CancellationError() }

            progress.current = URL(fileURLWithPath: item.source).lastPathComponent
            progress.currentSize = item.kind == .file ? item.size : 0
            progress.currentFraction = 0
            phase = 0
            phases = phaseCount(for: item)
            report(force: true)
            do {
                switch item.kind {
                case .directory: try runDirectory(index)
                case .rename:
                    if try !runRename(index) {
                            renameFellBack = true
                        // iOS refused the instant move: copy and verify it instead.
                        expandRename(at: index)
                        index -= 1
                        continue
                    }
                case .file: try runFile(index)
                }
            } catch is CancellationError {
                try? TransferStore.save(job)
                throw CancellationError()
            } catch {
                job.items[index].state = .failed
                job.items[index].note = error.localizedDescription
                Self.removeReplacement(job.items[index])
                Logger.transfers.error("\(item.kind.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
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

    /// Same storage: hash, clone, read back. Other storage: copy while hashing,
    /// read back. Old journals' moves also re-hash the source twice.
    private func phaseCount(for item: TransferItem) -> Int {
        guard item.kind == .file else { return 1 }
        let target = URL(fileURLWithPath: item.destination).deletingLastPathComponent()
        var count = copiesOnSameVolume(URL(fileURLWithPath: item.source), target) ? 3 : 2
        if job.isMove && item.state != .pending && item.modifiedTime == nil { count += 2 }
        return count
    }

    private func copiesOnSameVolume(_ source: URL, _ targetFolder: URL) -> Bool {
        !forceVerifiedCopy && !treatAsOtherStorage && FileService.sameVolume(source, targetFolder)
    }

    /// Replaces a rename iOS refused with the verified copy steps for it.
    private func expandRename(at index: Int) {
        let source = URL(fileURLWithPath: job.items[index].source)
        let target = URL(fileURLWithPath: job.items[index].destination)
        let details = FileDetails(of: source)
        let isDirectory = details.isDirectory
        var replacement: [TransferItem]
        if isDirectory {
            replacement = [TransferItem(kind: .directory, source: source.path, destination: target.path)]
            replacement += planTree(source, into: target)
        } else {
            let size = details.size ?? 0
            replacement = [TransferItem(kind: .file, source: source.path, destination: target.path, size: size,
                                        replaces: job.items[index].replaces)]
        }
        job.items.replaceSubrange(index...index, with: replacement)
        progress.filesTotal = job.fileCount
        progress.bytesTotal = job.totalBytes
        try? TransferStore.save(job)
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
        let choices = try chooseNames(in: destinationFolder)
        job.sources.removeAll { choices[$0] == .skip }
        guard !job.sources.isEmpty else { throw StoppedByUser() }
        var reserved = Set<String>()
        var items: [TransferItem] = []

        for path in job.sources {
            let source = URL(fileURLWithPath: path)
            guard fm.fileExists(atPath: source.path) else {
                items.append(TransferItem(kind: .file, source: path, destination: "", state: .failed,
                                          note: TransferError.missingSource.localizedDescription))
                continue
            }
            if FileDetails(of: source).isDirectory, isInside(destinationFolder, source) {
                throw FileServiceError.intoItself
            }
            items += try plan(source, in: destinationFolder, replacing: choices[path] == .replace, reserved: &reserved)
        }
        job.items = items
    }

    /// Asks about sources whose names are taken in the destination.
    private func chooseNames(in folder: URL) throws -> [String: NameChoice] {
        guard let resolveNames, job.operation != .duplicate else { return [:] }
        let conflicts = job.sources.compactMap { path -> NameConflict? in
            let source = URL(fileURLWithPath: path)
            let target = folder.appendingPathComponent(source.lastPathComponent)
            guard fm.fileExists(atPath: source.path), fm.fileExists(atPath: target.path), !touchesSources(target) else { return nil }
            let old = FileDetails(current: target)
            let new = FileDetails(current: source)
            return NameConflict(source: path, name: source.lastPathComponent, kind: NameConflict.kind(new: source, old: target),
                                oldSize: old.size, oldDate: old.modified, newSize: new.size, newDate: new.modified)
        }
        guard !conflicts.isEmpty else { return [:] }
        guard let choices = resolveNames(conflicts) else { throw StoppedByUser() }
        return choices
    }

    /// Whether replacing `target` would touch what's being copied, like when
    /// copying a file into the folder it's already in.
    private func touchesSources(_ target: URL) -> Bool {
        job.sources.contains { path in
            let source = URL(fileURLWithPath: path)
            return isInside(source, target) || isInside(target, source)
        }
    }

    /// The steps for one item and everything in it. With `replacing`, a file
    /// takes the place of one with the same name and a folder is merged.
    private func plan(_ source: URL, in folder: URL, replacing: Bool, reserved: inout Set<String>) throws -> [TransferItem] {
        let details = FileDetails(of: source)
        let isDirectory = details.isDirectory
        let wanted = folder.appendingPathComponent(source.lastPathComponent, isDirectory: isDirectory)
        var replaces: Bool?
        if replacing, fm.fileExists(atPath: wanted.path), !reserved.contains(wanted.path), !touchesSources(wanted) {
            switch NameConflict.kind(new: source, old: wanted) {
            case .file: replaces = true
            case .folder:
                reserved.insert(wanted.path)
                var items = [TransferItem(kind: .directory, source: source.path, destination: wanted.path)]
                let children = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: FileDetails.keys)
                for child in children.sorted(by: { $0.path < $1.path }) where !FileService.isInternal(child.lastPathComponent) {
                    items += try plan(child, in: wanted, replacing: true, reserved: &reserved)
                }
                return items
            case .different: break
            }
        }
        let target = replaces == true ? wanted : FileService.uniqueURL(
            for: source.lastPathComponent, in: folder, isDirectory: isDirectory,
            suffix: job.operation == .duplicate ? "copy" : nil, reserved: reserved
        )
        reserved.insert(target.path)

        let sameLocation = job.sourceRoot == job.destinationRoot && !forceVerifiedCopy
        if job.isMove && (sameLocation || copiesOnSameVolume(source, folder)) {
            return [TransferItem(kind: .rename, source: source.path, destination: target.path, replaces: replaces)]
        }
        if isDirectory {
            return [TransferItem(kind: .directory, source: source.path, destination: target.path)] + planTree(source, into: target)
        }
        return [TransferItem(kind: .file, source: source.path, destination: target.path, size: details.size ?? 0, replaces: replaces)]
    }

    private func planTree(_ source: URL, into target: URL) -> [TransferItem] {
        let base = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents.count
        var items: [TransferItem] = []
        guard let enumerator = fm.enumerator(at: source, includingPropertiesForKeys: FileDetails.keys) else {
            return items
        }
        while let child = enumerator.nextObject() as? URL {
            if FileService.isInternal(child.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let components = child.resolvingSymlinksInPath().standardizedFileURL.pathComponents.dropFirst(base)
            let destination = components.reduce(target) { $0.appendingPathComponent($1) }
            let details = FileDetails(of: child)
            if details.isDirectory {
                items.append(TransferItem(kind: .directory, source: child.path, destination: destination.path))
            } else {
                items.append(TransferItem(kind: .file, source: child.path, destination: destination.path,
                                          size: details.size ?? 0))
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

    /// Returns false if iOS won't rename across these locations, so the caller
    /// copies instead. Within one location a failure is a real error.
    private func runRename(_ index: Int) throws -> Bool {
        let source = URL(fileURLWithPath: job.items[index].source)
        let target = URL(fileURLWithPath: job.items[index].destination)
        if !fm.fileExists(atPath: source.path), fm.fileExists(atPath: target.path) {
            job.items[index].state = .done   // finished before an interruption
            return true
        }
        let sameLocation = job.sourceRoot == job.destinationRoot
        let isReplacing = job.items[index].isReplacing
        do {
            if isReplacing {
                try RecentlyDeleted.replace(target, with: source, root: URL(fileURLWithPath: job.destinationRoot))
            } else {
                try FileService.coordinateMove(from: source, to: target)
            }
        } catch {
            guard !sameLocation, fm.fileExists(atPath: source.path), isReplacing || !fm.fileExists(atPath: target.path) else { throw error }
            copyReason = "iOS refused an instant move (\(FileService.errorSummary(error)))"
            Logger.transfers.error("Instant move refused: \(String(describing: error), privacy: .public)")
            return false
        }
        guard fm.fileExists(atPath: target.path) else { throw TransferError.verificationFailed }
        job.items[index].note = (sameLocation ? "Moved within the same location" : "Moved instantly on the same storage")
            + (isReplacing ? ". \(Self.replacedNote)" : "")
        job.items[index].state = .done
        return true
    }

    private func runFile(_ index: Int) throws {
        let source = URL(fileURLWithPath: job.items[index].source)
        let isReplacing = job.items[index].isReplacing
        let place = URL(fileURLWithPath: job.items[index].destination)
        // The old file stays where it is until the new one is complete.
        let target = isReplacing ? job.items[index].replacementURL : place

        // Put back a source left mid-removal by an interruption.
        if let quarantine = job.items[index].quarantine {
            let quarantined = URL(fileURLWithPath: quarantine)
            if fm.fileExists(atPath: quarantined.path), !fm.fileExists(atPath: source.path) {
                try FileService.coordinateMove(from: quarantined, to: source)
            }
            job.items[index].quarantine = nil
            try TransferStore.save(job)
        }

        // A move planned file by file (by an older build, or one resumed after
        // an update) can still be a plain rename when nothing is copied yet.
        let sameStorage = copiesOnSameVolume(source, target.deletingLastPathComponent())
        if job.isMove, !sameStorage, copyReason == nil, !forceVerifiedCopy, !treatAsOtherStorage {
            copyReason = FileService.storageDifference(source, target.deletingLastPathComponent())
        }
        if job.items[index].state == .pending, job.isMove, !isReplacing, !renameFellBack, sameStorage,
           fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) {
            removeStalePartials(for: target)
            do {
                try FileService.coordinateMove(from: source, to: target)
                guard fm.fileExists(atPath: target.path) else { throw TransferError.verificationFailed }
                job.items[index].note = "Moved instantly on the same storage"
                job.items[index].state = .done
                return
            } catch {
                guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { throw error }
                renameFellBack = true   // copy this and the rest instead
                copyReason = "iOS refused an instant move (\(FileService.errorSummary(error)))"
                Logger.transfers.error("Instant move refused: \(String(describing: error), privacy: .public)")
            }
        }

        if job.items[index].state == .pending {
            guard fm.fileExists(atPath: source.path) else { throw TransferError.missingSource }
            job.items[index].modifiedTime = modificationDate(of: source)?.timeIntervalSinceReferenceDate
            removeStalePartials(for: target)

            let original: FileHasher.Digest
            if fm.fileExists(atPath: target.path) {
                // Left by an interrupted run. Keep it if it's already identical.
                original = try hash(source)
                let existing = try? FileHasher.coordinatedSHA256(of: target)
                if existing != original, isReplacing {
                    try fm.removeItem(at: target)
                    try copy(source, to: target, size: original.size)
                } else if existing != original {
                    try RecentlyDeleted.trash(target, root: URL(fileURLWithPath: job.destinationRoot))
                    job.items[index].note = "Replaced an incomplete copy from an interrupted run (kept in Recently Deleted)"
                    try copy(source, to: target, size: original.size)
                }
            } else if copiesOnSameVolume(source, target.deletingLastPathComponent()) {
                // Same storage: cloning is near-instant, so hash first, then clone.
                original = try hash(source)
                try copy(source, to: target, size: original.size)
            } else {
                original = try streamCopy(source, to: target)
            }
            job.items[index].sha256 = original.hash
            job.items[index].size = original.size
            progress.currentSize = original.size

            let readBack = try hash(target)
            guard readBack == original else {
                if isReplacing { throw TransferError.replacementFailed }
                _ = try? RecentlyDeleted.trash(target, root: URL(fileURLWithPath: job.destinationRoot))
                throw TransferError.verificationFailed
            }
            job.items[index].state = .verified
            if job.isMove, job.items[index].note == nil, let copyReason {
                job.items[index].note = "Copied and verified, not moved instantly: \(copyReason)"
            }
            try TransferStore.save(job)
            try hookAfterVerify?(job.items[index])
        }

        if isReplacing { try putInPlace(index, target, at: place) }
        if job.isMove {
            try removeVerifiedSource(index, source: source, target: place)
        }
        job.items[index].state = .done
    }

    private static let replacedNote = "The file it replaced is in Recently Deleted"

    /// Swaps a verified copy in for the file it replaces.
    private func putInPlace(_ index: Int, _ copy: URL, at place: URL) throws {
        if fm.fileExists(atPath: copy.path) {
            try RecentlyDeleted.replace(place, with: copy, root: URL(fileURLWithPath: job.destinationRoot))
        } else {
            // Swapped just before an interruption, or the copy is gone.
            guard fm.fileExists(atPath: place.path),
                  try FileHasher.coordinatedSHA256(of: place).hash == job.items[index].sha256 else { throw TransferError.replacementFailed }
        }
        job.items[index].note = [job.items[index].note, Self.replacedNote].compactMap { $0 }.joined(separator: ". ")
    }

    /// Removes an unfinished replacement. The original is still in its place:
    /// a move only removes it after the swap.
    static func removeReplacement(_ item: TransferItem) {
        guard item.isReplacing, item.kind == .file, item.state != .done, !item.destination.isEmpty else { return }
        try? FileManager.default.removeItem(at: item.replacementURL)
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

    /// Copy to other storage, hashing in the same read.
    private func streamCopy(_ source: URL, to target: URL) throws -> FileHasher.Digest {
        let size = max(progress.currentSize, 1)
        try checkSpace(for: progress.currentSize, at: target.deletingLastPathComponent())
        progress.verb = "Copying"
        defer { progress.verb = "Verifying"; phase += 1; advance(phaseFraction: 0) }
        let digest = try FileHasher.coordinatedCopy(from: source, to: target) { [self] bytes in
            advance(phaseFraction: Double(bytes) / Double(size))
        }
        if let modified = modificationDate(of: source) {
            try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
        }
        try hookAfterCopy?(target)
        return digest
    }

    private func modificationDate(of url: URL) -> Date? {
        FileDetails(current: url).modified
    }

    /// Half-written copies left by a quit app, for this file only.
    private func removeStalePartials(for target: URL) {
        let folder = target.deletingLastPathComponent()
        let suffix = "-" + target.lastPathComponent
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(".bf-copying-") && name.hasSuffix(suffix) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The source still looks exactly as it did when it was copied.
    private func sourceUnchanged(_ source: URL, index: Int, expected: String) throws -> Bool {
        if let recorded = job.items[index].modifiedTime {
            let details = FileDetails(current: source)
            guard let now = details.modified, let size = details.size else { return false }
            return size == job.items[index].size
                && abs(now.timeIntervalSinceReferenceDate - recorded) < 0.000_001
        }
        // Journal from an older build: no date was recorded, so hash it.
        return try hash(source).hash == expected
    }

    private func removeVerifiedSource(_ index: Int, source: URL, target: URL) throws {
        guard let expected = job.items[index].sha256 else { throw TransferError.verificationFailed }
        guard fm.fileExists(atPath: source.path) else {
            // Removed before an interruption; confirm the copy is still good.
            guard try FileHasher.coordinatedSHA256(of: target).hash == expected else { throw TransferError.verificationFailed }
            return
        }
        guard try sourceUnchanged(source, index: index, expected: expected) else { throw TransferError.sourceChanged }

        let quarantine = source.deletingLastPathComponent()
            .appendingPathComponent(".bf-removing-\(UUID().uuidString.prefix(8))-\(source.lastPathComponent)")
        job.items[index].quarantine = quarantine.path
        try TransferStore.save(job)
        try FileService.coordinateMove(from: source, to: quarantine)
        do {
            if job.items[index].modifiedTime == nil {
                guard try hash(quarantine).hash == expected else { throw TransferError.sourceChanged }
            }
            try FileService.coordinateRemove(quarantine)
        } catch {
            _ = try? FileService.coordinateMove(from: quarantine, to: source)
            job.items[index].quarantine = nil
            throw error
        }
        job.items[index].quarantine = nil
    }

    private func checkSpace(for size: Int64, at folder: URL) throws {
        // There's only ever one new copy: the hidden partial file becomes the real one.
        guard size > 0, let available = freeSpace(folder), available < size + FileService.spareSpace else { return }
        throw TransferError.notEnoughSpace(needed: size + FileService.spareSpace, available: available)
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
