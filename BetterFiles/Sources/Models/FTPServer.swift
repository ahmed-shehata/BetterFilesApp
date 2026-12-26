import Foundation
import Observation
import Security

/// A saved FTP server. The password is kept in the Keychain, not here.
struct FTPServer: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: UInt16 = 21
    /// Empty for a guest (anonymous) connection.
    var user = ""
    /// Folder to open first. Empty means wherever the server starts.
    var startPath = ""

    var title: String { name.isEmpty ? host : name }

    var subtitle: String {
        let address = port == 21 ? host : "\(host):\(port)"
        return user.isEmpty ? "\(address) · Guest" : "\(user)@\(address)"
    }

    func client(password: String) -> FTPClient {
        FTPClient(host: host, port: port, user: user, password: password)
    }

    /// Fills in the details from a pasted address such as
    /// `ftp://me:secret@192.168.1.20:2121/games` or `192.168.1.20:2121`.
    static func parse(_ text: String) -> (host: String, port: UInt16?, user: String?, password: String?, path: String?)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPlainIPv6 = !trimmed.contains("/") && trimmed.filter { $0 == ":" }.count > 1 && !trimmed.contains("[") && !trimmed.contains("@")
        if isPlainIPv6 { return (trimmed, nil, nil, nil, nil) }
        guard !trimmed.isEmpty,
              let parts = URLComponents(string: trimmed.contains("://") ? trimmed : "ftp://" + trimmed),
              parts.scheme?.lowercased() == "ftp", var host = parts.host, !host.isEmpty else { return nil }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let port = parts.port, UInt16(exactly: port) == nil || port == 0 { return nil }
        let path = parts.path.isEmpty || parts.path == "/" ? nil : parts.path
        return (host, parts.port.flatMap { UInt16(exactly: $0) }, parts.user, parts.password, path)
    }
}

/// A folder on a server, listed in the sidebar to open directly.
struct FTPFavorite: Identifiable, Codable, Hashable {
    var id = UUID()
    let serverID: UUID
    var path: String
    var name: String { path == "/" ? "Top Folder" : FTPClient.name(path) }
}

/// The saved servers.
@Observable
final class FTPServerStore {
    private(set) var servers: [FTPServer] = []
    private(set) var favorites: [FTPFavorite] = [] {
        didSet { if let data = try? JSONEncoder().encode(favorites) { UserDefaults.standard.set(data, forKey: Self.favoritesKey) } }
    }
    private static let favoritesKey = "ftpFavorites.v1"

    /// Where each server without a start folder begins, once it has said so.
    @ObservationIgnored var homeFolders: [UUID: String] = [:]

    /// One browsing connection per server, shared by every folder on screen.
    @ObservationIgnored private var sessions: [UUID: FTPSession] = [:]
    private static let key = "ftpServers.v1"

    init() {
        servers = Self.saved()
        if let data = UserDefaults.standard.data(forKey: Self.favoritesKey),
           let saved = try? JSONDecoder().decode([FTPFavorite].self, from: data) {
            favorites = saved.filter { favorite in servers.contains { $0.id == favorite.serverID } }
        }
    }

    // MARK: - Favorites

    func favorite(_ path: String, on server: FTPServer) -> FTPFavorite? {
        favorites.first { $0.serverID == server.id && $0.path == path }
    }

    func toggleFavorite(_ path: String, on server: FTPServer) {
        if let favorite = favorite(path, on: server) {
            removeFavorite(favorite)
        } else {
            favorites.append(FTPFavorite(serverID: server.id, path: path))
        }
    }

    func removeFavorite(_ favorite: FTPFavorite) { favorites.removeAll { $0.id == favorite.id } }

    func moveFavorites(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { favorites[$0] }
        let target = destination - source.filter { $0 < destination }.count
        var list = favorites.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        list.insert(contentsOf: moving, at: target)
        favorites = list
    }

    /// Follows a folder renamed here, including favorites inside it.
    func folderRenamed(_ path: String, to newPath: String, on server: FTPServer) {
        favorites = favorites.map { favorite in
            guard favorite.serverID == server.id, favorite.path == path || favorite.path.hasPrefix(path + "/") else { return favorite }
            var favorite = favorite
            favorite.path = newPath + favorite.path.dropFirst(path.count)
            return favorite
        }
    }

    /// Drops favorites that were just deleted from the server.
    func foldersDeleted(_ paths: [String], on server: FTPServer) {
        favorites.removeAll { favorite in
            favorite.serverID == server.id && paths.contains { favorite.path == $0 || favorite.path.hasPrefix($0 + "/") }
        }
    }

    // MARK: - Servers

    func server(_ id: UUID) -> FTPServer? { servers.first { $0.id == id } }

    func session(for server: FTPServer) -> FTPSession {
        if let session = sessions[server.id] { return session }
        let session = FTPSession(server.client(password: Passwords.get(server.id)))
        sessions[server.id] = session
        return session
    }

    /// Adds or updates a server.
    func save(_ server: FTPServer, password: String) throws {
        try Passwords.set(password, for: server.id)
        homeFolders[server.id] = nil
        sessions.removeValue(forKey: server.id)?.close()
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
        store()
    }

    func remove(_ server: FTPServer) {
        servers.removeAll { $0.id == server.id }
        favorites.removeAll { $0.serverID == server.id }
        sessions.removeValue(forKey: server.id)?.close()
        try? Passwords.set("", for: server.id)
        store()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { servers[$0] }
        let target = destination - source.filter { $0 < destination }.count
        servers = servers.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        servers.insert(contentsOf: moving, at: target)
        store()
    }

    private func store() {
        if let data = try? JSONEncoder().encode(servers) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    private static func saved() -> [FTPServer] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([FTPServer].self, from: data)) ?? []
    }

    /// A new connection to a saved server, for transfers (which can resume after a relaunch).
    static func client(for id: UUID?) -> FTPClient? {
        guard let id, let server = saved().first(where: { $0.id == id }) else { return nil }
        return server.client(password: Passwords.get(id))
    }

    enum Passwords {
        private static func query(_ id: UUID) -> [CFString: Any] {
            [kSecClass: kSecClassGenericPassword,
             kSecAttrService: "\(Bundle.main.bundleIdentifier ?? "BetterFiles").ftp",
             kSecAttrAccount: id.uuidString]
        }

        static func get(_ id: UUID) -> String {
            var query = query(id)
            query[kSecReturnData] = true
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
            return String(decoding: data, as: UTF8.self)
        }

        static func set(_ password: String, for id: UUID) throws {
            let base = query(id)
            SecItemDelete(base as CFDictionary)
            guard !password.isEmpty else { return }
            var item = base
            item[kSecValueData] = Data(password.utf8)
            // Readable while locked, so a transfer can reconnect in the background.
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                    NSLocalizedDescriptionKey: "The password couldn't be saved to the Keychain (\(status)).",
                ])
            }
        }
    }
}

/// Runs one connection's work in order on its own thread, away from the UI.
final class FTPSession: @unchecked Sendable {
    private let client: FTPClient
    private let queue = DispatchQueue(label: "ftp.session", qos: .userInitiated)

    init(_ client: FTPClient) { self.client = client }

    /// Connects first if needed, including when the server closed an idle connection.
    func run<T: Sendable>(_ body: @escaping @Sendable (FTPClient) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [client] in
                continuation.resume(with: Result {
                    try client.ensureConnected()
                    return try body(client)
                })
            }
        }
    }

    func close() { client.abort() }
}
