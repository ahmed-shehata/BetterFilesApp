import CSMB2
import Foundation

/// A connection to an SMB server (a Mac, Windows PC or NAS), over libsmb2.
///
/// Paths start with the shared folder: "/Media/Films/a.mkv". The top, "/", lists
/// the shared folders. Each one needs a connection of its own, made when it's
/// first used.
final class SMBClient: RemoteClient, @unchecked Sendable {
    let homePath = "/"

    private let host: String
    private let port: UInt16
    private let domain: String
    private let user: String
    private let password: String

    // `lock` guards these: abort() comes from another thread.
    private let lock = NSLock()
    private var connections: [String: OpaquePointer] = [:]
    private var aborted = false

    private var lastUsed = Date.distantPast

    /// Where the server lists its shared folders. Also used to check the login.
    private static let listShare = "IPC$"
    /// Requests grow up to this while the network keeps up.
    private static let maxRequest = 4 * 1024 * 1024
    private static let minRequest = 64 * 1024

    /// `user` can include a domain, as in `OFFICE\me`.
    init(host: String, port: UInt16, user: String, password: String) {
        self.host = host
        self.port = port
        let parts = user.split(separator: "\\", maxSplits: 1).map(String.init)
        domain = parts.count == 2 ? parts[0] : ""
        let name = parts.last ?? ""
        self.user = name.isEmpty ? "guest" : name
        self.password = password
    }

    deinit { disconnect() }

    // MARK: - Connecting

    func connect() throws {
        disconnect()
        do {
            _ = try connection(to: Self.listShare)
        } catch let error as RemoteError where error.isRefusal {
            // Logged in, but not allowed to list. A shared folder may still open.
        }
    }

    func disconnect() {
        lock.withLock {
            connections.values.forEach(bf_smb_free)
            connections = [:]
        }
    }

    func abort() {
        lock.withLock {
            aborted = true
            connections.values.forEach(bf_smb_abort)
        }
    }

    func ensureConnected() throws {
        try checkAborted()
        let open = lock.withLock { connections }
        if !open.isEmpty {
            if Date().timeIntervalSince(lastUsed) < 15, open.values.allSatisfy(bf_smb_is_connected) { return }
            // Forget the ones that died. They're opened again when needed.
            for (share, smb) in open where bf_smb_echo(smb, 5) != 0 { drop(share) }
            try checkAborted()
            if lock.withLock({ !connections.isEmpty }) {
                lastUsed = Date()
                return
            }
        }
        try connect()
    }

    private func drop(_ share: String) {
        lock.withLock { if let smb = connections.removeValue(forKey: share) { bf_smb_free(smb) } }
    }

    private func checkAborted() throws {
        if lock.withLock({ aborted }) { throw CancellationError() }
    }

    private func connection(to share: String) throws -> OpaquePointer {
        let key = share.lowercased()
        if let open = lock.withLock({ connections[key] }) {
            if bf_smb_is_connected(open) { return open }
            drop(key)
        }
        guard let smb = bf_smb_new() else { throw RemoteError.connectionLost }
        do {
            try lock.withLock {
                if aborted { throw CancellationError() }
                connections[key] = smb
            }
        } catch {
            bf_smb_free(smb)
            throw error
        }
        let address = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        // While iOS shows its "local network" question, connections fail as
        // unreachable. Give the user a moment to answer it.
        let deadline = Date().addingTimeInterval(8)
        while true {
            let result = bf_smb_connect(smb, address, share, domain, user, password)
            if result == 0 { break }
            let error = failure(smb, result, share: share)
            if case RemoteError.unreachable = error, Date() < deadline {
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            drop(key)
            throw error
        }
        lastUsed = Date()
        return smb
    }

    // MARK: - Errors

    @discardableResult
    private func check(_ result: Int32, _ smb: OpaquePointer) throws -> Int32 {
        guard result >= 0 else { throw failure(smb, result) }
        lastUsed = Date()
        return result
    }

    private func failure(_ smb: OpaquePointer, _ result: Int32, share: String? = nil) -> Error {
        switch result {
        case BF_SMB_ABORTED: return CancellationError()
        case BF_SMB_LOST: return RemoteError.connectionLost
        case BF_SMB_UNREACHABLE:
            let message = String(cString: bf_smb_message(smb))
            let code = bf_smb_errno(smb)
            if message.hasPrefix("Invalid address") {
                return RemoteError.cannotConnect("No device called \(host) was found. Check the name, and that Tailscale is connected if it's a Tailscale name.")
            }
            switch code {
            case ECONNREFUSED:
                return RemoteError.cannotConnect("\(host) is there, but nothing answers on port \(port). Check that file sharing is turned on.")
            case ECONNRESET, EPIPE, ENOTCONN, 0:
                return RemoteError.cannotConnect("\(host) closed the connection. It may only support SMB 1, which is too old and unsafe to use.")
            default: return RemoteError.unreachable(host)
            }
        default: return refusal(smb, bf_smb_status(smb), String(cString: bf_smb_message(smb)), share: share)
        }
    }

    private func refusal(_ smb: OpaquePointer, _ status: UInt32, _ message: String, share: String?) -> RemoteError {
        switch status {
        case 0xC000_006D, 0xC000_006A, 0xC000_0064: 
            let kerberos = String(cString: bf_smb_kerberos_problem(smb))
            guard !kerberos.isEmpty else { return .loginFailed("Wrong user name or password.") }
            return .loginFailed("Wrong user name or password. Use the short account name, like the name of its home folder. (\(kerberos))")
        case 0xC000_006E, 0xC000_006F, 0xC000_015B: return .loginFailed("This account isn't allowed to connect. It may need a password.")
        case 0xC000_0071, 0xC000_0224: return .loginFailed("The password has expired.")
        case 0xC000_0072: return .loginFailed("This account is turned off.")
        case 0xC000_0234: return .loginFailed("This account is locked after too many wrong passwords.")
        case 0xC000_0022, 0xC000_00CA:
            return .failed(share.map { "You don't have permission to open “\($0)”." } ?? "You don't have permission to do that on this server.")
        case 0xC000_00CC: return .failed("The server doesn't share a folder called “\(share ?? "")”.")
        case 0xC000_0034, 0xC000_003A, 0xC000_000F: return .failed("It's no longer on the server.")
        case 0xC000_0035: return .failed("That name is already taken.")
        // Often just the connection that dropped a moment ago, so it's worth another try.
        case 0xC000_0043, 0xC000_0054, 0xC000_0056: return .refused(450, "The file is being used.")
        case 0xC000_007F, 0xC000_0044: return .failed("The server's disk is full.")
        case 0xC000_0033: return .failed("Names on this server can't contain \\ : * ? \" < > or |, or end in a dot or space.")
        case 0xC000_0101: return .failed("The folder isn't empty.")
        case 0xC000_00A2: return .failed("This shared folder is read-only.")
        default: return .refused(550, message.isEmpty ? "Error \(String(status, radix: 16))" : message)
        }
    }

    // MARK: - Files and folders

    /// Splits "/Media/Films/a.mkv" into its shared folder and "Films/a.mkv".
    private func open(_ path: String, needsItem: Bool = true) throws -> (smb: OpaquePointer, path: String) {
        // ":" and "\" mean something else to the server.
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.contains(where: { $0 == ".." || $0 == "." || $0.contains(":") || $0.contains("\\") || $0.contains("\0") }) else {
            throw RemoteError.badName
        }
        guard let share = parts.first, !needsItem || parts.count > 1 else {
            throw RemoteError.failed("This only works inside one of the server's shared folders.")
        }
        return (try connection(to: share), parts.dropFirst().joined(separator: "/"))
    }

    private final class Entries { var all: [RemoteEntry] = [] }

    private static let collect: bf_smb_entry = { context, name, info in
        guard let context, let name, let info = info?.pointee else { return }
        let text = String(cString: name)
        guard text != ".", text != "..", !text.contains("/"), !text.contains("\\") else { return }
        Unmanaged<Entries>.fromOpaque(context).takeUnretainedValue().all.append(RemoteEntry(
            name: text, isDirectory: info.is_directory, isLink: info.is_link,
            size: info.is_directory ? nil : Int64(clamping: info.size),
            modified: info.modified > 0 ? Date(timeIntervalSince1970: info.modified) : nil
        ))
    }

    func list(_ path: String, findLinks: Bool) throws -> [RemoteEntry] {
        let entries = Entries()
        let context = Unmanaged.passUnretained(entries).toOpaque()
        if path.split(separator: "/").isEmpty {
            do {
                let smb = try connection(to: Self.listShare)
                try check(bf_smb_list_shares(smb, Self.collect, context), smb)
            } catch let error as RemoteError where error.isRefusal {
                throw RemoteError.failed("This server doesn't list its shared folders. Edit it and put the folder's name in Start Folder, like /Media.")
            }
            return entries.all.filter { !$0.name.hasSuffix("$") }
        }
        let (smb, inside) = try open(path, needsItem: false)
        try check(bf_smb_list(smb, inside, Self.collect, context), smb)
        return entries.all
    }

    func size(_ path: String) throws -> Int64? {
        let (smb, inside) = try open(path)
        var info = bf_smb_info()
        let result = bf_smb_stat(smb, inside, &info)
        if result == BF_SMB_REFUSED { return nil }
        try check(result, smb)
        return info.is_directory ? nil : Int64(clamping: info.size)
    }

    func sizes(of names: [String], in folder: String) throws -> [String: Int64]? {
        try names.reduce(into: [:]) { sizes, name in sizes[name] = try size(RemotePath.join(folder, name)) }
    }

    func makeFolder(_ path: String) throws {
        let (smb, inside) = try open(path)
        try check(bf_smb_make_folder(smb, inside), smb)
    }

    func deleteFile(_ path: String) throws {
        let (smb, inside) = try open(path)
        try check(bf_smb_delete_file(smb, inside), smb)
    }

    func deleteEmptyFolder(_ path: String) throws {
        let (smb, inside) = try open(path)
        try check(bf_smb_delete_folder(smb, inside), smb)
    }

    func rename(_ path: String, to newPath: String) throws {
        let (smb, old) = try open(path)
        let (other, new) = try open(newPath)
        guard smb == other else { throw RemoteError.failed("Files can't be moved between shared folders this way.") }
        try check(bf_smb_rename(smb, old, new), smb)
    }

    /// Each shared folder is a place of its own.
    func canRename(_ path: String, to newPath: String) -> Bool {
        path.split(separator: "/").first?.lowercased() == newPath.split(separator: "/").first?.lowercased()
    }

    func setModified(_ path: String, _ date: Date) throws {
        let (smb, inside) = try open(path)
        try check(bf_smb_set_modified(smb, inside, date.timeIntervalSince1970), smb)
    }

    // MARK: - Transfers

    /// Bigger requests are faster but slower to stop and report progress, so
    /// aim for a few a second.
    private static func nextRequest(_ size: Int, took: TimeInterval) -> Int {
        if took < 0.25 { return min(size * 2, maxRequest) }
        return took > 1.5 ? max(size / 2, minRequest) : size
    }

    func download(_ path: String, from offset: Int64, start: (Int64) throws -> Void,
                  chunk: (UnsafeRawBufferPointer) throws -> Void) throws {
        let (smb, inside) = try open(path)
        try check(bf_smb_open_for_reading(smb, inside), smb)
        defer { bf_smb_close(smb) }
        try start(offset)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.maxRequest, alignment: 16)
        defer { buffer.deallocate() }
        var position = UInt64(offset)
        var request = 4 * Self.minRequest
        while true {
            let began = Date()
            let count = bf_smb_read(smb, buffer.baseAddress, UInt32(request), position)
            if count == 0 { break }
            try check(Int32(clamping: count), smb)
            try chunk(UnsafeRawBufferPointer(rebasing: buffer[..<Int(count)]))
            position += UInt64(count)
            request = Self.nextRequest(request, took: Date().timeIntervalSince(began))
        }
    }

    func upload(_ path: String, from offset: Int64, start: (Int64) throws -> Void,
                next: (UnsafeMutableRawBufferPointer) throws -> Int, sent: (Int) -> Void) throws {
        let (smb, inside) = try open(path)
        try check(bf_smb_open_for_writing(smb, inside, offset == 0), smb)
        defer { bf_smb_close(smb) }
        try start(offset)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.maxRequest, alignment: 16)
        defer { buffer.deallocate() }
        var position = UInt64(offset)
        var request = 4 * Self.minRequest
        while true {
            try checkAborted()
            let count = try next(UnsafeMutableRawBufferPointer(rebasing: buffer[..<request]))
            if count == 0 { break }
            let began = Date()
            // One write at a time, so a file that stops half way never has gaps
            // and can be resumed from its size.
            var done = 0
            while done < count {
                let written = bf_smb_write(smb, buffer.baseAddress! + done, UInt32(count - done), position)
                try check(Int32(clamping: written), smb)
                guard written > 0 else { throw RemoteError.connectionLost }
                done += Int(written)
                position += UInt64(written)
                sent(Int(written))
            }
            request = Self.nextRequest(request, took: Date().timeIntervalSince(began))
        }
        // Not every server can do this, which is fine.
        let flushed = bf_smb_flush(smb)
        if flushed != BF_SMB_REFUSED || bf_smb_status(smb) == 0xC000_007F { try check(flushed, smb) }
    }
}
