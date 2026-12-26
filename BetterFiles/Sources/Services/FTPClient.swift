import Foundation

enum FTPError: LocalizedError {
    case cannotConnect(String)
    case unreachable(String)
    case timedOut
    case connectionLost
    case loginFailed(String)
    case needsEncryption
    case refused(Int, String)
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
        case .badReply: "The server sent a reply BetterFiles doesn't understand. Check that this is an FTP server (SFTP is different)."
        case .badName: "That name can't be used on an FTP server."
        case .sizeMismatch(let expected, let actual):
            "The copy is \(actual) bytes but the original is \(expected), so it wasn't accepted."
        case .serverRemoved: "This server is no longer saved in BetterFiles."
        case .tooDeep: "The folders are nested too deeply to copy."
        }
    }

    var isLoginFailure: Bool { if case .loginFailed = self { true } else { false } }
    var isRefusal: Bool { if case .refused = self { true } else { false } }

    /// "Try again later" replies. 452 is a full disk, which waiting won't fix.
    var isTemporaryRefusal: Bool {
        if case .refused(let code, _) = self { (400..<500).contains(code) && code != 452 && !isConnectionLoss } else { false }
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

/// One FTP connection. Every call blocks, so use it off the main thread and
/// from one thread at a time. Only `abort()` may be called from elsewhere.
final class FTPClient: @unchecked Sendable {
    struct Entry: Hashable, Sendable {
        var name: String
        var isDirectory: Bool
        var isLink = false
        var size: Int64?
        var modified: Date?
    }

    struct Reply {
        let code: Int
        let text: String
        var isPositive: Bool { (200..<400).contains(code) }
    }

    let host: String
    let port: UInt16
    private let user: String
    private let password: String

    // `lock` guards the two sockets and `aborted`: abort() comes from another thread.
    private let lock = NSLock()
    private var control: Int32 = -1
    private var data: Int32 = -1
    private var aborted = false

    private var inbox: [UInt8] = []
    private var features: Set<String> = []
    private var encoding: String.Encoding = .utf8
    private(set) var lastUsed = Date.distantPast
    /// The folder the server puts us in after logging in.
    private(set) var homePath = "/"

    init(host: String, port: UInt16, user: String, password: String) {
        self.host = host
        self.port = port
        self.user = user.isEmpty ? "anonymous" : user
        self.password = user.isEmpty && password.isEmpty ? "guest@" : password
    }

    deinit { disconnect() }

    var isConnected: Bool { lock.withLock { control >= 0 } }
    var canSetDates: Bool { features.contains("MFMT") }

    // MARK: - Connecting

    func connect() throws {
        disconnect()
        // While iOS shows its "local network" question, connections fail as
        // unreachable. Give the user a moment to answer it.
        let deadline = Date().addingTimeInterval(8)
        while true {
            do {
                let fd = try openSocket(host: host, port: port)
                lock.withLock { control = fd }
                break
            } catch let error as FTPError {
                guard case .unreachable = error, Date() < deadline else { throw error }
                try pause(1)
            }
        }
        do {
            try login()
        } catch {
            disconnect()
            throw error
        }
    }

    func disconnect() {
        lock.withLock {
            if data >= 0 { close(data) }
            if control >= 0 { close(control) }
            data = -1
            control = -1
        }
        inbox = []
    }

    /// Stops whatever is running, from any thread. The client can't be used again.
    func abort() {
        lock.withLock {
            aborted = true
            if data >= 0 { shutdown(data, SHUT_RDWR) }
            if control >= 0 { shutdown(control, SHUT_RDWR) }
        }
    }

    /// Reconnects if the server has dropped an idle connection.
    func ensureConnected() throws {
        if isConnected {
            if Date().timeIntervalSince(lastUsed) < 15 { return }
            if let reply = try? command("NOOP", timeout: 5), reply.code != 421 { return }
        }
        try connect()
    }

    private func login() throws {
        var greeting = try readReply(timeout: 20)
        while greeting.code == 120 { greeting = try readReply(timeout: 60) }
        guard greeting.code == 220 else { throw FTPError.refused(greeting.code, greeting.text) }

        var reply = try command("USER \(user)")
        if reply.code == 331 { reply = try command("PASS \(password)") }
        guard reply.code == 230 || reply.code == 202 else {
            let text = reply.text.uppercased()
            if text.contains("TLS") || text.contains("SSL") || text.contains("ENCRYPT") { throw FTPError.needsEncryption }
            throw reply.code == 421 ? FTPError.refused(421, reply.text) : FTPError.loginFailed(reply.text)
        }

        features = []
        if let feat = try? command("FEAT"), feat.code == 211 {
            for line in feat.text.split(separator: "\n") {
                if let word = line.split(separator: " ").first { features.insert(word.uppercased()) }
            }
        }
        try requireConnection()
        if features.contains("UTF8") { _ = try command("OPTS UTF8 ON") }
        _ = try command("TYPE I")
        let folder = try command("PWD")
        if folder.code == 257, let path = Self.quotedPath(folder.text) { homePath = path }
    }

    private func requireConnection() throws {
        guard isConnected else { throw FTPError.connectionLost }
    }

    // MARK: - Files and folders

    /// Many servers report a link to a folder as a plain folder in the modern
    /// listing. `findLinks` cross-checks with the classic one, which is needed
    /// before going through a tree: a link could loop, or lead to files elsewhere.
    func list(_ path: String, findLinks: Bool = false) throws -> [Entry] {
        try expect(command("CWD \(path)"))
        var entries: [Entry]?
        if features.contains("MLST") || features.contains("MLSD") {
            do {
                entries = decode(try collect("MLSD")).compactMap(FTPListing.machineLine)
            } catch FTPError.refused(let code, _) where code >= 500 {
                features.subtract(["MLST", "MLSD"])
            }
        }
        if findLinks, let found = entries {
            let links = Set(try decode(collect("LIST")).compactMap { FTPListing.line($0) }.filter(\.isLink).map(\.name))
            entries = found.map { entry in
                var entry = entry
                if links.contains(entry.name) { entry.isLink = true }
                return entry
            }
        }
        var result = try entries ?? decode(collect("LIST")).compactMap { FTPListing.line($0) }
        // Servers don't say whether a link points to a folder, so try opening it.
        for index in result.indices.filter({ result[$0].isLink }).prefix(40) {
            let target = Self.join(path, result[index].name)
            result[index].isDirectory = try command("CWD \(target)").isPositive
        }
        var seen = Set<String>()
        return result.filter { $0.name != "." && $0.name != ".." && !$0.name.contains("/") && seen.insert($0.name).inserted }
    }

    func size(_ path: String) throws -> Int64? {
        Self.sizeValue(try command("SIZE \(path)"))
    }

    /// Asks for the sizes a listing left out: some servers skip them, and the
    /// classic listing never has them for links. Nil if the server can't tell.
    func sizes(of names: [String], in folder: String) throws -> [String: Int64]? {
        var sizes: [String: Int64] = [:]
        for name in names {
            let reply = try command("SIZE \(Self.join(folder, name))")
            if reply.code == 500 || reply.code == 502 { return nil }
            sizes[name] = Self.sizeValue(reply)
        }
        return sizes
    }

    private static func sizeValue(_ reply: Reply) -> Int64? {
        guard reply.code == 213 else { return nil }
        return reply.text.split(whereSeparator: \.isWhitespace).last.flatMap { Int64($0) }
    }

    func makeFolder(_ path: String) throws { try expect(command("MKD \(path)")) }
    func deleteFile(_ path: String) throws { try expect(command("DELE \(path)")) }
    func deleteEmptyFolder(_ path: String) throws { try expect(command("RMD \(path)")) }

    func rename(_ path: String, to newPath: String) throws {
        try expect(command("RNFR \(path)"))
        try expect(command("RNTO \(newPath)"))
    }

    /// Deletes a file, or a folder with everything in it. Links are removed, not followed.
    func deleteTree(_ path: String, entry: Entry, depth: Int = 0) throws {
        guard entry.isDirectory, !entry.isLink else { return try deleteFile(path) }
        guard depth < FTPListing.maxDepth else { throw FTPError.tooDeep }
        for child in try list(path, findLinks: true) {
            try deleteTree(Self.join(path, child.name), entry: child, depth: depth + 1)
        }
        // Step out first: some servers won't remove the folder you're in.
        _ = try command("CWD \(Self.parent(path))")
        try deleteEmptyFolder(path)
    }

    func setModified(_ path: String, _ date: Date) throws {
        guard canSetDates else { return }
        _ = try command("MFMT \(FTPListing.stamp(date)) \(path)")
    }

    // MARK: - Transfers

    /// Downloads from `offset` to the end, handing over each chunk as it arrives.
    /// Returns the offset it really started from (0 if the server can't resume).
    func download(_ path: String, from offset: Int64, start: (Int64) throws -> Void,
                  chunk: (UnsafeRawBufferPointer) throws -> Void) throws {
        let begin = try openData(resumingAt: offset)
        do {
            try start(begin)
            try beginTransfer("RETR \(path)")
        } catch { throw cleaned(error) }
        try receive(chunk)
        try finishTransfer()
    }

    /// Reads up to `limit` bytes from the start of a file into memory. Stops early,
    /// returning nil, once `isWanted` rejects what has arrived so far.
    func readStart(of path: String, limit: Int, isWanted: (Data) -> Bool) throws -> (data: Data, isWhole: Bool)? {
        struct Enough: Error {}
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

    /// Uploads whatever `next` provides until it returns 0.
    func upload(_ path: String, from offset: Int64, start: (Int64) throws -> Void,
                next: (UnsafeMutableRawBufferPointer) throws -> Int, sent: (Int) -> Void) throws {
        let begin = try openData(resumingAt: offset)
        do {
            try start(begin)
            try beginTransfer("STOR \(path)")
        } catch { throw cleaned(error) }

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 16)
        defer { buffer.deallocate() }
        do {
            let fd = lock.withLock { data }
            while true {
                try checkAborted()
                let count = try next(buffer)
                if count == 0 { break }
                var done = 0
                while done < count {
                    let n = send(fd, buffer.baseAddress! + done, count - done, 0)
                    if n > 0 {
                        done += n
                        sent(n)
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        try wait(fd, for: Int16(POLLOUT), timeout: 60)
                    } else if errno != EINTR {
                        // The server closed the data connection. Its reply says why (e.g. disk full).
                        closeData()
                        if let reply = try? readReply(timeout: 5), reply.code >= 400 { throw FTPError.refused(reply.code, reply.text) }
                        throw FTPError.connectionLost
                    }
                }
            }
        } catch {
            if case FTPError.refused = error {} else { disconnect() }
            throw error
        }
        try finishTransfer()
    }

    private func collect(_ command: String) throws -> Data {
        _ = try openData(resumingAt: 0)
        do { try beginTransfer(command) } catch { throw cleaned(error) }
        var result = Data()
        try receive { chunk in
            result.append(contentsOf: chunk)
            if result.count > 64 * 1024 * 1024 { throw FTPError.badReply }
        }
        try finishTransfer()
        return result
    }

    private func receive(_ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 16)
        defer { buffer.deallocate() }
        let fd = lock.withLock { data }
        do {
            while true {
                try checkAborted()
                let n = recv(fd, buffer.baseAddress!, buffer.count, 0)
                if n > 0 {
                    try body(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                } else if n == 0 {
                    break
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    try wait(fd, for: Int16(POLLIN), timeout: 60)
                } else if errno != EINTR {
                    throw FTPError.connectionLost
                }
            }
            try checkAborted()
        } catch {
            // The conversation is out of step now, so start a fresh one next time.
            disconnect()
            throw error
        }
    }

    private func openData(resumingAt offset: Int64) throws -> Int64 {
        try checkAborted()
        closeData()
        var port: UInt16?
        if !isIPv6 {
            let reply = try command("PASV")
            if reply.code == 227 { port = FTPListing.passivePort(reply.text) }
        }
        if port == nil {
            let reply = try command("EPSV")
            guard reply.code == 229, let extended = FTPListing.extendedPort(reply.text) else {
                throw FTPError.refused(reply.code, reply.text)
            }
            port = extended
        }
        // Always use the address we're already connected to. Servers behind a
        // router often report one that can't be reached from here.
        let fd = try openDataSocket(port: port!)
        lock.withLock { data = fd }
        guard offset > 0 else { return 0 }
        return try command("REST \(offset)").code == 350 ? offset : 0
    }

    private func beginTransfer(_ text: String) throws {
        let reply = try command(text)
        guard (100..<200).contains(reply.code) else { throw FTPError.refused(reply.code, reply.text) }
    }

    private func finishTransfer() throws {
        closeData()
        let reply: Reply
        do {
            reply = try readReply(timeout: 120)
        } catch {
            disconnect()
            throw error
        }
        try expect(reply)
    }

    private func closeData() {
        lock.withLock {
            if data >= 0 { close(data) }
            data = -1
        }
    }

    private func cleaned(_ error: Error) -> Error {
        closeData()
        if case FTPError.refused = error { return error }
        disconnect()
        return error
    }

    // MARK: - Commands and replies

    @discardableResult
    private func command(_ text: String, timeout: TimeInterval = 30) throws -> Reply {
        guard !text.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }),
              let bytes = (text + "\r\n").data(using: encoding) else { throw FTPError.badName }
        try requireConnection()
        let fd = lock.withLock { control }
        do {
            var sent = 0
            while sent < bytes.count {
                try checkAborted()
                let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
                if n > 0 { sent += n }
                else if errno == EAGAIN || errno == EWOULDBLOCK { try wait(fd, for: Int16(POLLOUT), timeout: timeout) }
                else if errno != EINTR { throw FTPError.connectionLost }
            }
            return try readReply(timeout: timeout)
        } catch {
            disconnect()
            throw error
        }
    }

    private func expect(_ reply: Reply) throws {
        guard reply.isPositive else { throw FTPError.refused(reply.code, reply.text) }
    }

    /// Reads one reply; multi-line ones run from "123-" to "123 ".
    private func readReply(timeout: TimeInterval) throws -> Reply {
        let first = try readLine(timeout: timeout)
        guard first.count >= 3, let code = Int(first.prefix(3)), (100..<700).contains(code) else { throw FTPError.badReply }
        var lines = [String(first.dropFirst(4))]
        if first.dropFirst(3).first == "-" {
            while lines.count < 1000 {
                let line = try readLine(timeout: timeout)
                if line.hasPrefix("\(code) ") || line == "\(code)" {
                    lines.append(String(line.dropFirst(4)))
                    break
                }
                lines.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        lastUsed = Date()
        return Reply(code: code, text: lines.filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    private func readLine(timeout: TimeInterval) throws -> String {
        let fd = lock.withLock { control }
        guard fd >= 0 else { throw FTPError.connectionLost }
        while true {
            if let end = inbox.firstIndex(of: 10) {
                var line = Array(inbox[..<end])
                inbox.removeSubrange(...end)
                if line.last == 13 { line.removeLast() }
                return text(line)
            }
            guard inbox.count < 64 * 1024 else { throw FTPError.badReply }
            try checkAborted()
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 { inbox.append(contentsOf: chunk[0..<n]) }
            else if n == 0 { throw FTPError.connectionLost }
            else if errno == EAGAIN || errno == EWOULDBLOCK { try wait(fd, for: Int16(POLLIN), timeout: timeout) }
            else if errno != EINTR { throw FTPError.connectionLost }
        }
    }

    /// Older servers send names in Latin-1. Switch once we see one, so the same
    /// bytes go back when that file is opened.
    private func text(_ bytes: [UInt8]) -> String {
        if encoding == .utf8 {
            if let string = String(bytes: bytes, encoding: .utf8) { return string }
            encoding = .isoLatin1
        }
        return String(bytes: bytes, encoding: encoding) ?? ""
    }

    private func decode(_ data: Data) -> [String] {
        text([UInt8](data)).split(whereSeparator: \.isNewline).map(String.init)
    }

    // MARK: - Sockets

    private var isIPv6: Bool {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let fd = lock.withLock { control }
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getpeername(fd, $0, &length) }
        }
        return address.ss_family == sa_family_t(AF_INET6)
    }

    private func openDataSocket(port: UInt16) throws -> Int32 {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let fd = lock.withLock { control }
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
        }
        guard result == 0 else { throw FTPError.connectionLost }
        withUnsafeMutablePointer(to: &address) { pointer in
            if pointer.pointee.ss_family == sa_family_t(AF_INET6) {
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = port.bigEndian }
            } else {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = port.bigEndian }
            }
        }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { try connectSocket($0, length) }
        }
    }

    private func openSocket(host: String, port: UInt16) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &list)
        guard status == 0, list != nil else {
            throw FTPError.cannotConnect("there's no server called “\(host)” on this network.")
        }
        defer { freeaddrinfo(list) }
        var lastError: Error = FTPError.connectionLost
        var next = list
        while let info = next {
            do {
                return try connectSocket(info.pointee.ai_addr, info.pointee.ai_addrlen)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
            next = info.pointee.ai_next
        }
        throw lastError
    }

    private func connectSocket(_ address: UnsafePointer<sockaddr>, _ length: socklen_t) throws -> Int32 {
        try checkAborted()
        let fd = socket(Int32(address.pointee.sa_family), SOCK_STREAM, 0)
        guard fd >= 0 else { throw FTPError.cannotConnect(String(cString: strerror(errno))) }
        do {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            if Darwin.connect(fd, address, length) != 0 {
                guard errno == EINPROGRESS else { throw connectError(errno) }
                try wait(fd, for: Int16(POLLOUT), timeout: 10)
                var code: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size)
                guard code == 0 else { throw connectError(code) }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func connectError(_ code: Int32) -> FTPError {
        switch code {
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN: .unreachable(host)
        case ECONNREFUSED: .cannotConnect("\(host) is there, but nothing answers on this port. Check the port and that its FTP server is on.")
        case ETIMEDOUT: .timedOut
        default: .cannotConnect(String(cString: strerror(code)))
        }
    }

    private func wait(_ fd: Int32, for events: Int16, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            try checkAborted()
            var item = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&item, 1, 500)
            if ready > 0 {
                if item.revents & Int16(POLLNVAL) != 0 { throw FTPError.connectionLost }
                return
            }
            if ready < 0, errno != EINTR { throw FTPError.connectionLost }
            if Date() >= deadline { throw FTPError.timedOut }
        }
    }

    private func checkAborted() throws {
        if lock.withLock({ aborted }) || Task.isCancelled { throw CancellationError() }
    }

    private func pause(_ seconds: TimeInterval) throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try checkAborted()
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    // MARK: - Paths

    static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    static func parent(_ path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// The path in a reply such as `257 "/home/a ""b""" is current`.
    static func quotedPath(_ text: String) -> String? {
        guard let first = text.firstIndex(of: "\"") else { return nil }
        var path = ""
        var index = text.index(after: first)
        while index < text.endIndex {
            let next = text.index(after: index)
            if text[index] == "\"" {
                guard next < text.endIndex, text[next] == "\"" else { break }
                index = next
            }
            path.append(text[index])
            index = text.index(after: index)
        }
        return path.isEmpty ? nil : path
    }
}

/// Parsing of what servers send back.
enum FTPListing {
    static let maxDepth = 100

    /// An MLSD line: `type=file;size=12;modify=20261226190000; name`.
    static func machineLine(_ line: String) -> FTPClient.Entry? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        let name = String(line[line.index(after: space)...])
        guard !name.isEmpty else { return nil }
        var facts: [String: String] = [:]
        for fact in line[..<space].split(separator: ";") {
            let parts = fact.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { facts[parts[0].lowercased()] = String(parts[1]) }
        }
        guard let type = facts["type"]?.lowercased(), type != "cdir", type != "pdir" else { return nil }
        let isLink = type.contains("link")
        return FTPClient.Entry(name: name, isDirectory: type == "dir", isLink: isLink,
                               size: type == "dir" ? nil : facts["size"].flatMap { Int64($0) },
                               modified: facts["modify"].flatMap(date(stamp:)))
    }

    private static let unix = try! NSRegularExpression(pattern:
        #"^([bcdlps-])[rwxsStTlL-]{9}\S*\s+(?:\S+\s+)*?(\d+)\s+(?:([A-Za-z]{3})\s+(\d{1,2})\s+(\d{4}|\d{1,2}:\d{2})|(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2})(?::\d{2})?)\s(.+)$"#)
    private static let dos = try! NSRegularExpression(pattern:
        #"^(\d{2})-(\d{2})-(\d{2,4})\s+(\d{1,2}):(\d{2})\s*([AaPp][Mm])?\s+(<DIR>|\d+)\s+(.+)$"#)

    /// A LIST line in the usual Unix or Windows style. Anything else is skipped.
    static func line(_ line: String, now: Date = Date()) -> FTPClient.Entry? {
        let range = NSRange(line.startIndex..., in: line)
        if let match = unix.firstMatch(in: line, range: range) {
            func part(_ n: Int) -> String? { Range(match.range(at: n), in: line).map { String(line[$0]) } }
            guard let kind = part(1), "dl-".contains(kind), var name = part(8) else { return nil }
            if kind == "l", let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            var date: Date?
            if let month = part(3), let day = part(4), let last = part(5) {
                date = unixDate(month: month, day: day, last: last, now: now)
            } else if let day = part(6), let time = part(7) {
                date = formatter("yyyy-MM-dd HH:mm").date(from: "\(day) \(time)")
            }
            return FTPClient.Entry(name: name, isDirectory: kind == "d", isLink: kind == "l",
                                   size: kind == "-" ? part(2).flatMap { Int64($0) } : nil, modified: date)
        }
        if let match = dos.firstMatch(in: line, range: range) {
            func part(_ n: Int) -> String? { Range(match.range(at: n), in: line).map { String(line[$0]) } }
            guard let month = part(1), let day = part(2), var year = part(3).flatMap({ Int($0) }),
                  var hour = part(4).flatMap({ Int($0) }), let minute = part(5), let size = part(7), let name = part(8) else { return nil }
            if year < 100 { year += year < 70 ? 2000 : 1900 }
            if let half = part(6)?.uppercased() { hour = hour % 12 + (half == "PM" ? 12 : 0) }
            let date = formatter("yyyy-MM-dd H:mm").date(from: "\(year)-\(month)-\(day) \(hour):\(minute)")
            return FTPClient.Entry(name: name, isDirectory: size == "<DIR>", size: Int64(size), modified: date)
        }
        return nil
    }

    /// Recent files show a time and no year: pick the year that isn't in the future.
    private static func unixDate(month: String, day: String, last: String, now: Date) -> Date? {
        guard last.contains(":") else { return formatter("MMM d yyyy").date(from: "\(month) \(day) \(last)") }
        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        let parse = formatter("MMM d yyyy H:mm")
        guard let date = parse.date(from: "\(month) \(day) \(year) \(last)") else {
            return parse.date(from: "\(month) \(day) \(year - 1) \(last)")  // 29 February
        }
        return date > now.addingTimeInterval(86400) ? parse.date(from: "\(month) \(day) \(year - 1) \(last)") : date
    }

    static func date(stamp: String) -> Date? {
        formatter("yyyyMMddHHmmss", utc: true).date(from: String(stamp.prefix(14)))
    }

    static func stamp(_ date: Date) -> String {
        formatter("yyyyMMddHHmmss", utc: true).string(from: date)
    }

    private static func formatter(_ format: String, utc: Bool = false) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        if utc { formatter.timeZone = TimeZone(identifier: "UTC") }
        formatter.dateFormat = format
        return formatter
    }

    /// `Entering Passive Mode (192,168,1,5,200,13)`
    static func passivePort(_ text: String) -> UInt16? {
        guard let match = text.range(of: #"\d+(,\d+){5}"#, options: .regularExpression) else { return nil }
        let numbers = text[match].split(separator: ",").compactMap { Int($0) }
        guard numbers.count == 6, numbers.allSatisfy({ (0...255).contains($0) }) else { return nil }
        let port = numbers[4] * 256 + numbers[5]
        return port > 0 ? UInt16(port) : nil
    }

    /// `Entering Extended Passive Mode (|||51213|)`
    static func extendedPort(_ text: String) -> UInt16? {
        guard let match = text.range(of: #"\|\|\|\d+\|"#, options: .regularExpression) else { return nil }
        return UInt16(text[match].trimmingCharacters(in: CharacterSet(charactersIn: "|")))
    }
}
