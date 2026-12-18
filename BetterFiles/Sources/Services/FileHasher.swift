import CryptoKit
import Foundation

/// Streaming SHA-256 for files of any size with flat memory use.
enum FileHasher {
    static let chunkSize = 4 << 20

    struct Digest: Equatable {
        let hash: String
        let size: Int64
    }

    #if DEBUG
    /// Debug-only: pause per chunk so long transfers can be tested. Launch once
    /// with `-BetterFilesSlowTransfers` (remembered, because UI test runners
    /// relaunch the app without arguments) and `-BetterFilesFastTransfers` to undo.
    static let debugChunkDelay: useconds_t = {
        let key = "debug.slowTransfers"
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-BetterFilesSlowTransfers") { UserDefaults.standard.set(true, forKey: key) }
        if arguments.contains("-BetterFilesFastTransfers") { UserDefaults.standard.removeObject(forKey: key) }
        return UserDefaults.standard.bool(forKey: key) ? 150_000 : 0
    }()
    #endif

    /// Hashes a file. Each chunk is read inside an autorelease pool so memory
    /// doesn't grow with the file size (large files would otherwise get the app
    /// killed by the system).
    static func sha256(of url: URL, progress: ((Int64) -> Void)? = nil) throws -> Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let finished: Bool = try autoreleasepool {
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return true }
                hasher.update(data: data)
                total += Int64(data.count)
                return false
            }
            if finished { break }
            progress?(total)
            #if DEBUG
            if debugChunkDelay > 0 { usleep(debugChunkDelay) }
            #endif
            if Task.isCancelled { throw CancellationError() }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return Digest(hash: hex, size: total)
    }

    /// Copies a file and hashes it in the same pass, so a copy to other storage
    /// reads the original once. Writes to a hidden `.bf-copying-` file first and
    /// only then renames it into place, which never overwrites anything.
    static func coordinatedCopy(from source: URL, to target: URL, progress: ((Int64) -> Void)? = nil) throws -> Digest {
        var coordinationError: NSError?
        var result: Result<Digest, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: source, options: [],
                                       writingItemAt: target, options: .forReplacing,
                                       error: &coordinationError) { from, to in
            result = Result { try copyAndHash(from: from, to: to, progress: progress) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private static func copyAndHash(from source: URL, to target: URL, progress: ((Int64) -> Void)?) throws -> Digest {
        let fm = FileManager.default
        let partial = target.deletingLastPathComponent()
            .appendingPathComponent(".bf-copying-\(UUID().uuidString.prefix(8))-\(target.lastPathComponent)")
        guard fm.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: partial)
            var hasher = SHA256()
            var total: Int64 = 0
            do {
                while true {
                    let finished: Bool = try autoreleasepool {
                        guard let data = try input.read(upToCount: chunkSize), !data.isEmpty else { return true }
                        hasher.update(data: data)
                        try output.write(contentsOf: data)
                        total += Int64(data.count)
                        return false
                    }
                    if finished { break }
                    progress?(total)
                    #if DEBUG
                    if debugChunkDelay > 0 { usleep(debugChunkDelay) }
                    #endif
                    if Task.isCancelled { throw CancellationError() }
                }
                try output.synchronize()
                try output.close()
            } catch {
                try? output.close()
                throw error
            }
            try fm.moveItem(at: partial, to: target)
            let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return Digest(hash: hex, size: total)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }

    /// Hashes a file under a coordinated read, so cloud providers deliver
    /// the real contents (downloading placeholders first if needed).
    static func coordinatedSHA256(of url: URL, progress: ((Int64) -> Void)? = nil) throws -> Digest {
        var coordinationError: NSError?
        var result: Result<Digest, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try sha256(of: readURL, progress: progress) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
