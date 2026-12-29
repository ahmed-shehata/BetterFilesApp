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
    case iCloudDrive, onDevice, appFolder, otherApp, external

    init(url: URL) {
        let path = url.standardizedFileURL.path
        if StorageKind.isOtherAppFolder(path) {
            self = .otherApp
        } else if path.contains("/Mobile Documents/") {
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
        case .onDevice: DeviceStorage.name
        case .appFolder: "BetterFiles folder"
        case .otherApp: "App folder"
        case .external: "Other location"
        }
    }

    var symbol: String {
        switch self {
        case .iCloudDrive: "icloud"
        case .onDevice: "iphone"
        case .appFolder, .otherApp: "folder.badge.gearshape"
        case .external: "externaldrive"
        }
    }

    /// Another app's Documents folder, as Files lists it under On My iPhone
    /// (`…/Containers/Data/Application/<UUID>/Documents`).
    static func isOtherAppFolder(_ path: String) -> Bool {
        guard path.range(of: #"/Containers/Data/Application/[^/]+/Documents/?$"#, options: .regularExpression) != nil else {
            return false
        }
        let own = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        return path != own
    }

    /// The root of On My iPhone itself (Files' local storage).
    static func isOnMyIPhoneRoot(_ path: String) -> Bool {
        path.hasSuffix("/File Provider Storage") || path.hasSuffix("/File Provider Storage/")
    }
}

@Observable
final class LocationStore {
    private(set) var locations: [Location] = []
    var lastError: String?
    /// Folders inside the locations, for quick access.
    var favorites: [FolderFavorite] = [] {
        didSet {
            guard favorites != oldValue, let data = try? JSONEncoder().encode(favorites) else { return }
            UserDefaults.standard.set(data, forKey: Self.favoritesKey)
        }
    }
    private static let favoritesKey = "folderFavorites.v1"
    /// App folders just imported that still need a name from the user.
    /// Saved, so quitting the app doesn't skip naming.
    private(set) var needsName: [UUID] = [] {
        didSet { UserDefaults.standard.set(needsName.map(\.uuidString), forKey: "locations.needsName") }
    }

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
        if let data = UserDefaults.standard.data(forKey: Self.favoritesKey),
           let saved = try? JSONDecoder().decode([FolderFavorite].self, from: data) {
            favorites = saved
        }
        let pending = UserDefaults.standard.stringArray(forKey: "locations.needsName") ?? []
        needsName = pending.compactMap(UUID.init(uuidString:)).filter { id in locations.contains { $0.id == id } }
    }

    /// An app folder or BetterFiles' own folder, shown inside On My iPhone.
    struct AppFolder: Hashable {
        var item: FileItem
        /// nil for BetterFiles' own folder, which can't be removed.
        var location: Location?
    }

    /// Where a saved location appears: merged into On My iPhone, or in the list.
    enum Placement { case onMyIPhoneRoot, appFolder, list }

    func placement(of location: Location) -> Placement {
        guard let url = url(for: location) else { return .list }
        let path = url.standardizedFileURL.path
        if StorageKind.isOnMyIPhoneRoot(path) { return .onMyIPhoneRoot }
        if StorageKind.isOtherAppFolder(path) { return .appFolder }
        return .list
    }

    /// Locations listed on their own in the sidebar.
    var listedLocations: [Location] { locations.filter { placement(of: $0) == .list } }

    /// The On My iPhone root, if the user added it.
    var onMyIPhoneRoot: (location: Location, url: URL)? {
        locations.lazy.compactMap { location -> (Location, URL)? in
            guard self.placement(of: location) == .onMyIPhoneRoot, let url = self.url(for: location) else { return nil }
            return (location, url)
        }.first
    }

    /// BetterFiles' own folder plus every app folder the user added.
    var appFolders: [AppFolder] {
        var result: [AppFolder] = []
        if var own = FileItem(listingURL: appFolder) {
            own.name = "BetterFiles"
            own.isAppFolder = true
            own.childCount = FileService.visibleChildCount(of: appFolder)
            result.append(AppFolder(item: own, location: nil))
        }
        for location in locations where placement(of: location) == .appFolder {
            guard let url = url(for: location), var item = FileItem(listingURL: url) else { continue }
            item.name = displayName(location, url: url)
            item.isAppFolder = true
            item.childCount = FileService.visibleChildCount(of: url)
            result.append(AppFolder(item: item, location: location))
        }
        return result
    }

    /// The name BetterFiles shows for a folder: a location's or app folder's
    /// own name at its root, otherwise the folder's name.
    func shownName(of folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        if path == appFolder.standardizedFileURL.path { return "BetterFiles" }
        for location in locations {
            guard let url = url(for: location), url.standardizedFileURL.path == path else { continue }
            return placement(of: location) == .onMyIPhoneRoot ? DeviceStorage.name : displayName(location, url: url)
        }
        return folder.lastPathComponent
    }

    /// App folders arrive named "Documents"; show the app's name instead.
    func displayName(_ location: Location, url: URL) -> String {
        guard location.name == "Documents" else { return location.name }
        return Self.appName(for: url) ?? location.name
    }

    /// iOS reports every app's folder as "Documents" and doesn't say which
    /// app owns it, so this rarely finds a name; the user names it instead.
    static func appName(for url: URL) -> String? {
        guard let name = try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName,
              name != url.lastPathComponent else { return nil }
        return name
    }

    /// Reorders the sidebar list, which leaves out locations merged into On My iPhone.
    func moveListed(fromOffsets source: IndexSet, toOffset destination: Int) {
        var listed = listedLocations
        listed.move(fromOffsets: source, toOffset: destination)
        locations = locations.filter { placement(of: $0) != .list } + listed
        save()
    }

    /// Adds a folder picked through the system document picker.
    func add(pickedURL url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            if let existing = locations.firstIndex(where: { resolveWithoutAccess($0)?.standardizedFileURL == url.standardizedFileURL }) {
                locations[existing].bookmark = bookmark
                // Adding an app folder again fixes a "Documents" name from before.
                if locations[existing].name == "Documents" {
                    if let name = Self.appName(for: url) {
                        locations[existing].name = name
                    } else if !needsName.contains(locations[existing].id) {
                        needsName.append(locations[existing].id)
                    }
                }
            } else {
                let path = url.standardizedFileURL.path
                let name = StorageKind.isOnMyIPhoneRoot(path) ? DeviceStorage.name
                    : StorageKind.isOtherAppFolder(path) ? (Self.appName(for: url) ?? url.lastPathComponent)
                    : url.lastPathComponent
                let location = Location(name: name, bookmark: bookmark)
                locations.append(location)
                if StorageKind.isOtherAppFolder(path), name == url.lastPathComponent {
                    needsName.append(location.id)
                }
            }
            save()
        } catch {
            lastError = "Couldn't save access to “\(url.lastPathComponent)”: \(error.localizedDescription)"
        }
    }

    func remove(_ location: Location) {
        if let url = resolved.removeValue(forKey: location.id) {
            url.stopAccessingSecurityScopedResource()
            SearchIndex.remove(url)
        }
        locations.removeAll { $0.id == location.id }
        needsName.removeAll { $0 == location.id }
        favorites.removeAll { $0.place == .location(location.id) }
        save()
    }

    func rename(_ location: Location, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = locations.firstIndex(where: { $0.id == location.id }) else { return }
        locations[index].name = trimmed
        needsName.removeAll { $0 == location.id }
        save()
    }

    /// The next imported app folder waiting for a name.
    var nextToName: Location? {
        needsName.lazy.compactMap { id in self.locations.first { $0.id == id } }.first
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
