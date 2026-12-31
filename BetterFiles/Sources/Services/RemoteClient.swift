import Foundation

/// A connection to a server. Every call blocks, so use it off the main thread
/// and from one thread at a time. Only `abort()` may be called from elsewhere.
protocol RemoteClient: AnyObject, Sendable {
    /// The folder to start in when none is set. Known once connected.
    var homePath: String { get }

    func connect() throws
    func disconnect()
    /// Stops whatever is running, from any thread. The client can't be used again.
    func abort()
    /// Reconnects if the server has dropped an idle connection.
    func ensureConnected() throws
    /// How the connection is doing, for the log. No names or addresses. Call it
    /// from the thread that uses the client.
    var details: String { get }

    /// `findLinks` makes sure links are marked, which is needed before going
    /// through a tree: a link could loop, or lead to files elsewhere.
    func list(_ path: String, findLinks: Bool) throws -> [RemoteEntry]
    func size(_ path: String) throws -> Int64?
    /// The sizes a listing left out. Nil if the server can't tell.
    func sizes(of names: [String], in folder: String) throws -> [String: Int64]?
    func makeFolder(_ path: String) throws
    func deleteFile(_ path: String) throws
    func deleteEmptyFolder(_ path: String) throws
    func rename(_ path: String, to newPath: String) throws
    /// False if these are in different places that can't be moved between by renaming.
    func canRename(_ path: String, to newPath: String) -> Bool
    func setModified(_ path: String, _ date: Date) throws
    /// How far the server's dates are from UTC. They're already corrected for it.
    var clockOffset: TimeInterval { get }

    /// Downloads from `offset` to the end, handing over each chunk as it arrives.
    /// Calls `start` with the offset it really started from (0 if the server can't resume).
    func download(_ path: String, from offset: Int64, start: (Int64) throws -> Void,
                  chunk: (UnsafeRawBufferPointer) throws -> Void) throws
    /// Uploads whatever `next` provides until it returns 0.
    func upload(_ path: String, from offset: Int64, start: (Int64) throws -> Void,
                next: (UnsafeMutableRawBufferPointer) throws -> Int, sent: (Int) -> Void) throws
}

extension RemoteClient {
    func list(_ path: String) throws -> [RemoteEntry] { try list(path, findLinks: false) }
    func canRename(_ path: String, to newPath: String) -> Bool { true }
    var clockOffset: TimeInterval { 0 }

    /// Deletes a file, or a folder with everything in it. Links are removed, not followed.
    func deleteTree(_ path: String, entry: RemoteEntry, depth: Int = 0) throws {
        guard entry.isDirectory, !entry.isLink else { return try deleteFile(path) }
        guard depth < RemotePath.maxDepth else { throw RemoteError.tooDeep }
        for child in try list(path, findLinks: true) {
            try deleteTree(RemotePath.join(path, child.name), entry: child, depth: depth + 1)
        }
        try deleteEmptyFolder(path)
    }

    /// Reads up to `limit` bytes from the start of a file into memory. Stops early,
    /// returning nil, once `isWanted` rejects what has arrived so far.
    func readStart(of path: String, limit: Int, isWanted: (Data) -> Bool) throws -> (data: Data, isWhole: Bool)? {
        var result = Data()
        do {
            try download(path, from: 0, start: { _ in }) { chunk in
                result.append(contentsOf: chunk)
                if result.count > limit || !isWanted(result) { throw Enough() }
            }
        } catch is Enough {}
        guard isWanted(result) else { return nil }
        return (Data(result.prefix(limit)), result.count <= limit)
    }
}

/// Stops a download early on purpose.
private struct Enough: Error {}

/// What the system knows about a connection, to find out why one is slow.
enum SocketDetails {
    static func text(_ fd: Int32) -> String {
        var info = tcp_connection_info()
        var size = socklen_t(MemoryLayout<tcp_connection_info>.size)
        guard fd >= 0, getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &size) == 0 else { return "No statistics" }
        return "\(kind(fd)), round trip \(info.tcpi_srtt) ms (now \(info.tcpi_rttcur) ms), segments \(info.tcpi_maxseg) bytes, "
            + "receive window \(info.tcpi_rcv_wnd / 1024) KB, send window \(info.tcpi_snd_wnd / 1024) KB, congestion window \(info.tcpi_snd_cwnd / 1024) KB, "
            + "received \(info.tcpi_rxbytes / 1024) KB (\(info.tcpi_rxoutoforderbytes / 1024) KB out of order), "
            + "sent \(info.tcpi_txbytes / 1024) KB (\(info.tcpi_txretransmitbytes / 1024) KB again)"
    }

    /// Only the kind of address, never the address.
    private static func kind(_ fd: Int32) -> String {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(fd, $0, &length) == 0 ? getnameinfo($0, length, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) : -1
            }
        }
        guard result == 0 else { return "Unknown address" }
        var text = String(cString: name).lowercased()
        if text.hasPrefix("::ffff:") { text.removeFirst(7) }
        if text.hasPrefix("fd7a:115c:a1e0:") { return "Tailscale (IPv6)" }
        if text.contains(":") { return text.hasPrefix("fe80") || text.hasPrefix("fc") || text.hasPrefix("fd") ? "Local network (IPv6)" : text == "::1" ? "This device" : "Internet (IPv6)" }
        let parts = text.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return "Unknown address" }
        switch (parts[0], parts[1]) {
        case (127, _): return "This device"
        case (100, 64...127): return "Tailscale"
        case (10, _), (192, 168), (172, 16...31), (169, 254): return "Local network"
        default: return "Internet"
        }
    }
}

struct RemoteEntry: Hashable, Sendable {
    var name: String
    var isDirectory: Bool
    var isLink = false
    var size: Int64?
    var modified: Date?
}

/// Paths on a server. They always use "/".
enum RemotePath {
    static let maxDepth = 100

    static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    static func parent(_ path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// Whether `path` is `folder` or somewhere inside it. Ignores case, because many servers do.
    static func isSame(_ path: String, orInside folder: String) -> Bool {
        let path = parts(path), folder = parts(folder)
        return path.starts(with: folder)
    }

    static func isSame(_ one: String, as other: String) -> Bool { parts(one) == parts(other) }

    private static func parts(_ path: String) -> [String] { path.split(separator: "/").map { $0.lowercased() } }
}

enum RemoteError: LocalizedError {
    case cannotConnect(String)
    case unreachable(String)
    case timedOut
    case connectionLost
    case loginFailed(String)
    case needsEncryption
    case refused(Int, String)
    /// The server said no, for a reason that's already explained in full.
    case failed(String)
    case badReply
    case badName
    case sizeMismatch(expected: Int64, actual: Int64)
    case serverRemoved
    case tooDeep

    var errorDescription: String? {
        switch self {
        case .cannotConnect(let reason): "Couldn't connect: \(reason)"
        case .unreachable(let host):
            "Couldn't reach \(host). Check the address and that you're on the same network. If iOS asked about your local network, tap Allow and try again (Settings › Apps › BetterFiles › Local Network)."
        case .timedOut: "The server took too long to answer."
        case .connectionLost: "The connection to the server was lost."
        case .loginFailed(let reply): "The server didn't accept the user name or password. It said: \(reply)"
        case .needsEncryption: "This server only accepts encrypted connections (FTPS), which BetterFiles doesn't support yet."
        case .refused(_, let reply): "The server said: \(reply)"
        case .failed(let reason): reason
        case .badReply: "The server sent a reply BetterFiles doesn't understand. Check that this is the right kind of server (SFTP is different from FTP)."
        case .badName: "That name can't be used on this server."
        case .sizeMismatch(let expected, let actual):
            "The copy is \(actual) bytes but the original is \(expected), so it wasn't accepted."
        case .serverRemoved: "This server is no longer saved in BetterFiles."
        case .tooDeep: "The folders are nested too deeply to copy."
        }
    }

    var isLoginFailure: Bool { if case .loginFailed = self { true } else { false } }
    var isRefusal: Bool { switch self { case .refused, .failed: true; default: false } }

    /// "Try again later" replies. 452 is a full disk, which waiting won't fix.
    var isTemporaryRefusal: Bool {
        if case .refused(let code, _) = self { (400..<500).contains(code) && code != 452 && !isConnectionLoss } else { false }
    }

    /// For the transfer log: what happened, without any names.
    var kind: String {
        switch self {
        case .cannotConnect: "can't connect"
        case .unreachable: "unreachable"
        case .timedOut: "timed out"
        case .connectionLost: "closed"
        case .refused(let code, _): "server said \(code)"
        case .loginFailed: "login refused"
        default: "other"
        }
    }

    /// Worth reconnecting and carrying on, as opposed to an answer from the server.
    var isConnectionLoss: Bool {
        switch self {
        case .cannotConnect, .unreachable, .timedOut, .connectionLost: true
        case .refused(let code, _): code == 421 || code == 425 || code == 426
        default: false
        }
    }
}
