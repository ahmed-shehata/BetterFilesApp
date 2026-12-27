import Foundation

/// Finds items by name anywhere below a folder.
///
/// Answers from the saved `SearchIndex` right away, then checks every folder and
/// corrects the results. Folders that haven't changed since they were last read
/// aren't read again.
///
/// One scan keeps going while the search text changes, so typing never starts
/// over. Several folders are read at once, because each one can take seconds on
/// iCloud Drive. Folders whose contents aren't on this device yet come last, so
/// they never hold up what can be found right away.
final class FolderSearch: @unchecked Sendable {
    struct Update: Sendable {
        /// Everything found so far.
        var items: [FileItem] = []
        var foldersChecked = 0
        /// Folders that really had to be read, rather than being unchanged.
        var foldersRead = 0
        /// This folder was searched before, so there are saved results to start with.
        var startedFromSaved = false
        /// Only folders that iCloud still has to send are left.
        var isWaitingForCloud = false
        var isFinished = false
    }

    static let resultLimit = 1000
    private static let workerCount = 8
    /// Read a folder again after this long even if it looks unchanged, in case
    /// something changed without updating its date.
    private static let maxAge: TimeInterval = 3 * 86400

    private let root: URL
    /// Where `root` is inside the location the index belongs to.
    private let base: String
    private let indexRoot: URL
    private let includeHidden: Bool
    private let isCloudOnly: (URL) -> Bool
    private let willRead: (URL) -> Void
    private var trustsDates = false

    private struct Job {
        var path: String
        var modified: Int64?
        var isCloud = false
    }

    private let state = NSCondition()
    private var index: SearchIndex?
    private var ready: [Job] = []
    private var nextReady = 0
    private var inCloud: [Job] = []
    private var busy = 0
    private var busyInCloud = 0
    private var read = 0
    private var cancelled = false
    private var completed = false
    /// Folders checked so far, and whether each differs from the saved index.
    private var checked: [(path: String, folder: SearchIndex.Folder?, isChanged: Bool)] = []
    private var saved: [String: SearchIndex.Folder] = [:]

    /// `location` is the added folder that contains `root`. The last two are for tests.
    init(root: URL, location: URL? = nil, includeHidden: Bool, isCloudOnly: @escaping (URL) -> Bool = FolderSearch.isCloudOnly,
         willRead: @escaping (URL) -> Void = { _ in }) {
        self.root = root
        let path = root.standardizedFileURL.path
        if let top = location?.standardizedFileURL.path, let location, path == top || path.hasPrefix(top + "/") {
            indexRoot = location
            base = String(path.dropFirst(top.count).drop { $0 == "/" })
        } else {
            indexRoot = root
            base = ""
        }
        self.includeHidden = includeHidden
        self.isCloudOnly = isCloudOnly
        self.willRead = willRead
        startThread { [self] in
            let index = SearchIndex.index(for: indexRoot)
            let known = index.folders(below: base)
            let trusts = Self.hasReliableDates(root)
            state.lock()
            self.index = index
            saved = known
            trustsDates = trusts
            ready = [Job(path: base, modified: Self.details(root).modified)]
            state.broadcast()
            state.unlock()
            for _ in 1..<Self.workerCount { startThread { [self] in scan() } }
            scan()
        }
    }

    /// Not tasks: these can block for a long time, which would hold up other tasks.
    private func startThread(_ body: @escaping () -> Void) {
        let thread = Thread(block: body)
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Stops the scan. A folder being read right now is finished first; iOS can't
    /// interrupt that. What was read is kept for next time.
    func cancel() {
        state.lock()
        cancelled = true
        state.broadcast()
        state.unlock()
    }

    /// Whether a folder's contents have to be fetched before they can be read.
    static func isCloudOnly(_ url: URL) -> Bool { details(url).isCloudOnly }

    private static func details(_ url: URL) -> (modified: Int64?, isCloudOnly: Bool) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return (nil, false) }
        return (Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec),
                info.st_flags & UInt32(bitPattern: SF_DATALESS) != 0)
    }

    /// Drives in other formats, and network storage, don't always update a folder's date.
    private static func hasReliableDates(_ url: URL) -> Bool {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { $0.starts(with: Array("apfs".utf8)) }
    }

    // MARK: - Scanning

    private var isDone: Bool { index != nil && nextReady == ready.count && inCloud.isEmpty && busy == 0 }

    private func scan() {
        while let job = nextFolder() {
            autoreleasepool {
                let previous = saved[job.path]
                var folder = previous
                var wasRead = false
                if !isCurrent(previous, job.modified) {
                    if let fresh = readFolder(job) {
                        folder = fresh
                        wasRead = true
                        index?.store(fresh, at: job.path)
                    }
                    // Otherwise it couldn't be read, e.g. offline: the saved names are the best there is.
                }
                var local: [Job] = [], cloud: [Job] = []
                for entry in folder?.entries ?? [] where entry.isDirectory && !entry.isPackage && (includeHidden || !entry.isHidden) {
                    let url = url(SearchIndex.join(job.path, entry.name))
                    var child = Job(path: SearchIndex.join(job.path, entry.name), modified: Self.details(url).modified)
                    child.isCloud = !isCurrent(saved[child.path], child.modified) && isCloudOnly(url)
                    if child.isCloud { cloud.append(child) } else { local.append(child) }
                }
                state.lock()
                checked.append((job.path, folder, wasRead || previous == nil))
                ready += local
                inCloud += cloud
                busy -= 1
                if wasRead { read += 1 }
                if job.isCloud { busyInCloud -= 1 }
                state.broadcast()
                state.unlock()
                index?.save(now: false)
            }
        }
        finish()
    }

    /// Runs on every worker as it ends; the last one out saves.
    private func finish() {
        state.lock()
        guard busy == 0, !completed else { return state.unlock() }
        completed = true
        let found = isDone ? Set(checked.map(\.path)) : nil
        state.unlock()
        if let found { index?.keepOnly(found, below: base, includingHidden: includeHidden) }
        index?.save(now: true)
    }

    private func nextFolder() -> Job? {
        state.lock()
        defer { state.unlock() }
        while true {
            if cancelled || isDone { return nil }
            if nextReady < ready.count {
                nextReady += 1
                busy += 1
                return ready[nextReady - 1]
            }
            // Always leave workers free for folders that can be read right away.
            if !inCloud.isEmpty, busyInCloud < Self.workerCount - 2 {
                busy += 1
                busyInCloud += 1
                return inCloud.removeFirst()
            }
            state.wait()
        }
    }

    /// Whether the saved names of a folder are still right.
    private func isCurrent(_ folder: SearchIndex.Folder?, _ modified: Int64?) -> Bool {
        guard trustsDates, let folder, let modified, folder.modified == modified else { return false }
        // Changed just before it was read: another change could carry the same date.
        guard Double(modified) / 1e9 < folder.readAt.timeIntervalSince1970 - 2 else { return false }
        return (0..<Self.maxAge).contains(-folder.readAt.timeIntervalSinceNow)
    }

    private func readFolder(_ job: Job) -> SearchIndex.Folder? {
        willRead(url(job.path))
        let readAt = Date()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey]
        guard let found = try? FileManager.default.contentsOfDirectory(at: url(job.path), includingPropertiesForKeys: keys) else { return nil }
        var entries: [SearchIndex.Folder.Entry] = []
        for url in found where !FileService.isInternal(url.lastPathComponent) {
            let values = FileDetails.values(of: url, Set(keys))
            var entry = SearchIndex.Folder.Entry(name: url.lastPathComponent)
            entry.isDirectory = values?.isDirectory ?? FileDetails(of: url).isDirectory
            entry.isHidden = FileItem.placeholderName(entry.name) == nil && (entry.name.hasPrefix(".") || values?.isHidden == true)
            // Packages, e.g. some Pages documents, count as one file.
            entry.isPackage = entry.isDirectory && !url.pathExtension.isEmpty && FileDetails.values(of: url, [.isPackageKey])?.isPackage == true
            entries.append(entry)
        }
        return SearchIndex.Folder(modified: job.modified ?? 0, readAt: readAt, entries: entries)
    }

    /// Paths are relative to the location, like in the index.
    private func url(_ path: String) -> URL {
        let below = path.dropFirst(base.count).drop { $0 == "/" }
        return below.isEmpty ? root : root.appendingPathComponent(String(below))
    }

    // MARK: - Matching

    /// Matches the saved names, then keeps up with the scan.
    func results(for query: String) -> AsyncStream<Update> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task.detached(priority: .userInitiated) { [self] in
                var update = Update()
                /// Matches by folder, so a changed folder replaces its own.
                var matches: [String: [FileItem]] = [:]
                var total = 0
                var lastReport = Date()

                func report(force: Bool) {
                    guard force || Date().timeIntervalSince(lastReport) > 0.25 else { return }
                    lastReport = Date()
                    update.items = Array(matches.values.joined().prefix(Self.resultLimit))
                    continuation.yield(update)
                }
                func match(_ folder: SearchIndex.Folder?, at path: String) {
                    total -= matches.removeValue(forKey: path)?.count ?? 0
                    guard let folder, total < Self.resultLimit, folder.mayContain(query) else { return }
                    var found: [FileItem] = []
                    for entry in folder.entries where includeHidden || !entry.isHidden {
                        if Task.isCancelled || total + found.count >= Self.resultLimit { break }
                        guard (FileItem.placeholderName(entry.name) ?? entry.name).localizedStandardContains(query) else { continue }
                        let url = url(SearchIndex.join(path, entry.name))
                        var info = stat()
                        // Saved names can be out of date.
                        guard lstat(url.path, &info) == 0 else { continue }
                        // Only for matches: this is the slow part on iCloud Drive.
                        if let item = FileItem(listingURL: url) { found.append(item) }
                    }
                    if !found.isEmpty { matches[path] = found }
                    total += found.count
                }

                while !Task.isCancelled, !isLoaded { try? await Task.sleep(for: .milliseconds(20)) }
                let known = savedFolders()
                update.startedFromSaved = !known.isEmpty
                // Nearest folders first.
                for (path, folder) in known.sorted(by: { $0.key.utf8.count < $1.key.utf8.count }) {
                    if Task.isCancelled { return }
                    if !includeHidden, ("/" + path.dropFirst(base.count)).contains("/.") { continue }
                    match(folder, at: path)
                    report(force: false)
                }

                var next = 0
                var seen = Set<String>()
                while !Task.isCancelled {
                    let (batch, isLast) = take(from: next, into: &update)
                    next += batch.count
                    for (path, folder, isChanged) in batch {
                        if Task.isCancelled { return }
                        seen.insert(path)
                        if isChanged { match(folder, at: path) }
                        report(force: false)
                    }
                    if isLast, !isCancelled {
                        // Only what the scan really came across.
                        for path in matches.keys where !seen.contains(path) { matches[path] = nil }
                    }
                    update.isFinished = isLast
                    report(force: true)
                    if isLast { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private var isLoaded: Bool {
        state.lock()
        defer { state.unlock() }
        return index != nil || cancelled
    }

    private var isCancelled: Bool {
        state.lock()
        defer { state.unlock() }
        return cancelled
    }

    private func savedFolders() -> [String: SearchIndex.Folder] {
        state.lock()
        defer { state.unlock() }
        return saved
    }

    private func take(from index: Int, into update: inout Update)
        -> (batch: ArraySlice<(path: String, folder: SearchIndex.Folder?, isChanged: Bool)>, isLast: Bool) {
        state.lock()
        defer { state.unlock() }
        update.foldersChecked = checked.count
        update.foldersRead = read
        update.isWaitingForCloud = !isDone && nextReady == ready.count && busy == busyInCloud && self.index != nil
        return (checked[index...], isDone || cancelled)
    }
}
