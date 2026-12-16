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
        case .onDevice: "On My iPhone"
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

    /// App folders arrive named "Documents"; show the app's name instead.
    func displayName(_ location: Location, url: URL) -> String {
        guard location.name == "Documents" else { return location.name }
        return Self.appName(for: url) ?? location.name
    }

    private static var appNames: [String: String] = [:]

    /// The app an app folder belongs to. Tries the name iOS shows in Files,
    /// then the container's metadata, and caches what it finds.
    static func appName(for url: URL) -> String? {
        let path = url.standardizedFileURL.path
        if let cached = appNames[path] { return cached }
        let folderName = url.lastPathComponent
        func usable(_ name: String?) -> String? {
            guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name != folderName, name != "Documents" else { return nil }
            return name
        }
        // The picker's own URL carries the name Files shows, so ask it first.
        var candidates: [() -> String?] = [{ try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName }]
        // A fresh URL, so a cached "Documents" from an earlier lookup isn't reused.
        for variant in [path, path.hasPrefix("/private/") ? String(path.dropFirst(8)) : "/private" + path] {
            candidates.append {
                var fresh = URL(fileURLWithPath: variant, isDirectory: true)
                fresh.removeAllCachedResourceValues()
                return try? fresh.resourceValues(forKeys: [.localizedNameKey]).localizedName
            }
        }
        candidates.append { FileManager.default.displayName(atPath: path) }
        candidates.append { AppLookup.app(for: url)?.name }
        candidates.append { containerAppName(for: url) }
        for candidate in candidates {
            if let name = usable(candidate()) {
                appNames[path] = name
                return name
            }
        }
        return nil
    }

    /// iOS keeps the owning app's bundle ID next to each app container.
    private static func containerAppName(for url: URL) -> String? {
        guard let bundleID = containerBundleID(for: url), let last = bundleID.split(separator: ".").last else { return nil }
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    static func containerBundleID(for url: URL) -> String? {
        let metadata = url.deletingLastPathComponent()
            .appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let data = try? Data(contentsOf: metadata),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["MCMMetadataIdentifier"] as? String else { return nil }
        return bundleID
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
                if locations[existing].name == "Documents", let name = Self.appName(for: url) {
                    locations[existing].name = name
                }
            } else {
                let path = url.standardizedFileURL.path
                let name = StorageKind.isOnMyIPhoneRoot(path) ? "On My iPhone"
                    : StorageKind.isOtherAppFolder(path) ? (Self.appName(for: url) ?? url.lastPathComponent)
                    : url.lastPathComponent
                locations.append(Location(name: name, bookmark: bookmark))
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
