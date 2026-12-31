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

/// The server won't rename this to where it should go, so it has to be copied.
private struct RenameRefused: Error {}

/// Copies files to, from or between saved servers as a queued, resumable job.
///
/// Between two servers, each file is stored on this device on the way if it
/// fits, and otherwise passes through memory. On one server, moves are renames where possible.
///
/// Moves delete an original only after checking, at that moment, that it's
/// unchanged and that the copy has its exact size. If a server can't tell, the
/// original stays.
///
/// Downloads go to a hidden file and get their real name only once complete.
/// Servers don't offer checksums, so each copy is checked by size. If the connection
/// drops, it reconnects and continues from where the file stopped.
final class RemoteEngine: JobRunner, @unchecked Sendable {
    private(set) var job: TransferJob
    private let onProgress: (TransferEngine.Progress) -> Void
    private let makeClient: () -> RemoteClient?
    private let makeSource: () -> RemoteClient?
    private let fm = FileManager.default

    // Cancelling can arrive on any thread.
    private let lock = NSLock()
    private var client: RemoteClient?
    /// For copies between servers, the one the files come from.
    private var source: RemoteClient?
    private var aborted = false

    private var progress = TransferEngine.Progress()
    private var lastReport = Date.distantPast
    private var samples: [(time: Date, bytes: Int64)] = []
    private var moved: Int64 = 0
    private var step: (start: Double, share: Double) = (0, 1)

    /// Files can be unreadable while the device is locked. Set by the app.
    var isDeviceLocked: () -> Bool = { false }

    /// Off screen, nobody can tap Resume, so it keeps trying for longer. Set by the app.
    var isInBackground: () -> Bool = { false }
    /// How long to keep trying off screen without moving any data.
    var backgroundPatience: TimeInterval = 15 * 60
    /// Notes for the transfer log.
    var log: (String) -> Void = { _ in }
    /// Whether to also note how fast everything goes, and why. Set by the app.
    var logsDetails: () -> Bool = { false }
    private var measure: Measure?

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

    init(job: TransferJob, makeClient: (() -> RemoteClient?)? = nil, makeSource: (() -> RemoteClient?)? = nil,
         onProgress: @escaping (TransferEngine.Progress) -> Void = { _ in }) {
        self.job = job
        self.onProgress = onProgress
        let id = job.serverID
        self.makeClient = makeClient ?? { RemoteServerStore.client(for: id) }
        let sourceID = job.sourceServerID
        self.makeSource = makeSource ?? { RemoteServerStore.client(for: sourceID) }
    }

    func abort() {
        lock.withLock {
            aborted = true
            client?.abort()
            source?.abort()
        }
    }

    func run() throws -> TransferJob {
        defer {
            lock.withLock { client }?.disconnect()
            lock.withLock { source }?.disconnect()
        }
        if job.homePath == nil { job.homePath = NSHomeDirectory() }
        if !job.planned {
            progress.verb = "Looking in"
            progress.current = job.operation == .upload ? (job.destinationName ?? "") : RemotePath.name(job.sources.first ?? "")
            report(force: true)
            do {
                try retrying { _ in
                    self.job.items = []
                    switch self.job.operation {
                    case .download: try self.planDownload()
                    case .relay: try self.planRelay()
                    default: try self.planUpload()
                    }
                }
            } catch let dropped as ConnectionDropped {
                job.items = []
                throw dropped
            }
            job.planned = true
            try save()
        }

        progress = TransferEngine.Progress(filesTotal: job.fileCount, bytesTotal: job.totalBytes)
        progress.verb = job.isMove ? "Moving" : job.operation == .download ? "Downloading" : job.operation == .upload ? "Uploading" : "Copying"
        for item in job.items where item.kind != .directory && (item.state == .done || item.state == .failed) {
            progress.filesDone += 1
            progress.bytesDone += item.size
        }
        if job.operation == .download { try checkSpace() }
        report(force: true)

        // "Verified" is a file that arrived, but hasn't replaced the old one or
        // had its original deleted yet.
        var next = 0
        while next < job.items.count {
            let index = next
            next += 1
            guard job.items[index].state == .pending || job.items[index].state == .verified else { continue }
            let item = job.items[index]
            let began = Date()
            if item.kind != .directory {
                progress.current = RemotePath.name(item.destination)
                progress.currentSize = item.size
                progress.currentFraction = fractionHere(item)
                report(force: true)
            }
            do {
                try retrying { client in
                    switch (self.job.operation, item.kind) {
                    case (_, .rename): try self.renameOnServer(index, client)
                    case (.download, .directory):
                        try self.fm.createDirectory(atPath: item.destination, withIntermediateDirectories: true)
                    case (_, .directory): try self.makeRemoteFolder(item.destination, client)
                    default: try self.transfer(index, client)
                    }
                }
                job.items[index].state = .done
            } catch is RenameRefused {
                do {
                    try expand(index)
                    next = index
                } catch let error where !(error is ConnectionDropped || error is CancellationError) {
                    job.items[index].state = .failed
                    job.items[index].note = error.localizedDescription
                    progress.filesDone += 1
                }
                try save()
                continue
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
                if job.operation.isToServer, item.isReplacing, item.kind == .file {
                    // The old file is still there, so the new one isn't needed.
                    try? lock.withLock { client }?.deleteFile(Self.replacementPath(for: item))
                }
                job.items[index].state = .failed
                job.items[index].note = error.localizedDescription
                Self.removePartial(job.items[index], of: job)
            }
            try save()
            if item.kind != .directory {
                if logsDetails() { log("Item \(index + 1) of \(job.items.count) \(job.items[index].state == .done ? "done" : "failed"), \(Self.seconds(since: began)) in all") }
                progress.filesDone += 1
                progress.bytesDone += item.size
            }
            progress.currentSize = 0
            progress.currentFraction = 0
        }

        if job.isMove { try removeEmptySourceFolders() }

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
                let old = lock.withLock { [client, source] }
                let codes = old.compactMap { ($0 as? FTPClient)?.lastErrno }.map { ", errno \($0)" }.joined()
                log("Connection lost: \(error.kind)\(codes), \(moved - before) bytes since the last one")
                old.forEach { $0?.disconnect() }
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
            try timeConnecting("server", client) { try client.ensureConnected() }
            return client
        }
        guard let fresh = makeClient() else { throw RemoteError.serverRemoved }
        try lock.withLock {
            if aborted { throw CancellationError() }
            client = fresh
        }
        try timeConnecting("server", fresh) { try fresh.connect() }
        return fresh
    }

    private func connectedSource() throws -> RemoteClient {
        try checkAborted()
        if let source = lock.withLock({ source }) {
            try timeConnecting("source", source) { try source.ensureConnected() }
            return source
        }
        guard let fresh = makeSource() else { throw RemoteError.serverRemoved }
        try lock.withLock {
            if aborted { throw CancellationError() }
            source = fresh
        }
        try timeConnecting("source", fresh) { try fresh.connect() }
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
            let siblings = try listings[parent] ?? client.list(parent, findLinks: job.isMove)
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
            if job.isMove, entry.isLink, entry.isDirectory {
                job.items.append(Self.linkedFolder(path))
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
            if job.isMove, NameConflict.isLink(URL(fileURLWithPath: source)), isFolder(URL(fileURLWithPath: source)) {
                job.items.append(Self.linkedFolder(source))
                continue
            }
            try add(URL(fileURLWithPath: source), in: job.destinationFolder, names: &top, replacing: choices?[source] == .replace, depth: 0)
        }
    }

    /// Moving through a link would delete files that live somewhere else.
    private static func linkedFolder(_ path: String) -> TransferItem {
        TransferItem(kind: .file, source: path, destination: "", state: .failed,
                     note: "This is a link to a folder somewhere else, so it can't be moved. Copy it instead.")
    }

    private func planRelay() throws {
        let client = try connected()
        // On the same server one connection is enough for looking around.
        let isSameServer = job.sourceServerID == job.serverID
        let source = isSameServer ? client : try connectedSource()
        if isSameServer {
            for path in job.sources {
                if RemotePath.isSame(job.destinationFolder, orInside: path) {
                    throw RemoteError.failed("“\(RemotePath.name(path))” can't go inside itself.")
                }
                if job.isMove, RemotePath.isSame(RemotePath.parent(path), as: job.destinationFolder) {
                    throw RemoteError.failed("“\(RemotePath.name(path))” is already in this folder.")
                }
            }
        }

        func kind(_ entry: RemoteEntry, _ old: RemoteEntry) -> NameConflict.Kind {
            guard entry.isDirectory == old.isDirectory, !old.isLink else { return .different }
            return entry.isDirectory ? (entry.isLink ? .different : .folder) : .file
        }

        func add(_ path: String, _ entry: RemoteEntry, in folder: String, names: inout RemoteNames, replacing: Bool, depth: Int) throws {
            try checkAborted()
            guard depth < RemotePath.maxDepth else { throw RemoteError.tooDeep }
            var name = entry.name
            var old: NameConflict.Kind?
            if replacing, let there = names.old(name), kind(entry, there) != .different {
                old = kind(entry, there)
                name = there.name
                names.claim(there)
            } else {
                name = Self.freeName(name, isDirectory: entry.isDirectory, taken: names.taken)
            }
            names.reserve(name)
            let target = RemotePath.join(folder, name)
            let renames = isSameServer && job.isMove && client.canRename(path, to: target)
            if old != .folder {
                if renames {
                    job.items.append(TransferItem(kind: .rename, source: path, destination: target,
                                                  replaces: old == .file ? true : nil))
                } else {
                    job.items += try tree(path, entry, to: target, replacing: old == .file, source)
                }
                return
            }
            job.items.append(TransferItem(kind: .directory, source: path, destination: target))
            var inside = RemoteNames(try client.list(target, findLinks: true))
            for child in try source.list(path, findLinks: true) {
                if child.isLink, child.isDirectory, !renames { continue }
                try add(RemotePath.join(path, child.name), child, in: target, names: &inside, replacing: true, depth: depth + 1)
            }
        }

        var names = RemoteNames(try client.list(job.destinationFolder, findLinks: true))
        var listings: [String: [RemoteEntry]] = [:]
        var found: [String: RemoteEntry] = [:]
        var conflicts: [NameConflict] = []
        for path in job.sources {
            let parent = RemotePath.parent(path)
            let siblings = try listings[parent] ?? source.list(parent, findLinks: true)
            listings[parent] = siblings
            guard let entry = siblings.first(where: { $0.name == RemotePath.name(path) }) else { continue }
            found[path] = entry
            guard let old = names.old(entry.name) else { continue }
            conflicts.append(NameConflict(source: path, name: entry.name, kind: kind(entry, old), oldSize: old.size, oldDate: old.modified,
                                          newSize: entry.size, newDate: entry.modified))
        }
        try choose(conflicts)

        for path in job.sources {
            guard let entry = found[path] else {
                job.items.append(TransferItem(kind: .file, source: path, destination: "", state: .failed,
                                              note: TransferError.missingSource.localizedDescription))
                continue
            }
            try add(path, entry, in: job.destinationFolder, names: &names, replacing: choices?[path] == .replace, depth: 0)
        }
    }

    /// Everything to copy for one item on a server that gets a new place on
    /// another: itself, and what's inside if it's a folder.
    private func tree(_ path: String, _ entry: RemoteEntry, to target: String, replacing: Bool, _ source: RemoteClient,
                      depth: Int = 0) throws -> [TransferItem] {
        try checkAborted()
        guard depth < RemotePath.maxDepth else { throw RemoteError.tooDeep }
        guard entry.isDirectory else {
            return [TransferItem(kind: .file, source: path, destination: target, size: entry.size ?? 0,
                                 modifiedTime: entry.modified?.timeIntervalSinceReferenceDate, replaces: replacing ? true : nil)]
        }
        if job.isMove, entry.isLink { return [Self.linkedFolder(path)] }
        var items = [TransferItem(kind: .directory, source: path, destination: target)]
        for child in try source.list(path, findLinks: true) {
            // A link to a folder could lead back here, so only follow ones picked by hand.
            if child.isLink, child.isDirectory { continue }
            items += try tree(RemotePath.join(path, child.name), child, to: RemotePath.join(target, child.name),
                              replacing: false, source, depth: depth + 1)
        }
        return items
    }

    /// Swaps an item that can't be renamed for the copies that do the same.
    private func expand(_ index: Int) throws {
        let item = job.items[index]
        var items: [TransferItem] = []
        try retrying { client in
            guard let entry = try client.list(RemotePath.parent(item.source), findLinks: true)
                .first(where: { $0.name == RemotePath.name(item.source) }) else { throw TransferError.missingSource }
            items = try self.tree(item.source, entry, to: item.destination, replacing: item.isReplacing, client)
        }
        job.items.replaceSubrange(index...index, with: items)
        progress.filesTotal = job.fileCount
        progress.bytesTotal = job.totalBytes
        progress.filesDone += items.filter { $0.state == .failed }.count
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

    // MARK: - One file

    private func transfer(_ index: Int, _ client: RemoteClient) throws {
        if job.items[index].state == .pending {
            switch job.operation {
            case .download: try download(index, client)
            case .relay: try relay(index, client)
            default: try upload(index, client)
            }
        }
        let swaps = job.operation.isToServer && job.items[index].isReplacing
        guard swaps || job.isMove else { return }
        job.items[index].state = .verified
        try save()
        if swaps {
            if job.operation == .relay { try checkNotSameFile(index) }
            try putInPlace(index, client)
        }
        if job.isMove { try removeSource(index, client) }
    }

    private struct Found {
        var exists: Bool
        var size: Int64?
    }

    private func look(_ path: String, _ client: RemoteClient) throws -> Found {
        if let size = try client.size(path) { return Found(exists: true, size: size) }
        let entry = try client.list(RemotePath.parent(path)).first { $0.name == RemotePath.name(path) }
        return Found(exists: entry != nil, size: entry?.size)
    }

    /// Deletes the original of a file that has arrived. Checks both ends first,
    /// since time may have passed. Fine to repeat.
    private func removeSource(_ index: Int, _ client: RemoteClient) throws {
        let item = job.items[index]
        func kept(_ reason: String) -> RemoteError { .failed("It was copied, but the original was kept. \(reason)") }

        let original: Int64?
        let owner: RemoteClient?
        if job.operation == .upload {
            owner = nil
            guard fm.fileExists(atPath: item.source) else { return }
            let details = FileDetails(current: URL(fileURLWithPath: item.source))
            guard details.modified?.timeIntervalSinceReferenceDate == item.modifiedTime else { throw kept("It changed during the move.") }
            original = details.size
        } else {
            let remote = job.operation == .relay ? try connectedSource() : client
            owner = remote
            let found = try look(item.source, remote)
            guard found.exists else { return }
            original = found.size
        }
        let copy = job.operation == .download
            ? FileDetails(current: URL(fileURLWithPath: item.destination)).size
            : try look(item.destination, client).size
        guard let original, let copy else { throw kept("The server doesn't give file sizes, so the copy couldn't be checked.") }
        guard original == copy, copy == item.size else { throw kept("The copy is \(copy) bytes but the original is \(original).") }

        do {
            if let owner {
                try owner.deleteFile(item.source)
            } else {
                try FileService.coordinateRemove(URL(fileURLWithPath: item.source))
            }
        } catch let error as RemoteError where error.isRefusal && !error.isConnectionLoss && !error.isTemporaryRefusal {
            throw kept(error.localizedDescription)
        }
    }

    /// Deletes the folders a move has emptied, innermost first. A folder with
    /// anything left in it stays.
    private func removeEmptySourceFolders() throws {
        let folders = job.items.indices.filter { job.items[$0].kind == .directory && job.items[$0].state == .done }.reversed()
        guard !folders.isEmpty else { return }
        let failed = job.items.filter { $0.state == .failed }.map(\.source)
        for index in folders {
            let path = job.items[index].source
            var isGone = false
            if job.operation == .upload {
                // Only ever removes an empty folder.
                isGone = rmdir(path) == 0 || errno == ENOENT
            } else {
                try retrying { client in
                    let remote = self.job.operation == .relay ? try self.connectedSource() : client
                    do {
                        // Some servers would delete what's inside too, so look first.
                        guard try remote.list(path).isEmpty else { return }
                        try remote.deleteEmptyFolder(path)
                        isGone = true
                    } catch let error as RemoteError where error.isRefusal && !error.isConnectionLoss {
                        let siblings = try? remote.list(RemotePath.parent(path))
                        isGone = siblings.map { !$0.contains { $0.name == RemotePath.name(path) } } ?? false
                    }
                }
            }
            if !isGone, !failed.contains(where: { $0.hasPrefix(path + "/") }) {
                job.items[index].state = .failed
                job.items[index].note = "The files were moved, but the old folder was kept because it isn't empty or can't be deleted."
            }
        }
    }

    // MARK: - Moving on one server

    private func names(in folder: String, _ client: RemoteClient) throws -> Set<String> { Set(try client.list(folder).map(\.name)) }

    private func renameOnServer(_ index: Int, _ client: RemoteClient) throws {
        let item = job.items[index]
        if item.isReplacing { return try renameOver(index, client) }
        var target = item.destination
        if item.started == true {
            // The connection may have dropped after it was done, but before the server said so.
            let isHere = try names(in: RemotePath.parent(item.source), client).contains(RemotePath.name(item.source))
            let isThere = try names(in: RemotePath.parent(target), client).contains(RemotePath.name(target))
            if !isHere, isThere { return }
            if !isHere { throw TransferError.missingSource }
        }
        // Many servers would replace a file without asking.
        if try client.size(target) != nil {
            let folder = RemotePath.parent(target)
            let taken = Set(try client.list(folder).map { $0.name.lowercased() })
            target = RemotePath.join(folder, Self.freeName(RemotePath.name(target), isDirectory: false, taken: taken))
            job.items[index].destination = target
        }
        job.items[index].started = true
        try save()
        do {
            try client.rename(item.source, to: target)
        } catch let error as RemoteError where Self.meansCopyInstead(error) {
            guard try names(in: RemotePath.parent(item.source), client).contains(RemotePath.name(item.source)) else { throw TransferError.missingSource }
            throw RenameRefused()
        }
    }

    /// Servers refuse to rename across disks, and don't say that's why.
    private static func meansCopyInstead(_ error: RemoteError) -> Bool {
        if case .refused(let code, _) = error { code >= 500 } else { false }
    }

    /// Moves a file over one with the same name. The old file is renamed first
    /// and deleted last. Looks at what's there, so it can continue after a drop.
    private func renameOver(_ index: Int, _ client: RemoteClient) throws {
        let item = job.items[index]
        let place = item.destination
        let old = Self.replacementPath(for: item, "old")
        func isHere() throws -> Bool { try names(in: RemotePath.parent(item.source), client).contains(RemotePath.name(item.source)) }

        var present = try names(in: RemotePath.parent(place), client)
        let hasOld = present.contains(RemotePath.name(old)), hasPlace = present.contains(RemotePath.name(place))
        if try isHere() {
            if hasOld, hasPlace { throw RemoteError.failed("Something else has taken its name.") }
            if hasPlace { try client.rename(place, to: old) }
            do {
                // Gone now? Then a link made one file look like two.
                guard try isHere() else { throw RemoteError.failed("This is the same file, so there's nothing to replace.") }
                try client.rename(item.source, to: place)
            } catch let error as RemoteError where !error.isConnectionLoss {
                if hasOld || hasPlace {
                    do {
                        try client.rename(old, to: place)
                    } catch let undo as RemoteError where !undo.isConnectionLoss {
                        throw ReplaceRefused(oldName: RemotePath.name(old), reason: error.localizedDescription)
                    }
                }
                if Self.meansCopyInstead(error) { throw RenameRefused() }
                throw error
            }
        } else if !hasPlace {
            if hasOld { try client.rename(old, to: place) }
            throw TransferError.missingSource
        }
        present = try names(in: RemotePath.parent(place), client)
        if present.contains(RemotePath.name(place)), present.contains(RemotePath.name(old)) { try deleteReplaced(old, index, client) }
    }

    // MARK: - Between servers

    /// Two saved servers can lead to the same files. Replacing a file with itself
    /// and then deleting the "original" would lose it, so see whether the
    /// new copy also turns up next to the original.
    private func checkNotSameFile(_ index: Int) throws {
        let item = job.items[index]
        let copy = RemotePath.name(Self.replacementPath(for: item))
        if try names(in: RemotePath.parent(item.source), connectedSource()).contains(copy) {
            throw RemoteError.failed("This is the same file, so there's nothing to replace.")
        }
    }

    private func relay(_ index: Int, _ client: RemoteClient) throws {
        let source = try connectedSource()
        let item = job.items[index]
        let found = try look(item.source, source)
        guard found.exists else { throw TransferError.missingSource }

        // Continue only with what this job copied before, if the file hasn't changed since.
        let staged = Self.stagedCopy(of: item)
        var have = (try? fm.attributesOfItem(atPath: staged.path)[.size] as? Int64) ?? 0
        var isUnchanged = false
        if have > 0 || item.started == true, let size = found.size, size == item.size {
            let entry = try source.list(RemotePath.parent(item.source)).first { $0.name == RemotePath.name(item.source) }
            let date = entry?.modified?.timeIntervalSinceReferenceDate
            // The date may have been noted before the server's clock was known.
            isUnchanged = date == item.modifiedTime || date.map { $0 + source.clockOffset } == item.modifiedTime
        }
        if !isUnchanged || have > item.size {
            try? fm.removeItem(at: staged)
            have = 0
        }
        if let size = found.size { setSize(size, index) }

        // One direction at a time is much faster over Wi-Fi than both at once.
        if let size = found.size, size > 0, have == size || hasRoom(for: size - have) {
            try fetch(index, source, to: staged, from: have, size: size)
            let path = try claimName(index, client)
            var offset: Int64 = 0
            if isUnchanged, item.started == true, let there = try remoteSize(path, client), there <= size { offset = there }
            job.items[index].started = true
            try save()
            setStep("Uploading", 0.5)
            defer { setStep(nil, 0) }
            let file = try FileHandle(forReadingFrom: staged)
            defer { try? file.close() }
            try sendAndCheck(file, path, from: offset, size: size, index, client)
            try? fm.removeItem(at: staged)
        } else {
            // The user prefers this, or the file doesn't fit on this device.
            try? fm.removeItem(at: staged)
            let path = try claimName(index, client)
            var offset: Int64 = 0
            if isUnchanged, item.started == true, let there = try remoteSize(path, client), there <= item.size { offset = there }
            job.items[index].started = true
            try save()
            try passAndCheck(index, source, to: path, from: offset, size: found.size, client)
        }
        if let date = item.modifiedTime.flatMap({ Date(timeIntervalSinceReferenceDate: $0).ifKnown }) {
            try? client.setModified(job.items[index].isReplacing ? Self.replacementPath(for: item) : job.items[index].destination, date)
        }
    }

    /// Where a file waits on this device between two servers.
    private static func stagedCopy(of item: TransferItem) -> URL {
        TransferStore.support.appendingPathComponent("Between Servers", isDirectory: true).appendingPathComponent(item.id.uuidString)
    }

    /// Checked for every file, so changing the setting applies from the next one.
    var passesThrough: () -> Bool = { RelayMethod.current == .passThrough }

    private func hasRoom(for size: Int64) -> Bool {
        guard !passesThrough(), let free = FileService.freeSpace(at: TransferStore.support) else { return false }
        // Never fill the device up for this.
        return free > size + 512 * 1024 * 1024
    }

    private func fetch(_ index: Int, _ source: RemoteClient, to staged: URL, from offset: Int64, size: Int64) throws {
        guard offset < size else { return }
        var folder = staged.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        if !fm.fileExists(atPath: staged.path) {
            // Stays writable after the device locks.
            guard fm.createFile(atPath: staged.path, contents: nil,
                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw CocoaError(.fileWriteUnknown) }
        }
        let file = try FileHandle(forWritingTo: staged)
        defer { try? file.close() }
        setStep("Downloading", 0)
        defer { setStep(nil, 0) }
        var position = offset
        try measuring("Download from the source to this device", source, size - offset) {
            try source.download(job.items[index].source, from: offset) { begin in
                try file.truncate(atOffset: UInt64(begin))
                try file.seek(toOffset: UInt64(begin))
                position = begin
            } chunk: { bytes in
                try storing { try file.write(contentsOf: bytes) }
                position += Int64(bytes.count)
                advance(Int64(bytes.count), at: position, of: size)
            }
        }
        if position < size { throw RemoteError.connectionLost }
        guard position == size else { throw RemoteError.sizeMismatch(expected: size, actual: position) }
    }

    /// Uploads an open file and checks that all of it arrived.
    private func sendAndCheck(_ file: FileHandle, _ path: String, from offset: Int64, size: Int64, _ index: Int, _ client: RemoteClient) throws {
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
    }

    private func passAndCheck(_ index: Int, _ source: RemoteClient, to path: String, from offset: Int64, size: Int64?, _ client: RemoteClient) throws {
        let from = job.items[index].source
        var total = offset
        if size == nil || offset < size! || offset == 0 {
            total = try measuring("Copy from the source straight to the server", client, (size ?? 0) - offset) {
                try pass(from, source, to: path, from: offset, size: size, client)
            }
        }
        if let size, total < size { throw RemoteError.connectionLost }
        var arrived = try remoteSize(path, client)
        if let first = arrived, first != total, offset > 0 {
            // The server says it can resume but didn't do it properly. Send it whole.
            total = try pass(from, connectedSource(), to: path, from: 0, size: size, client)
            arrived = try remoteSize(path, client)
        }
        if let arrived {
            guard arrived == total, arrived == size ?? arrived else {
                throw RemoteError.sizeMismatch(expected: size ?? total, actual: arrived)
            }
        }
        if size == nil { setSize(total, index) }
        if arrived == nil || size == nil {
            job.items[index].note = "The server didn't give a size, so this copy couldn't be checked."
        }
    }

    /// Downloads and uploads at the same time. Returns how long the copy is now.
    private func pass(_ from: String, _ source: RemoteClient, to path: String, from offset: Int64, size: Int64?,
                      _ client: RemoteClient) throws -> Int64 {
        let pipe = RemotePipe()
        let finished = DispatchSemaphore(value: 0)
        var isRunning = false
        var position = offset
        do {
            try client.upload(path, from: offset) { begin in
                position = begin
                isRunning = true
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        // Starts over if this server can't resume: drop what's already there.
                        var skip: Int64 = 0
                        try source.download(from, from: begin) { real in
                            skip = begin - real
                        } chunk: { bytes in
                            let dropped = Int(min(skip, Int64(bytes.count)))
                            skip -= Int64(dropped)
                            try pipe.write(UnsafeRawBufferPointer(rebasing: bytes[dropped...]))
                        }
                        pipe.finish()
                    } catch {
                        pipe.finish(error)
                    }
                    finished.signal()
                }
            } next: { buffer in
                try pipe.read(into: buffer)
            } sent: { count in
                position += Int64(count)
                self.advance(Int64(count), at: position, of: size)
            }
        } catch {
            let hadEnded = pipe.hasEnded
            pipe.close()
            if isRunning {
                if !hadEnded {
                    // It may be stuck waiting for its server. Make a new one next time.
                    source.abort()
                    lock.withLock { self.source = nil }
                }
                finished.wait()
                if !hadEnded { source.disconnect() }
            }
            try checkAborted()
            throw (error as? PipeSourceError)?.error ?? error
        }
        finished.wait()
        return position
    }

    // MARK: - Download

    private static func partial(for item: TransferItem) -> URL {
        URL(fileURLWithPath: item.destination).deletingLastPathComponent().appendingPathComponent(".bf-ftp-\(item.id.uuidString)")
    }

    /// Removes a half-finished download that won't be resumed.
    static func removePartial(_ item: TransferItem, of job: TransferJob) {
        guard item.kind == .file, !item.destination.isEmpty else { return }
        if job.operation == .relay { try? FileManager.default.removeItem(at: stagedCopy(of: item)) }
        guard job.operation == .download else { return }
        try? FileManager.default.removeItem(at: partial(for: item))
    }

    /// How much of a stopped download is already here, so progress doesn't jump
    /// back until the server answers.
    private func fractionHere(_ item: TransferItem) -> Double {
        guard job.operation == .download, item.kind == .file, item.size > 0, !item.destination.isEmpty,
              let have = try? fm.attributesOfItem(atPath: Self.partial(for: item).path)[.size] as? Int64, have <= item.size else { return 0 }
        return Double(have) / Double(item.size)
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
            try measuring("Download", client, (expected ?? 0) - have) {
                try client.download(item.source, from: have) { begin in
                    try file.truncate(atOffset: UInt64(begin))
                    have = begin
                } chunk: { bytes in
                    try storing { try file.write(contentsOf: bytes) }
                    have += Int64(bytes.count)
                    advance(Int64(bytes.count), at: have, of: expected)
                }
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
        if let date = item.modifiedTime.flatMap({ Date(timeIntervalSinceReferenceDate: $0).ifKnown }) {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: partial.path)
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
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = Int64(try file.seekToEnd())
        let modified = FileDetails(current: url).modified

        let path = try claimName(index, client)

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

        try sendAndCheck(file, path, from: offset, size: size, index, client)
        if let date = modified?.ifKnown { try? client.setModified(path, date) }
    }

    /// Where to upload this file. Something else may have taken its name since the job was planned.
    private func claimName(_ index: Int, _ client: RemoteClient) throws -> String {
        let item = job.items[index]
        if item.isReplacing { return Self.replacementPath(for: item) }
        guard item.started != true, try client.size(item.destination) != nil else { return item.destination }
        let folder = RemotePath.parent(item.destination)
        let taken = Set(try client.list(folder).map { $0.name.lowercased() })
        let path = RemotePath.join(folder, Self.freeName(RemotePath.name(item.destination), isDirectory: false, taken: taken))
        job.items[index].destination = path
        return path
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
        if has(old, present) { try deleteReplaced(old, index, client) }
    }

    private func deleteReplaced(_ old: String, _ index: Int, _ client: RemoteClient) throws {
        do {
            try client.deleteFile(old)
        } catch let error as RemoteError where !error.isConnectionLoss {
            job.items[index].note = "The server wouldn't delete the old file. It's now called “\(RemotePath.name(old))”."
        }
    }

    private func stream(_ file: FileHandle, _ path: String, from offset: Int64, size: Int64, _ client: RemoteClient) throws {
        var position = offset
        try measuring("Upload", client, size - offset) {
            try client.upload(path, from: offset) { begin in
                try file.seek(toOffset: UInt64(begin))
                position = begin
            } next: { buffer in
                let count = storing { read(file.fileDescriptor, buffer.baseAddress!, buffer.count) }
                guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                return count
            } sent: { count in
                position += Int64(count)
                self.advance(Int64(count), at: position, of: size)
            }
        }
    }

    private func remoteSize(_ path: String, _ client: RemoteClient) throws -> Int64? {
        if let size = try client.size(path) { return size }
        return try client.list(RemotePath.parent(path)).first { $0.name == RemotePath.name(path) }?.size
    }

    // MARK: - Detailed log

    private struct Measure {
        let client: RemoteClient
        let began = Date()
        var bytes: Int64 = 0
        var storage: TimeInterval = 0
        /// When data last moved, and the longest it took since the last note.
        var lastData = Date()
        var longestWait: TimeInterval = 0
        var firstData: TimeInterval?
        var noted = Date()
        var notedBytes: Int64 = 0
    }

    private func measuring<T>(_ what: String, _ client: RemoteClient, _ size: Int64, _ body: () throws -> T) throws -> T {
        guard logsDetails() else { return try body() }
        log("\(what): \(max(size, 0) / 1024) KB. \(client.details)")
        measure = Measure(client: client)
        var ended = "stopped"
        defer {
            if let measure {
                log("\(what) \(ended): \(measure.bytes / 1024) KB in \(Self.seconds(since: measure.began)), \(Self.speed(measure.bytes, since: measure.began)). "
                    + "First data after \(Self.seconds(measure.firstData ?? 0)), storage took \(Self.seconds(measure.storage))")
            }
            measure = nil
        }
        let result = try body()
        ended = "done"
        return result
    }

    /// Reading or writing files on this device, to tell a slow drive from a slow network.
    private func storing<T>(_ body: () throws -> T) rethrows -> T {
        guard measure != nil else { return try body() }
        let began = Date()
        defer { measure?.storage += Date().timeIntervalSince(began) }
        return try body()
    }

    private func noteSpeed(_ count: Int64) {
        guard var now = measure else { return }
        let date = Date()
        now.longestWait = max(now.longestWait, date.timeIntervalSince(now.lastData))
        now.lastData = date
        now.bytes += count
        if now.firstData == nil { now.firstData = date.timeIntervalSince(now.began) }
        if date.timeIntervalSince(now.noted) >= 2 {
            log("  \(now.bytes / 1024) KB, \(Self.speed(now.bytes - now.notedBytes, since: now.noted)), longest wait \(Self.seconds(now.longestWait)). \(now.client.details)")
            now.noted = date
            now.notedBytes = now.bytes
            now.longestWait = 0
        }
        measure = now
    }

    private func timeConnecting(_ which: String, _ client: RemoteClient, _ body: () throws -> Void) throws {
        guard logsDetails() else { return try body() }
        let began = Date()
        try body()
        // Checking a connection that's still open takes no time.
        if Date().timeIntervalSince(began) > 0.05 { log("Connected to the \(which) in \(Self.seconds(since: began)). \(client.details)") }
    }

    private static func seconds(_ time: TimeInterval) -> String { String(format: "%.2f s", time) }
    private static func seconds(since date: Date) -> String { seconds(Date().timeIntervalSince(date)) }
    private static func speed(_ bytes: Int64, since date: Date) -> String {
        String(format: "%.0f KB/s", Double(bytes) / 1024 / max(Date().timeIntervalSince(date), 0.001))
    }

    // MARK: - Progress

    private func setSize(_ size: Int64, _ index: Int) {
        progress.bytesTotal += size - job.items[index].size
        progress.currentSize = size
        job.items[index].size = size
    }

    private func advance(_ count: Int64, at position: Int64, of size: Int64?) {
        moved += count
        noteSpeed(count)
        if let size, size > 0 { progress.currentFraction = step.start + step.share * min(1, Double(position) / Double(size)) }
        report(force: false)
    }

    /// Files that wait on this device are downloaded, then uploaded. Each step
    /// is half of the file's progress.
    private func setStep(_ verb: String?, _ start: Double) {
        step = verb == nil ? (0, 1) : (start, 0.5)
        progress.passes = verb == nil ? 1 : 2
        progress.verb = verb ?? (job.isMove ? "Moving" : "Copying")
        samples = []
        report(force: true)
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
