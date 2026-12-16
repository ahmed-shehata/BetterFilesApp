import CryptoKit
import Foundation

/// Streaming SHA-256 for files of any size with flat memory use.
enum FileHasher {
    static let chunkSize = 4 << 20

    struct Digest: Equatable {
        let hash: String
        let size: Int64
    }

    /// Hashes a file. Each chunk is read inside an autorelease pool so memory
    /// doesn't grow with the file size (large files would otherwise get the app
    /// killed by the system).
    static func sha256(of url: URL) throws -> Digest {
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
            if Task.isCancelled { throw CancellationError() }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return Digest(hash: hex, size: total)
    }

    /// Hashes a file under a coordinated read, so cloud providers deliver
    /// the real contents (downloading placeholders first if needed).
    static func coordinatedSHA256(of url: URL) throws -> Digest {
        var coordinationError: NSError?
        var result: Result<Digest, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try sha256(of: readURL) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
