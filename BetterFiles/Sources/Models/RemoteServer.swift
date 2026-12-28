import Foundation
import Observation
import Security

/// A saved server. The password is kept in the Keychain, not here.
struct RemoteServer: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case ftp, smb
        var id: String { rawValue }
        var title: String { rawValue.uppercased() }
        var defaultPort: UInt16 { self == .ftp ? 21 : 445 }
    }

    var id = UUID()
    var name: String
    var host: String
    var port: UInt16 = 21
    /// Empty for a guest (anonymous) connection.
    var user = ""
    /// Folder to open first. Empty means wherever the server starts.
    var startPath = ""
    /// Missing for servers saved before there was a choice, which are all FTP.
    private var savedKind: Kind?

    var kind: Kind { savedKind ?? .ftp }

    init(kind: Kind, name: String, host: String, port: UInt16, user: String = "", startPath: String = "") {
        savedKind = kind
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.startPath = startPath
    }

    var title: String { name.isEmpty ? host : name }

    var subtitle: String {
        let address = port == kind.defaultPort ? host : "\(host):\(port)"
        let who = user.isEmpty ? "\(address) · Guest" : "\(user)@\(address)"
        return kind == .smb ? "\(who) · SMB" : who
    }

    /// The top of an SMB server only holds its shared folders. Files and
    /// folders can't be added, renamed or deleted there.
    func isListOfShares(_ path: String) -> Bool { kind == .smb && path == "/" }

    func client(password: String) -> RemoteClient {
        switch kind {
        case .ftp: FTPClient(host: host, port: port, user: user, password: password)
        case .smb: SMBClient(host: host, port: port, user: user, password: password)
        }
    }

    struct Address {
        /// Nil if the address doesn't say.
        var kind: Kind?
        var host: String
        var port: UInt16?
        var user: String?
        var password: String?
        var path: String?
    }

    /// Fills in the details from a pasted address such as
    /// `ftp://me:secret@192.168.1.20:2121/games`, `smb://nas/Media`,
    /// `\\nas\Media` or `192.168.1.20:2121`.
    static func parse(_ text: String) -> Address? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\\\\") {
            trimmed = "smb://" + trimmed.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
        }
        let isPlainIPv6 = !trimmed.contains("/") && trimmed.filter { $0 == ":" }.count > 1 && !trimmed.contains("[") && !trimmed.contains("@")
        if isPlainIPv6 { return Address(host: trimmed) }
        let hasScheme = trimmed.contains("://")
        guard !trimmed.isEmpty,
              let parts = URLComponents(string: hasScheme ? trimmed : "ftp://" + trimmed),
              let kind = Kind(rawValue: parts.scheme?.lowercased() ?? ""), var host = parts.host, !host.isEmpty else { return nil }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let port = parts.port, UInt16(exactly: port) == nil || port == 0 { return nil }
        let path = parts.path.isEmpty || parts.path == "/" ? nil : parts.path
        return Address(kind: hasScheme ? kind : nil, host: host, port: parts.port.flatMap { UInt16(exactly: $0) },
                       user: parts.user, password: parts.password, path: path)
    }
}

/// A folder on a server, listed in the sidebar to open directly.
struct RemoteFavorite: Identifiable, Codable, Hashable {
    var id = UUID()
    let serverID: UUID
    var path: String
    var name: String { path == "/" ? "Top Folder" : RemotePath.name(path) }
}

/// The saved servers.
@Observable
final class RemoteServerStore {
    private(set) var servers: [RemoteServer] = []
    private(set) var favorites: [RemoteFavorite] = [] {
        didSet { if let data = try? JSONEncoder().encode(favorites) { UserDefaults.standard.set(data, forKey: Self.favoritesKey) } }
    }
    private static let favoritesKey = "ftpFavorites.v1"

    /// Where each server without a start folder begins, once it has said so.
    @ObservationIgnored var homeFolders: [UUID: String] = [:]

    /// One browsing connection per server, shared by every folder on screen.
    @ObservationIgnored private var sessions: [UUID: RemoteSession] = [:]
    private static let key = "ftpServers.v1"

    init() {
        servers = Self.saved()
        if let data = UserDefaults.standard.data(forKey: Self.favoritesKey),
           let saved = try? JSONDecoder().decode([RemoteFavorite].self, from: data) {
            favorites = saved.filter { favorite in servers.contains { $0.id == favorite.serverID } }
        }
    }

    // MARK: - Favorites

    func favorite(_ path: String, on server: RemoteServer) -> RemoteFavorite? {
        favorites.first { $0.serverID == server.id && $0.path == path }
    }

    func toggleFavorite(_ path: String, on server: RemoteServer) {
        if let favorite = favorite(path, on: server) {
            removeFavorite(favorite)
        } else {
            favorites.append(RemoteFavorite(serverID: server.id, path: path))
        }
    }

    func removeFavorite(_ favorite: RemoteFavorite) { favorites.removeAll { $0.id == favorite.id } }

    func moveFavorites(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { favorites[$0] }
        let target = destination - source.filter { $0 < destination }.count
        var list = favorites.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        list.insert(contentsOf: moving, at: target)
        favorites = list
    }

    /// Follows a folder renamed here, including favorites inside it.
    func folderRenamed(_ path: String, to newPath: String, on server: RemoteServer) {
        favorites = favorites.map { favorite in
            guard favorite.serverID == server.id, favorite.path == path || favorite.path.hasPrefix(path + "/") else { return favorite }
            var favorite = favorite
            favorite.path = newPath + favorite.path.dropFirst(path.count)
            return favorite
        }
    }

    /// Updates favorites after a move away from a server.
    func filesMoved(_ job: TransferJob) {
        guard let server = job.remoteSource.flatMap(server) else { return }
        for item in job.items where item.state == .done {
            switch item.kind {
            case .rename: folderRenamed(item.source, to: item.destination, on: server)
            case .directory: favorites.removeAll { $0.serverID == server.id && $0.path == item.source }
            case .file: break
            }
        }
    }

    /// Drops favorites that were just deleted from the server.
    func foldersDeleted(_ paths: [String], on server: RemoteServer) {
        favorites.removeAll { favorite in
            favorite.serverID == server.id && paths.contains { favorite.path == $0 || favorite.path.hasPrefix($0 + "/") }
        }
    }

    // MARK: - Servers

    func server(_ id: UUID) -> RemoteServer? { servers.first { $0.id == id } }

    func session(for server: RemoteServer) -> RemoteSession {
        if let session = sessions[server.id] { return session }
        let session = RemoteSession(server.client(password: Passwords.get(server.id)))
        sessions[server.id] = session
        return session
    }

    /// Adds or updates a server.
    func save(_ server: RemoteServer, password: String) throws {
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

    func remove(_ server: RemoteServer) {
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

    private static func saved() -> [RemoteServer] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RemoteServer].self, from: data)) ?? []
    }

    /// A new connection to a saved server, for transfers (which can resume after a relaunch).
    static func client(for id: UUID?) -> RemoteClient? {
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
final class RemoteSession: @unchecked Sendable {
    private let client: RemoteClient
    private let queue = DispatchQueue(label: "server.session", qos: .userInitiated)

    init(_ client: RemoteClient) { self.client = client }

    /// Connects first if needed, including when the server closed an idle connection.
    func run<T: Sendable>(_ body: @escaping @Sendable (RemoteClient) throws -> T) async throws -> T {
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
