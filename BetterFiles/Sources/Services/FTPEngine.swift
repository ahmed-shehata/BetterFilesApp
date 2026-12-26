import Foundation

/// The connection dropped and couldn't be restored. The job is kept for resuming.
struct ConnectionDropped: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// Copies files to or from a saved FTP server as a queued, resumable job.
///
/// Downloads go to a hidden file and get their real name only once complete.
/// FTP has no checksums, so each copy is checked by size. If the connection
/// drops, it reconnects and continues from where the file stopped.
final class FTPEngine: JobRunner, @unchecked Sendable {
    private(set) var job: TransferJob
    private let onProgress: (TransferEngine.Progress) -> Void
    private let makeClient: () -> FTPClient?
    private let fm = FileManager.default

    // Cancelling can arrive on any thread.
    private let lock = NSLock()
    private var client: FTPClient?
    private var aborted = false

    private var progress = TransferEngine.Progress()
    private var lastReport = Date.distantPast
    private var samples: [(time: Date, bytes: Int64)] = []
    private var moved: Int64 = 0

    /// Files can be unreadable while the device is locked. Set by the app.
    var isDeviceLocked: () -> Bool = { false }

    /// Off for temporary downloads: no resuming after a relaunch and no receipt.
    var keepsRecord = true

    private func save() throws {
        if keepsRecord { try TransferStore.save(job) }
    }

    /// Self-test: seconds to wait before reconnecting.
    var retryDelay: TimeInterval = 2

    init(job: TransferJob, makeClient: (() -> FTPClient?)? = nil,
         onProgress: @escaping (TransferEngine.Progress) -> Void = { _ in }) {
        self.job = job
        self.onProgress = onProgress
        let id = job.serverID
        self.makeClient = makeClient ?? { FTPServerStore.client(for: id) }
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
            progress.current = job.operation == .download ? FTPClient.name(job.sources.first ?? "") : (job.destinationName ?? "")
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

        for index in job.items.indices where job.items[index].state == .pending {
            let item = job.items[index]
            if item.kind != .directory {
                progress.current = FTPClient.name(item.destination)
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
                    default: try self.upload(index, client)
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
    private func retrying(_ body: (FTPClient) throws -> Void) throws {
        var failures = 0
        var drops = 0
        var refusals = 0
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
            } catch let error as FTPError where error.isConnectionLoss || (error.isLoginFailure && (drops > 0 || moved > 0)) {
                // A login refused after a drop usually means the server still
                // counts the old connection. It clears up by itself.
                //
                // Stopping also breaks the connection; that isn't a drop.
                try checkAborted()
                drops += 1
                lock.withLock { client }?.disconnect()
                failures = moved > before ? 1 : failures + 1
                // Nothing copied yet and it can't be reached: say so now.
                // The total is capped too, for servers that can't resume and
                // would send the same file from the start forever.
                if failures >= 5 || drops >= 20 || (!job.planned && failures >= 2) {
                    throw ConnectionDropped(reason: error.localizedDescription)
                }
                try pause("Connection dropped. Reconnecting…", for: retryDelay * Double(failures))
            } catch let error as FTPError where error.isTemporaryRefusal || (error.isRefusal && drops > 0 && refusals < 3) {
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

    private func connected() throws -> FTPClient {
        try checkAborted()
        if let client = lock.withLock({ client }) {
            try client.ensureConnected()
            return client
        }
        guard let fresh = makeClient() else { throw FTPError.serverRemoved }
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

    private func planDownload() throws {
        let client = try connected()
        let folder = URL(fileURLWithPath: job.destinationFolder, isDirectory: true)
        var reserved = Set<String>()
        var listings: [String: [FTPClient.Entry]] = [:]

        func add(_ path: String, _ entry: FTPClient.Entry, to target: URL, depth: Int) throws {
            try checkAborted()
            guard depth < FTPListing.maxDepth else { throw FTPError.tooDeep }
            reserved.insert(target.path)
            guard entry.isDirectory else {
                job.items.append(TransferItem(kind: .file, source: path, destination: target.path, size: entry.size ?? 0,
                                              modifiedTime: entry.modified?.timeIntervalSinceReferenceDate))
                return
            }
            job.items.append(TransferItem(kind: .directory, source: path, destination: target.path))
            for child in try client.list(path, findLinks: true) {
                // A link to a folder could lead back here, so only follow ones picked by hand.
                if child.isLink, child.isDirectory { continue }
                let place = FileService.uniqueURL(for: Self.localName(child.name), in: target, isDirectory: child.isDirectory, reserved: reserved)
                try add(FTPClient.join(path, child.name), child, to: place, depth: depth + 1)
            }
        }

        for path in job.sources {
            let parent = FTPClient.parent(path)
            let siblings = try listings[parent] ?? client.list(parent)
            listings[parent] = siblings
            guard let entry = siblings.first(where: { $0.name == FTPClient.name(path) }) else {
                job.items.append(TransferItem(kind: .file, source: path, destination: "", state: .failed,
                                              note: TransferError.missingSource.localizedDescription))
                continue
            }
            let place = FileService.uniqueURL(for: Self.localName(entry.name), in: folder, isDirectory: entry.isDirectory, reserved: reserved)
            try add(path, entry, to: place, depth: 0)
        }
    }

    /// Names that are fine on a server but mean something else here.
    private static func localName(_ name: String) -> String {
        FileService.isInternal(name) ? "_" + name : name.replacingOccurrences(of: ":", with: "-")
    }

    private func planUpload() throws {
        let client = try connected()
        var taken = Set(try client.list(job.destinationFolder).map { $0.name.lowercased() })

        func add(_ url: URL, to path: String, depth: Int) throws {
            try checkAborted()
            guard depth < FTPListing.maxDepth else { throw FTPError.tooDeep }
            var isDirectory: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            guard exists, isDirectory.boolValue else {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                job.items.append(TransferItem(kind: .file, source: url.path, destination: path, size: Int64(values?.fileSize ?? 0),
                                              modifiedTime: values?.contentModificationDate?.timeIntervalSinceReferenceDate))
                return
            }
            job.items.append(TransferItem(kind: .directory, source: url.path, destination: path))
            for child in try FileService.list(url).sorted(by: { $0.name < $1.name }) {
                if (try? child.url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
                try add(child.url, to: FTPClient.join(path, child.name), depth: depth + 1)
            }
        }

        for source in job.sources {
            let url = URL(fileURLWithPath: source)
            var isDirectory: ObjCBool = false
            fm.fileExists(atPath: source, isDirectory: &isDirectory)
            let name = Self.freeName(url.lastPathComponent, isDirectory: isDirectory.boolValue, taken: taken)
            taken.insert(name.lowercased())
            try add(url, to: FTPClient.join(job.destinationFolder, name), depth: 0)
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
        guard needed > 0,
              let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
              available > 0, available < needed + 32 * 1024 * 1024 else { return }
        throw TransferError.notEnoughSpace(needed: needed, available: available)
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

    private func download(_ index: Int, _ client: FTPClient) throws {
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
            if have < expected { throw FTPError.connectionLost }
            throw FTPError.sizeMismatch(expected: expected, actual: have)
        }
        if expected == nil {
            setSize(have, index)
            job.items[index].note = "The server didn't give a size, so this copy couldn't be checked."
        }
        if let time = item.modifiedTime {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: time)], ofItemAtPath: partial.path)
        }
        let place = fm.fileExists(atPath: target.path)
            ? FileService.uniqueURL(for: target.lastPathComponent, in: target.deletingLastPathComponent(), isDirectory: false)
            : target
        try FileService.coordinateMove(from: partial, to: place)
        job.items[index].destination = place.path
    }

    // MARK: - Upload

    private func makeRemoteFolder(_ path: String, _ client: FTPClient) throws {
        do {
            try client.makeFolder(path)
        } catch FTPError.refused(let code, let text) {
            // Fine if an interrupted run already made it.
            let made = try? client.list(FTPClient.parent(path)).contains { $0.name == FTPClient.name(path) && $0.isDirectory }
            guard made == true else { throw FTPError.refused(code, text) }
        }
    }

    private func upload(_ index: Int, _ client: FTPClient) throws {
        let source = URL(fileURLWithPath: job.items[index].source)
        var coordinationError: NSError?
        var bodyError: Error?
        // Reading through the coordinator downloads the file first if it's only in iCloud.
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            do { try send(url, index, client) } catch { bodyError = error }
        }
        if let error = bodyError ?? coordinationError { throw error }
    }

    private func send(_ url: URL, _ index: Int, _ client: FTPClient) throws {
        guard fm.fileExists(atPath: url.path) else { throw TransferError.missingSource }
        var path = job.items[index].destination
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = Int64(try file.seekToEnd())
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let modified = try? fresh.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

        // Something else may have taken this name since the job was planned.
        if job.items[index].started != true, try client.size(path) != nil {
            let folder = FTPClient.parent(path)
            let taken = Set(try client.list(folder).map { $0.name.lowercased() })
            path = FTPClient.join(folder, Self.freeName(FTPClient.name(path), isDirectory: false, taken: taken))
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
            guard remote == size else { throw FTPError.sizeMismatch(expected: size, actual: remote) }
        } else {
            job.items[index].note = "The server didn't give a size, so this copy couldn't be checked."
        }
        if let modified { try? client.setModified(path, modified) }
    }

    private func stream(_ file: FileHandle, _ path: String, from offset: Int64, size: Int64, _ client: FTPClient) throws {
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

    private func remoteSize(_ path: String, _ client: FTPClient) throws -> Int64? {
        if let size = try client.size(path) { return size }
        return try client.list(FTPClient.parent(path)).first { $0.name == FTPClient.name(path) }?.size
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
