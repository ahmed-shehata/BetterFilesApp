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
        guard let (place, path) = store.place(of: folder, root: root) else { return }
        add(RecentDestination(place: place, path: path, name: store.shownName(of: folder)))
    }

    /// The folder and its root, if it's still there.
    func folder(in store: LocationStore) -> (folder: URL, root: URL)? {
        guard let (folder, root) = store.folder(at: place, path: path) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return (folder, root)
    }
}
