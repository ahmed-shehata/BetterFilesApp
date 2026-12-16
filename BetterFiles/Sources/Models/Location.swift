import Foundation
import Observation

/// A folder the user granted access to, persisted as a security-scoped bookmark.
struct Location: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var bookmark: Data
}

/// Where a URL lives, guessed from its path. Used only for display.
enum StorageKind {
    case iCloudDrive, onDevice, appFolder, external

    init(url: URL) {
        let path = url.standardizedFileURL.path
        if path.contains("/Mobile Documents/") {
            self = .iCloudDrive
        } else if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                  path.hasPrefix(docs.standardizedFileURL.path) {
            self = .appFolder
        } else if path.contains("/File Provider Storage/") || path.contains("/Containers/Shared/AppGroup/") {
            self = .onDevice
        } else {
            self = .external
        }
    }

    var label: String {
        switch self {
        case .iCloudDrive: "iCloud Drive"
        case .onDevice: "On My iPhone"
        case .appFolder: "BetterFiles folder"
        case .external: "Other location"
        }
    }

    var symbol: String {
        switch self {
        case .iCloudDrive: "icloud"
        case .onDevice: "iphone"
        case .appFolder: "folder.badge.gearshape"
        case .external: "externaldrive"
        }
    }
}

@Observable
final class LocationStore {
    private(set) var locations: [Location] = []
    var lastError: String?

    /// Resolved URLs we've started security-scoped access for, by location ID.
    @ObservationIgnored private var resolved: [UUID: URL] = [:]
    private let defaultsKey = "locations.v1"

    /// The app's own Documents folder, which Files shows under On My iPhone.
    let appFolder: URL = {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([Location].self, from: data) {
            locations = saved
        }
    }

    /// Adds a folder picked through the system document picker.
    func add(pickedURL url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            if let existing = locations.firstIndex(where: { resolveWithoutAccess($0)?.standardizedFileURL == url.standardizedFileURL }) {
                locations[existing].bookmark = bookmark
            } else {
                locations.append(Location(name: url.lastPathComponent, bookmark: bookmark))
            }
            save()
        } catch {
            lastError = "Couldn't save access to “\(url.lastPathComponent)”: \(error.localizedDescription)"
        }
    }

    func remove(_ location: Location) {
        if let url = resolved.removeValue(forKey: location.id) {
            url.stopAccessingSecurityScopedResource()
        }
        locations.removeAll { $0.id == location.id }
        save()
    }

    func rename(_ location: Location, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = locations.firstIndex(of: location) else { return }
        locations[index].name = trimmed
        save()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        locations.move(fromOffsets: source, toOffset: destination)
        save()
    }

    /// Resolves a location and keeps security-scoped access open for the app's lifetime.
    func url(for location: Location) -> URL? {
        if let url = resolved[location.id] { return url }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: location.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        _ = url.startAccessingSecurityScopedResource()
        resolved[location.id] = url
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            // Called while views render, so update the stored list afterwards.
            DispatchQueue.main.async { [weak self] in
                guard let self, let index = self.locations.firstIndex(where: { $0.id == location.id }) else { return }
                self.locations[index].bookmark = fresh
                self.save()
            }
        }
        return url
    }

    private func resolveWithoutAccess(_ location: Location) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: location.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(locations) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
