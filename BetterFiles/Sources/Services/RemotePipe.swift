import Foundation

/// The other end of a pipe failed. Keeps the error apart from the reader's own.
struct PipeSourceError: Error { let error: Error }

/// Passes a file from a download on one thread to an upload on another. Holds
/// only a little at a time, so the faster side waits for the slower one.
final class RemotePipe: @unchecked Sendable {
    private let condition = NSCondition()
    private let limit: Int
    private var chunks: [[UInt8]] = []
    /// How much of the first chunk has been read.
    private var used = 0
    private var held = 0
    private var ended = false
    private var error: Error?
    private var closed = false

    init(limit: Int = 8 * 1024 * 1024) { self.limit = limit }

    /// Whether the writer is done, for better or worse.
    var hasEnded: Bool {
        condition.lock()
        defer { condition.unlock() }
        return ended
    }

    /// Waits for room. Throws once the reader has closed the pipe.
    func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard !bytes.isEmpty else { return }
        condition.lock()
        defer { condition.unlock() }
        while held >= limit, !closed { condition.wait() }
        if closed { throw CancellationError() }
        chunks.append([UInt8](bytes))
        held += bytes.count
        condition.broadcast()
    }

    /// Nothing more is coming, either because that was all or because of an error.
    func finish(_ error: Error? = nil) {
        condition.lock()
        defer { condition.unlock() }
        guard !ended else { return }
        ended = true
        self.error = error
        condition.broadcast()
    }

    /// Waits until the buffer is full or the writer is done. Returns 0 at the
    /// end. Everything that arrived before an error is handed over first.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        var count = 0
        while count < buffer.count {
            if let first = chunks.first {
                let part = min(first.count - used, buffer.count - count)
                first.withUnsafeBytes { buffer.baseAddress!.advanced(by: count).copyMemory(from: $0.baseAddress! + used, byteCount: part) }
                count += part
                used += part
                held -= part
                if used == first.count {
                    chunks.removeFirst()
                    used = 0
                }
                condition.broadcast()
            } else if closed {
                throw CancellationError()
            } else if ended {
                break
            } else {
                condition.wait()
            }
        }
        if count == 0, let error { throw PipeSourceError(error: error) }
        return count
    }

    /// The reader has stopped. Wakes the writer.
    func close() {
        condition.lock()
        defer { condition.unlock() }
        closed = true
        condition.broadcast()
    }
}
