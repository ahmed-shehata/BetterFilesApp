import Foundation

/// The connection dropped and couldn't be restored. The job is kept for resuming.
struct ConnectionDropped: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// The server renamed the old file but then refused everything else.
private struct ReplaceRefused: LocalizedError {
    let oldName: String
    let reason: String
    var errorDescription: String? { "\(reason) The old file is still on the server, now called “\(oldName)”." }
}

/// Copies files to or from a saved server as a queued, resumable job.
///
/// Downloads go to a hidden file and get their real name only once complete.
/// Servers don't offer checksums, so each copy is checked by size. If the connection
/// drops, it reconnects and continues from where the file stopped.
final class RemoteEngine: JobRunner, @unchecked Sendable {
    private(set) var job: TransferJob
    private let onProgress: (TransferEngine.Progress) -> Void
    private let makeClient: () -> RemoteClient?
    private let fm = FileManager.default

    // Cancelling can arrive on any thread.
    private let lock = NSLock()
    private var client: RemoteClient?
    private var aborted = false

    private var progress = TransferEngine.Progress()
    private var lastReport = Date.distantPast
    private var samples: [(time: Date, bytes: Int64)] = []
    private var moved: Int64 = 0

    /// Files can be unreadable while the device is locked. Set by the app.
    var isDeviceLocked: () -> Bool = { false }

    /// Off screen, nobody can tap Resume, so it keeps trying for longer. Set by the app.
    var isInBackground: () -> Bool = { false }
    /// How long to keep trying off screen without moving any data.
    var backgroundPatience: TimeInterval = 15 * 60
    /// Notes for the transfer log.
    var log: (String) -> Void = { _ in }

    /// Asks about names that are taken. Without it, both are kept.
    var resolveNames: NameResolver?
    /// Kept so a dropped connection while planning doesn't ask again.
    private var choices: [String: NameChoice]?

    /// Off for temporary downloads: no resuming after a relaunch and no receipt.
    var keepsRecord = true

    private func save() throws {
        if keepsRecord { try TransferStore.save(job) }
    }

    /// Self-test: seconds to wait before reconnecting.
    var retryDelay: TimeInterval = 2

    init(job: TransferJob, makeClient: (() -> RemoteClient?)? = nil,
         onProgress: @escaping (TransferEngine.Progress) -> Void = { _ in }) {
        self.job = job
        self.onProgress = onProgress
        let id = job.serverID
        self.makeClient = makeClient ?? { RemoteServerStore.client(for: id) }
    }

    func abort() {
        lock.withLock {
            aborted = true
            client?.abort()
        }
    }

    func run() throws -> TransferJob {
        defer { lock.withLock { client }?.disconnect() }
        if job.homePath == nil { job.homePath = NSHomeDirectory() }
        if !job.planned {
            progress.verb = "Looking in"
            progress.current = job.operation == .download ? RemotePath.name(job.sources.first ?? "") : (job.destinationName ?? "")
            report(force: true)
            do {
                try retrying { _ in
                    self.job.items = []
                    try self.job.operation == .download ? self.planDownload() : self.planUpload()
                }
            } catch let dropped as ConnectionDropped {
                job.items = []
                throw dropped
            }
            job.planned = true
            try save()
        }

        progress = TransferEngine.Progress(filesTotal: job.fileCount, bytesTotal: job.totalBytes)
        progress.verb = job.operation == .download ? "Downloading" : "Uploading"
        for item in job.items where item.kind != .directory && (item.state == .done || item.state == .failed) {
            progress.filesDone += 1
            progress.bytesDone += item.size
        }
        if job.operation == .download { try checkSpace() }
        report(force: true)

        // "Verified" is an upload that arrived but hasn't replaced the old file yet.
        for index in job.items.indices where job.items[index].state == .pending || job.items[index].state == .verified {
            let item = job.items[index]
            if item.kind != .directory {
                progress.current = RemotePath.name(item.destination)
                progress.currentSize = item.size
                progress.currentFraction = 0
                report(force: true)
            }
            do {
                try retrying { client in
                    switch (self.job.operation, item.kind) {
                    case (.download, .directory):
                        try self.fm.createDirectory(atPath: item.destination, withIntermediateDirectories: true)
                    case (.download, _): try self.download(index, client)
                    case (_, .directory): try self.makeRemoteFolder(item.destination, client)
                    default:
                        if self.job.items[index].state == .pending { try self.upload(index, client) }
                        if item.isReplacing {
                            self.job.items[index].state = .verified
                            try self.save()
                            try self.putInPlace(index, client)
                        }
                    }
                }
                job.items[index].state = .done
            } catch let dropped as ConnectionDropped {
                // The server is gone. Keep the job so it can be resumed, rather
                // than failing every remaining file one by one.
                try? save()
                throw dropped
            } catch where Self.isPermissionError(error) && isDeviceLocked() {
                // Locked files open again after unlocking, so this isn't a failure.
                try? save()
                throw ConnectionDropped(reason: "The device was locked, so iOS closed the file.")
            } catch is CancellationError {
                try? save()
                throw CancellationError()
            } catch {
                if job.operation == .upload, item.isReplacing, item.kind == .file {
                    // The old file is still there, so the new one isn't needed.
                    try? lock.withLock { client }?.deleteFile(Self.replacementPath(for: item))
                }
                job.items[index].state = .failed
                job.items[index].note = error.localizedDescription
                Self.removePartial(job.items[index], of: job)
            }
            try save()
            if item.kind != .directory {
                progress.filesDone += 1
                progress.bytesDone += item.size
            }
            progress.currentSize = 0
            progress.currentFraction = 0
        }

        progress.current = ""
        progress.bytesPerSecond = nil
        report(force: true)
        job.finishedAt = Date()
        if keepsRecord { try TransferStore.finish(job) }
        return job
    }

    /// Runs `body` with a live connection, reconnecting if it drops. Gives up
    /// after five tries in a row that didn't move any data.
    private func retrying(_ body: (RemoteClient) throws -> Void) throws {
        var failures = 0
        var drops = 0
        var refusals = 0
        var waits = 0
        var lastMoved = Date()
        while true {
            let before = moved
            do {
                let client = try connected()
                if progress.problem != nil {
                    progress.problem = nil
                    report(force: true)
                }
                try body(client)
                return
            } catch let error as RemoteError where error.isConnectionLoss || (error.isLoginFailure && (drops > 0 || moved > 0)) {
                // A login refused after a drop usually means the server still
                // counts the old connection. It clears up by itself.
                //
                // Stopping also breaks the connection; that isn't a drop.
                try checkAborted()
                let old = lock.withLock { client }
                log("Connection lost: \(error.kind)\((old as? FTPClient)?.lastErrno.map { ", errno \($0)" } ?? ""), \(moved - before) bytes since the last one")
                old?.disconnect()
                if moved > before { lastMoved = Date() }
                if isInBackground(), Date().timeIntervalSince(lastMoved) < backgroundPatience, moved == before || drops < 20 {
                    // Wi-Fi can rest for a while when the screen goes off. These
                    // tries don't count, so it gets the usual ones once it's back.
                    if moved > before { drops += 1 }
                    drops = max(drops, 1)
                    waits = moved > before ? 1 : waits + 1
                    failures = 0
                    try pause("Waiting for the connection…", for: min(retryDelay * Double(waits), 10))
                    continue
                }
                drops += 1
                waits = 0
                failures = moved > before ? 1 : failures + 1
                // Nothing copied yet and it can't be reached: say so now.
                // The total is capped too, for servers that can't resume and
                // would send the same file from the start forever.
                if failures >= 5 || drops >= 20 || (!job.planned && failures >= 2) {
                    throw ConnectionDropped(reason: error.localizedDescription)
                }
                try pause("Connection dropped. Reconnecting…", for: retryDelay * Double(failures))
            } catch let error as RemoteError where error.isTemporaryRefusal || (error.isRefusal && drops > 0 && refusals < 3) {
                // Busy, or the file is still held by the connection that dropped.
                refusals += 1
                if refusals > 5 { throw error }
                try pause("The server is busy. Trying again…", for: retryDelay * Double(refusals))
            }
        }
    }

    private func pause(_ problem: String, for seconds: TimeInterval) throws {
        progress.bytesPerSecond = nil
        progress.problem = problem
        samples = []
        report(force: true)
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try checkAborted()
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        var next: NSError? = error as NSError
        while let error = next {
            switch (error.domain, error.code) {
            case (NSPOSIXErrorDomain, Int(EPERM)), (NSPOSIXErrorDomain, Int(EACCES)),
                 (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSCocoaErrorDomain, NSFileWriteNoPermissionError): return true
            default: next = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return false
    }

    private func connected() throws -> RemoteClient {
        try checkAborted()
        if let client = lock.withLock({ client }) {
            try client.ensureConnected()
            return client
        }
        guard let fresh = makeClient() else { throw RemoteError.serverRemoved }
        try lock.withLock {
            if aborted { throw CancellationError() }
            client = fresh
        }
        try fresh.connect()
        return fresh
    }

    private func checkAborted() throws {
        if lock.withLock({ aborted }) || Task.isCancelled { throw CancellationError() }
    }

    // MARK: - Planning

    /// Asks about taken names once, then drops what the user wants to skip.
    private func choose(_ conflicts: [NameConflict]) throws {
        if choices == nil, let resolveNames, !conflicts.isEmpty {
            guard let answers = resolveNames(conflicts) else { throw StoppedByUser() }
            choices = answers
        }
        job.sources.removeAll { choices?[$0] == .skip }
        if job.sources.isEmpty { throw StoppedByUser() }
    }

    private func planDownload() throws {
        let client = try connected()
        let folder = URL(fileURLWithPath: job.destinationFolder, isDirectory: true)
        var reserved = Set<String>()
        var listings: [String: [RemoteEntry]] = [:]

        func kind(_ entry: RemoteEntry, _ old: URL) -> NameConflict.Kind {
            guard FileDetails(current: old).isDirectory == entry.isDirectory, !NameConflict.isLink(old) else { return .different }
            guard entry.isDirectory else { return .file }
            return NameConflict.isPackage(old) ? .different : .folder
        }

        /// With `replacing`, a file takes the place of one with the same name
        /// and a folder is merged.
        func add(_ path: String, _ entry: RemoteEntry, in folder: URL, replacing: Bool, depth: Int) throws {
            try checkAborted()
            guard depth < RemotePath.maxDepth else { throw RemoteError.tooDeep }
            let name = Self.localName(entry.name)
            let wanted = folder.appendingPathComponent(name, isDirectory: entry.isDirectory)
            let old = replacing && !reserved.contains(wanted.path) && fm.fileExists(atPath: wanted.path) ? kind(entry, wanted) : nil
            let target = old == .file || old == .folder ? wanted
                : FileService.uniqueURL(for: name, in: folder, isDirectory: entry.isDirectory, reserved: reserved)
            reserved.insert(target.path)
            guard entry.isDirectory else {
                job.items.append(TransferItem(kind: .file, source: path, destination: target.path, size: entry.size ?? 0,
                                              modifiedTime: entry.modified?.timeIntervalSinceReferenceDate,
                                              replaces: old == .file ? true : nil))
                return
            }
            job.items.append(TransferItem(kind: .directory, source: path, destination: target.path))
            for child in try client.list(path, findLinks: true) {
                // A link to a folder could lead back here, so only follow ones picked by hand.
                if child.isLink, child.isDirectory { continue }
                try add(RemotePath.join(path, child.name), child, in: target, replacing: old == .folder, depth: depth + 1)
            }
        }

        var found: [String: RemoteEntry] = [:]
        var conflicts: [NameConflict] = []
        for path in job.sources {
            let parent = RemotePath.parent(path)
            let siblings = try listings[parent] ?? client.list(parent)
            listings[parent] = siblings
            guard let entry = siblings.first(where: { $0.name == RemotePath.name(path) }) else { continue }
            found[path] = entry
            let place = folder.appendingPathComponent(Self.localName(entry.name))
            if fm.fileExists(atPath: place.path) {
                let old = FileDetails(current: place)
                conflicts.append(NameConflict(source: path, name: place.lastPathComponent, kind: kind(entry, place),
                                              oldSize: old.size, oldDate: old.modified, newSize: entry.size, newDate: entry.modified))
            }
        }
        try choose(conflicts)

        for path in job.sources {
            guard let entry = found[path] else {
                job.items.append(TransferItem(kind: .file, source: path, destination: "", state: .failed,
                                              note: TransferError.missingSource.localizedDescription))
                continue
            }
            try add(path, entry, in: folder, replacing: choices?[path] == .replace, depth: 0)
        }
    }

    /// Names that are fine on a server but mean something else here.
    private static func localName(_ name: String) -> String {
        FileService.isInternal(name) ? "_" + name : name.replacingOccurrences(of: ":", with: "-")
    }

    /// The names in a server folder. Ignores case, because many servers do.
    private struct RemoteNames {
        private var entries: [String: RemoteEntry] = [:]
        private(set) var taken: Set<String> = []

        init(_ list: [RemoteEntry]) {
            for entry in list { entries[entry.name.lowercased()] = entry }
            // An exact match wins over one that only differs in case.
            exact = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            taken = Set(entries.keys)
        }

        private var exact: [String: RemoteEntry]

        func old(_ name: String) -> RemoteEntry? { exact[name] ?? entries[name.lowercased()] }

        /// Each old item can be replaced or merged only once.
        mutating func claim(_ entry: RemoteEntry) {
            exact[entry.name] = nil
            entries[entry.name.lowercased()] = nil
        }

        mutating func reserve(_ name: String) { taken.insert(name.lowercased()) }
    }

    private func planUpload() throws {
        let client = try connected()
        // Links are looked up too: replacing one could change a file elsewhere.
        let names = RemoteNames(try client.list(job.destinationFolder, findLinks: true))

        func isFolder(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }

        func kind(_ url: URL, _ old: RemoteEntry) -> NameConflict.Kind {
            guard isFolder(url) == old.isDirectory, !old.isLink else { return .different }
            guard old.isDirectory else { return .file }
            return NameConflict.isPackage(url) ? .different : .folder
        }

        /// With `replacing`, a file takes the place of one with the same name
        /// and a folder is merged. `names` is what's in `folder` on the server,
        /// or nil if the folder is new.
        func add(_ url: URL, in folder: String, names: inout RemoteNames?, replacing: Bool, depth: Int) throws {
            try checkAborted()
            guard depth < RemotePath.maxDepth else { throw RemoteError.tooDeep }
            let isDirectory = isFolder(url)
            var name = url.lastPathComponent
            var old: NameConflict.Kind?
            if replacing, let entry = names?.old(name), kind(url, entry) != .different {
                old = kind(url, entry)
                name = entry.name
                names?.claim(entry)
            } else if let taken = names?.taken {
                name = Self.freeName(name, isDirectory: isDirectory, taken: taken)
            }
            names?.reserve(name)
            let path = RemotePath.join(folder, name)
            guard isDirectory else {
                let details = FileDetails(of: url)
                job.items.append(TransferItem(kind: .file, source: url.path, destination: path, size: details.size ?? 0,
                                              modifiedTime: details.modified?.timeIntervalSinceReferenceDate,
                                              replaces: old == .file ? true : nil))
                return
            }
            job.items.append(TransferItem(kind: .directory, source: url.path, destination: path))
            var inside = old == .folder ? RemoteNames(try client.list(path, findLinks: true)) : nil
            for child in try FileService.list(url).sorted(by: { $0.name < $1.name }) {
                if NameConflict.isLink(child.url) { continue }
                try add(child.url, in: path, names: &inside, replacing: old == .folder, depth: depth + 1)
            }
        }

        try choose(job.sources.compactMap { source in
            let url = URL(fileURLWithPath: source)
            guard fm.fileExists(atPath: source), let old = names.old(url.lastPathComponent) else { return nil }
            let new = FileDetails(current: url)
            return NameConflict(source: source, name: url.lastPathComponent, kind: kind(url, old),
                                oldSize: old.isDirectory ? nil : old.size, oldDate: old.modified, newSize: new.size, newDate: new.modified)
        })

        var top: RemoteNames? = names
        for source in job.sources {
            try add(URL(fileURLWithPath: source), in: job.destinationFolder, names: &top, replacing: choices?[source] == .replace, depth: 0)
        }
    }

    /// Never overwrite: "name 2.ext" if the server already has "name.ext".
    /// Ignores case, because many servers do.
    static func freeName(_ name: String, isDirectory: Bool, taken: Set<String>) -> String {
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var candidate = name
        var number = 2
        while taken.contains(candidate.lowercased()) {
            candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            number += 1
        }
        return candidate
    }

    private func checkSpace() throws {
        let needed = job.items.filter { $0.kind == .file && $0.state == .pending }.reduce(Int64(0)) { total, item in
            let have = (try? fm.attributesOfItem(atPath: Self.partial(for: item).path)[.size] as? Int64) ?? 0
            return total + max(0, item.size - have)
        }
        let folder = URL(fileURLWithPath: job.destinationFolder, isDirectory: true)
        guard needed > 0, let available = FileService.freeSpace(at: folder), available < needed + FileService.spareSpace else { return }
        throw TransferError.notEnoughSpace(needed: needed + FileService.spareSpace, available: available)
    }

    // MARK: - Download

    private static func partial(for item: TransferItem) -> URL {
        URL(fileURLWithPath: item.destination).deletingLastPathComponent().appendingPathComponent(".bf-ftp-\(item.id.uuidString)")
    }

    /// Removes a half-finished download that won't be resumed.
    static func removePartial(_ item: TransferItem, of job: TransferJob) {
        guard job.operation == .download, item.kind == .file, !item.destination.isEmpty else { return }
        try? FileManager.default.removeItem(at: partial(for: item))
    }

    private func download(_ index: Int, _ client: RemoteClient) throws {
        let item = job.items[index]
        let target = URL(fileURLWithPath: item.destination)
        let partial = Self.partial(for: item)
        // Sizes in listings can be out of date (or missing), so ask again.
        let expected = try client.size(item.source) ?? (item.size > 0 ? item.size : nil)
        if let expected { setSize(expected, index) }

        if !fm.fileExists(atPath: partial.path) {
            guard fm.createFile(atPath: partial.path, contents: nil) else {
                throw errno == EPERM || errno == EACCES ? CocoaError(.fileWriteNoPermission) : CocoaError(.fileWriteUnknown)
            }
        }
        // Keep writing after the device locks, even in folders that default to stricter protection.
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: partial.path)
        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }
        var have = Int64(try file.seekToEnd())
        // Too long, or the file on the server is a different size than before: start over.
        if let expected, have > expected || (have > 0 && item.size > 0 && expected != item.size) { have = 0 }

        if expected == nil || have < expected! || have == 0 {
            try client.download(item.source, from: have) { begin in
                try file.truncate(atOffset: UInt64(begin))
                have = begin
            } chunk: { bytes in
                try file.write(contentsOf: bytes)
                have += Int64(bytes.count)
                advance(Int64(bytes.count), at: have, of: expected)
            }
        }
        try file.synchronize()
        if let expected, have != expected {
            // Ended early without an error: treat it as a drop and carry on from here.
            if have < expected { throw RemoteError.connectionLost }
            throw RemoteError.sizeMismatch(expected: expected, actual: have)
        }
        if expected == nil {
            setSize(have, index)
            job.items[index].note = "The server didn't give a size, so this copy couldn't be checked."
        }
        if let time = item.modifiedTime {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: time)], ofItemAtPath: partial.path)
        }
        if item.isReplacing {
            let existed = fm.fileExists(atPath: target.path)
            try RecentlyDeleted.replace(target, with: partial, root: URL(fileURLWithPath: job.destinationRoot))
            if existed {
                job.items[index].note = [job.items[index].note, "The file it replaced is in Recently Deleted"].compactMap { $0 }.joined(separator: " ")
            }
            return
        }
        let place = fm.fileExists(atPath: target.path)
            ? FileService.uniqueURL(for: target.lastPathComponent, in: target.deletingLastPathComponent(), isDirectory: false)
            : target
        try FileService.coordinateMove(from: partial, to: place)
        job.items[index].destination = place.path
    }

    // MARK: - Upload

    private func makeRemoteFolder(_ path: String, _ client: RemoteClient) throws {
        do {
            try client.makeFolder(path)
        } catch let refusal as RemoteError where refusal.isRefusal {
            // Fine if an interrupted run already made it.
            let made = try? client.list(RemotePath.parent(path)).contains { $0.name == RemotePath.name(path) && $0.isDirectory }
            guard made == true else { throw refusal }
        }
    }

    private func upload(_ index: Int, _ client: RemoteClient) throws {
        let source = URL(fileURLWithPath: job.items[index].source)
        var coordinationError: NSError?
        var bodyError: Error?
        // Reading through the coordinator downloads the file first if it's only in iCloud.
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            do { try send(url, index, client) } catch { bodyError = error }
        }
        if let error = bodyError ?? coordinationError { throw error }
    }

    private func send(_ url: URL, _ index: Int, _ client: RemoteClient) throws {
        guard fm.fileExists(atPath: url.path) else { throw TransferError.missingSource }
        let isReplacing = job.items[index].isReplacing
        var path = isReplacing ? Self.replacementPath(for: job.items[index]) : job.items[index].destination
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = Int64(try file.seekToEnd())
        let modified = FileDetails(current: url).modified

        // Something else may have taken this name since the job was planned.
        if !isReplacing, job.items[index].started != true, try client.size(path) != nil {
            let folder = RemotePath.parent(path)
            let taken = Set(try client.list(folder).map { $0.name.lowercased() })
            path = RemotePath.join(folder, Self.freeName(RemotePath.name(path), isDirectory: false, taken: taken))
            job.items[index].destination = path
        }

        // Continue only a copy this job started, of a file that hasn't changed since.
        var offset: Int64 = 0
        if job.items[index].started == true, job.items[index].size == size,
           job.items[index].modifiedTime == modified?.timeIntervalSinceReferenceDate,
           let remote = try remoteSize(path, client), remote <= size {
            offset = remote
        }
        setSize(size, index)
        job.items[index].modifiedTime = modified?.timeIntervalSinceReferenceDate
        job.items[index].started = true
        try save()

        if offset < size || size == 0 {
            try stream(file, path, from: offset, size: size, client)
        }
        var remote = try remoteSize(path, client)
        if let first = remote, first != size, offset > 0 {
            // The server says it can resume but didn't do it properly. Send it whole.
            try stream(file, path, from: 0, size: size, client)
            remote = try remoteSize(path, client)
        }
        if let remote {
            guard remote == size else { throw RemoteError.sizeMismatch(expected: size, actual: remote) }
        } else {
            job.items[index].note = "The server didn't give a size, so this copy couldn't be checked."
        }
        if let modified { try? client.setModified(path, modified) }
    }

    /// "photo (new 1a2b3c4d).jpg", next to the file it will replace. The name
    /// stays the same if the upload is resumed.
    private static func replacementPath(for item: TransferItem, _ word: String = "new") -> String {
        let name = RemotePath.name(item.destination) as NSString
        let mark = "(\(word) \(item.id.uuidString.prefix(8).lowercased()))"
        let ext = name.pathExtension
        return RemotePath.join(RemotePath.parent(item.destination),
                              ext.isEmpty ? "\(name) \(mark)" : "\(name.deletingPathExtension) \(mark).\(ext)")
    }

    /// Swaps a finished upload in for the file it replaces. The old file is
    /// renamed first and deleted last, so it can be put back if the server
    /// refuses. Looks at what's there, so it can continue after a drop.
    private func putInPlace(_ index: Int, _ client: RemoteClient) throws {
        let item = job.items[index]
        let place = item.destination
        let new = Self.replacementPath(for: item)
        let old = Self.replacementPath(for: item, "old")
        func names() throws -> Set<String> { Set(try client.list(RemotePath.parent(place)).map(\.name)) }
        func has(_ path: String, _ names: Set<String>) -> Bool { names.contains(RemotePath.name(path)) }

        var present = try names()
        if has(new, present) {
            if has(place, present) {
                // Left from a try that was put back.
                if has(old, present) { try client.deleteFile(old) }
                try client.rename(place, to: old)
            }
            do {
                try client.rename(new, to: place)
            } catch let error as RemoteError where !error.isConnectionLoss {
                do {
                    if has(place, present) || has(old, present) { try client.rename(old, to: place) }
                } catch let undo as RemoteError where !undo.isConnectionLoss {
                    throw ReplaceRefused(oldName: RemotePath.name(old), reason: error.localizedDescription)
                }
                throw error
            }
            present = try names()
        }
        guard has(place, present) else { throw TransferError.missingSource }
        if has(old, present) {
            do {
                try client.deleteFile(old)
            } catch let error as RemoteError where !error.isConnectionLoss {
                job.items[index].note = "The server wouldn't delete the old file. It's now called “\(RemotePath.name(old))”."
            }
        }
    }

    private func stream(_ file: FileHandle, _ path: String, from offset: Int64, size: Int64, _ client: RemoteClient) throws {
        var position = offset
        try client.upload(path, from: offset) { begin in
            try file.seek(toOffset: UInt64(begin))
            position = begin
        } next: { buffer in
            let count = read(file.fileDescriptor, buffer.baseAddress!, buffer.count)
            guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return count
        } sent: { count in
            position += Int64(count)
            self.advance(Int64(count), at: position, of: size)
        }
    }

    private func remoteSize(_ path: String, _ client: RemoteClient) throws -> Int64? {
        if let size = try client.size(path) { return size }
        return try client.list(RemotePath.parent(path)).first { $0.name == RemotePath.name(path) }?.size
    }

    // MARK: - Progress

    private func setSize(_ size: Int64, _ index: Int) {
        progress.bytesTotal += size - job.items[index].size
        progress.currentSize = size
        job.items[index].size = size
    }

    private func advance(_ count: Int64, at position: Int64, of size: Int64?) {
        moved += count
        if let size, size > 0 { progress.currentFraction = min(1, Double(position) / Double(size)) }
        report(force: false)
    }

    private func report(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.25 else { return }
        lastReport = now
        // Speed over the last few seconds.
        samples.append((now, moved))
        samples.removeAll { now.timeIntervalSince($0.time) > 4 }
        if let first = samples.first, now.timeIntervalSince(first.time) >= 0.5, moved > first.bytes {
            progress.bytesPerSecond = Double(moved - first.bytes) / now.timeIntervalSince(first.time)
        }
        onProgress(progress)
    }
}
