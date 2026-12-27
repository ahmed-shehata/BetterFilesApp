import Foundation

/// Finds items by name anywhere below a folder.
///
/// One scan collects the names and keeps going while the search text changes, so
/// typing never starts over. Several folders are read at once, because each one
/// can take seconds on iCloud Drive. Folders whose contents aren't on this device
/// yet come last, so they never hold up what can be found right away.
final class FolderSearch: @unchecked Sendable {
    struct Update: Sendable {
        /// Everything found so far.
        var items: [FileItem] = []
        var foldersChecked = 0
        /// Only folders that iCloud still has to send are left.
        var isWaitingForCloud = false
        var isFinished = false
    }

    static let resultLimit = 1000
    private static let workerCount = 8

    private let includeHidden: Bool
    private let isCloudOnly: (URL) -> Bool

    private let state = NSCondition()
    private var ready: [URL]
    private var nextReady = 0
    private var inCloud: [URL] = []
    private var busy = 0
    private var busyInCloud = 0
    private var checked = 0
    private var cancelled = false
    /// The contents of each folder read so far.
    private var listings: [[URL]] = []

    /// `isCloudOnly` can be replaced in tests.
    init(root: URL, includeHidden: Bool, isCloudOnly: @escaping (URL) -> Bool = FolderSearch.isCloudOnly) {
        self.includeHidden = includeHidden
        self.isCloudOnly = isCloudOnly
        ready = [root]
        for _ in 0..<Self.workerCount {
            // Not tasks: these can block for a long time, which would hold up other tasks.
            let thread = Thread { [self] in scan() }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    /// Stops the scan. A folder being read right now is finished first; iOS can't interrupt that.
    func cancel() {
        state.lock()
        cancelled = true
        state.broadcast()
        state.unlock()
    }

    /// Whether a folder's contents have to be fetched before they can be read.
    static func isCloudOnly(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(bitPattern: SF_DATALESS) != 0
    }

    // MARK: - Scanning

    private var isDone: Bool { nextReady == ready.count && inCloud.isEmpty && busy == 0 }

    private func scan() {
        while let (folder, isCloud) = nextFolder() {
            var contents: [URL] = [], local: [URL] = [], cloud: [URL] = []
            autoreleasepool {
                let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey])) ?? []
                for url in found where !FileService.isInternal(url.lastPathComponent) {
                    let values = FileDetails.values(of: url, [.isDirectoryKey, .isHiddenKey])
                    let name = url.lastPathComponent
                    let isPlaceholder = FileItem.placeholderName(name) != nil
                    if !includeHidden, !isPlaceholder, name.hasPrefix(".") || values?.isHidden == true { continue }
                    contents.append(url)
                    guard values?.isDirectory ?? FileDetails(of: url).isDirectory, !Self.isPackage(url) else { continue }
                    if isCloudOnly(url) { cloud.append(url) } else { local.append(url) }
                }
            }
            state.lock()
            listings.append(contents)
            ready += local
            inCloud += cloud
            checked += 1
            busy -= 1
            if isCloud { busyInCloud -= 1 }
            state.broadcast()
            state.unlock()
        }
    }

    private func nextFolder() -> (URL, isCloud: Bool)? {
        state.lock()
        defer { state.unlock() }
        while true {
            if cancelled || isDone { return nil }
            if nextReady < ready.count {
                nextReady += 1
                busy += 1
                return (ready[nextReady - 1], false)
            }
            // Always leave workers free for folders that can be read right away.
            if !inCloud.isEmpty, busyInCloud < Self.workerCount - 2 {
                busy += 1
                busyInCloud += 1
                return (inCloud.removeFirst(), true)
            }
            state.wait()
        }
    }

    /// Packages, e.g. some Pages documents, count as one file.
    private static func isPackage(_ url: URL) -> Bool {
        !url.pathExtension.isEmpty && FileDetails.values(of: url, [.isPackageKey])?.isPackage == true
    }

    // MARK: - Matching

    /// Matches everything found so far, then keeps up with the scan.
    func results(for query: String) -> AsyncStream<Update> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task.detached(priority: .userInitiated) { [self] in
                var update = Update()
                var next = 0
                var lastReport = Date.distantPast
                while !Task.isCancelled {
                    let (batch, isLast) = take(from: next, into: &update)
                    next += batch.count
                    for url in batch.joined() {
                        if Task.isCancelled { return }
                        let name = url.lastPathComponent
                        guard (FileItem.placeholderName(name) ?? name).localizedStandardContains(query) else { continue }
                        // Only for matches: this is the slow part on iCloud Drive.
                        if let item = FileItem(listingURL: url) { update.items.append(item) }
                        if update.items.count >= Self.resultLimit { break }
                        if Date().timeIntervalSince(lastReport) > 0.25 {
                            lastReport = Date()
                            continuation.yield(update)
                        }
                    }
                    update.isFinished = isLast || update.items.count >= Self.resultLimit
                    lastReport = Date()
                    continuation.yield(update)
                    if update.isFinished { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func take(from index: Int, into update: inout Update) -> (batch: ArraySlice<[URL]>, isLast: Bool) {
        state.lock()
        defer { state.unlock() }
        update.foldersChecked = checked
        update.isWaitingForCloud = nextReady == ready.count && busy == busyInCloud && !isDone
        return (listings[index...], isDone || cancelled)
    }
}
