import Foundation
import Observation

/// State for one folder screen: its listing, search results and pending downloads.
@MainActor
@Observable
final class FolderModel {
    let url: URL
    private(set) var items: [FileItem] = []
    private(set) var searchResults: [FileItem] = []
    private(set) var isSearching = false
    private(set) var hasLoaded = false
    var loadError: String?

    /// A file the user tapped before it finished downloading; opened when ready.
    var pendingPreview: URL?
    var onReadyToPreview: ((URL) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    init(url: URL) {
        self.url = url
    }

    func reload() {
        refreshListing()
        if needsPolling { startPolling() }
    }

    private var needsPolling: Bool {
        pendingPreview != nil || items.contains { $0.cloud == .downloading }
    }

    private func refreshListing() {
        do {
            items = try FileService.list(url)
            loadError = nil
        } catch {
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

    func search(_ query: String, includeHidden: Bool) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        let root = url
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let results = await FileService.search(trimmed, in: root, includeHidden: includeHidden)
            guard !Task.isCancelled else { return }
            searchResults = results
            isSearching = false
        }
    }

    func download(_ item: FileItem, thenPreview: Bool) throws {
        try FileService.startDownloading(item.url)
        if thenPreview { pendingPreview = item.url }
        reload()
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
                self.refreshListing()
                if !self.needsPolling {
                    self.pollTask = nil
                    return
                }
            }
        }
    }
}
