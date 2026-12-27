import Foundation
import Observation

/// State for one folder screen: its listing, search results and pending downloads.
/// All file-system access happens off the main thread: metadata lookups on
/// iCloud and other providers can block for seconds.
@MainActor
@Observable
final class FolderModel {
    let url: URL
    private(set) var items: [FileItem] = []
    private(set) var searchResults: [FileItem] = []
    /// How far a running search is. Nil when it's finished.
    private(set) var searchProgress: FolderSearch.Update?
    var isSearching: Bool { searchProgress != nil }
    private(set) var hasLoaded = false
    var loadError: String?

    /// A file the user tapped before it finished downloading; opened when ready.
    var pendingPreview: URL?
    var onReadyToPreview: ((URL) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var scan: FolderSearch?
    private var scanIncludesHidden = false
    private var loadGeneration = 0

    init(url: URL) {
        self.url = url
    }

    func reload() async {
        await refreshListing()
        if needsPolling { startPolling() }
    }

    private var needsPolling: Bool {
        pendingPreview != nil || items.contains { $0.cloud == .downloading }
    }

    private func refreshListing() async {
        loadGeneration += 1
        let generation = loadGeneration
        let folder = url
        let result = await Task.detached(priority: .userInitiated) {
            Result { try FileService.list(folder) }
        }.value
        guard generation == loadGeneration else { return }   // a newer load finished first

        switch result {
        case .success(let listing):
            items = listing
            loadError = nil
        case .failure(let error):
            items = []
            loadError = error.localizedDescription
        }
        hasLoaded = true
        if let pending = pendingPreview,
           let item = items.first(where: { $0.url == pending }), item.isAvailableLocally {
            pendingPreview = nil
            onReadyToPreview?(pending)
        }
    }

    /// `location` is the added folder this one is in; its saved index is used.
    /// `rescan` checks every folder again, after files have changed.
    func search(_ query: String, in location: URL, includeHidden: Bool, rescan: Bool = false) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || rescan || includeHidden != scanIncludesHidden {
            scan?.cancel()
            scan = nil
        }
        guard !trimmed.isEmpty else {
            searchResults = []
            searchProgress = nil
            return
        }
        if !rescan { searchProgress = FolderSearch.Update() }
        let root = url
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let scan = self.scan ?? FolderSearch(root: root, location: location, includeHidden: includeHidden)
            self.scan = scan
            scanIncludesHidden = includeHidden
            for await update in scan.results(for: trimmed) {
                guard !Task.isCancelled else { return }
                // After a rescan, keep showing the old results until the new ones are in.
                if !rescan || update.isFinished { searchResults = update.items }
                searchProgress = update.isFinished ? nil : update
            }
        }
    }

    deinit { scan?.cancel() }

    func download(_ item: FileItem, thenPreview: Bool) async throws {
        let target = item.url
        try await Task.detached(priority: .userInitiated) {
            try FileService.startDownloading(target)
        }.value
        if thenPreview { pendingPreview = target }
        await reload()
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        searchTask?.cancel()
    }

    // Re-list the folder every second while anything is downloading.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                await self.refreshListing()
                if !self.needsPolling {
                    self.pollTask = nil
                    return
                }
            }
        }
    }
}
