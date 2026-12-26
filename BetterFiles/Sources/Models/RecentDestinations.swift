import Foundation

/// The last places something was copied or moved to, for one-tap saving.
struct RecentDestination: Codable, Hashable, Identifiable {
    enum Place: Codable, Hashable {
        case location(UUID)
        case appFolder
        case server(UUID)
    }

    var place: Place
    /// Below the location's root, or the full path on a server.
    var path: String
    var name: String

    var id: String { "\(place)|\(path)" }

    private static let key = "recentDestinations.v1"

    static func all() -> [RecentDestination] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RecentDestination].self, from: data)) ?? []
    }

    static func add(_ destination: RecentDestination) {
        let list = [destination] + all().filter { $0.id != destination.id }
        if let data = try? JSONEncoder().encode(Array(list.prefix(6))) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func add(folder: URL, root: URL, store: LocationStore) {
        let place: Place
        if root.path == store.appFolder.path {
            place = .appFolder
        } else if let location = store.locations.first(where: { store.url(for: $0)?.path == root.path }) {
            place = .location(location.id)
        } else {
            return
        }
        let path = folder.path.hasPrefix(root.path) ? String(folder.path.dropFirst(root.path.count)) : ""
        add(RecentDestination(place: place, path: path, name: store.shownName(of: folder)))
    }

    /// The folder and its root, if it's still there.
    func folder(in store: LocationStore) -> (folder: URL, root: URL)? {
        let root: URL
        switch place {
        case .appFolder: root = store.appFolder
        case .location(let id):
            guard let location = store.locations.first(where: { $0.id == id }), let url = store.url(for: location) else { return nil }
            root = url
        case .server: return nil
        }
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let folder = trimmed.isEmpty ? root : root.appendingPathComponent(trimmed, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return (folder, root)
    }
}
