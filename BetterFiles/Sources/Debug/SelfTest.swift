#if DEBUG
import Foundation

/// End-to-end checks for the transfer engine and Recently Deleted, run on a
/// device or Simulator with the launch argument `-BetterFilesSelfTest`.
/// Results are written to Documents/selftest.json. Debug builds only.
enum SelfTest {
    struct CaseResult: Codable {
        let name: String
        let passed: Bool
        let detail: String
    }

    struct Report: Codable {
        let passed: Bool
        let cases: [CaseResult]
        let finishedAt: Date
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func runIfRequested(appFolder: URL) async {
        guard ProcessInfo.processInfo.arguments.contains("-BetterFilesSelfTest") else { return }
        let report = await Task.detached(priority: .userInitiated) { run(appFolder: appFolder) }.value
        if let data = try? JSONEncoder.pretty.encode(report) {
            try? data.write(to: appFolder.appendingPathComponent("selftest.json"), options: .atomic)
        }
    }

    // MARK: - Runner

    private static var base: URL!
    private static var a: URL!   // location root A
    private static var b: URL!   // location root B (a different location)
    private static let fm = FileManager.default

    static func run(appFolder: URL) -> Report {
        base = appFolder.appendingPathComponent("SelfTest-\(UUID().uuidString.prefix(6))", isDirectory: true)
        a = base.appendingPathComponent("A", isDirectory: true)
        b = base.appendingPathComponent("B", isDirectory: true)
        var results: [CaseResult] = []

        let cases: [(String, () throws -> String)] = [
            ("verified copy keeps original", verifiedCopy),
            ("verified move removes original", verifiedMove),
            ("move folder tree", moveTree),
            ("never overwrites", noOverwrite),
            ("source changed during move", sourceChanged),
            ("corrupted copy is rejected", corruptedCopy),
            ("resume after crash before removal", resumeAfterVerify),
            ("resume after crash during removal", resumeFromQuarantine),
            ("resume replaces partial copy", resumePartial),
            ("same-location move is a rename", sameLocationRename),
            ("trash, restore and delete forever", trashRestore),
            ("restore recreates missing folder", restoreMissingFolder),
            ("folder into itself is refused", intoItself),
            ("keeps modification date", keepsDates),
            ("200 MB move with flat memory", largeFileMemory),
        ]

        for (name, body) in cases {
            try? fm.removeItem(at: base)
            try? fm.createDirectory(at: a, withIntermediateDirectories: true)
            try? fm.createDirectory(at: b, withIntermediateDirectories: true)
            do {
                results.append(CaseResult(name: name, passed: true, detail: try body()))
            } catch {
                results.append(CaseResult(name: name, passed: false, detail: String(describing: error)))
            }
        }
        try? fm.removeItem(at: base)
        return Report(passed: results.allSatisfy(\.passed), cases: results, finishedAt: Date())
    }

    // MARK: - Helpers

    private static func write(_ text: String, _ url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private static func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    private static func job(_ op: TransferJob.Operation, _ sources: [URL], to folder: URL,
                            sourceRoot: URL? = nil, destinationRoot: URL? = nil) -> TransferJob {
        TransferJob(operation: op, sources: sources.map(\.path), destinationFolder: folder.path,
                    sourceRoot: (sourceRoot ?? a).path, destinationRoot: (destinationRoot ?? b).path)
    }

    private static func engine(_ job: TransferJob) -> TransferEngine {
        TransferEngine(job: job)
    }

    private static func journal(_ id: UUID) throws -> TransferJob {
        guard let saved = TransferStore.unfinished().first(where: { $0.id == id }) else {
            throw Failure(description: "journal missing")
        }
        return saved
    }

    // MARK: - Cases

    private static func verifiedCopy() throws -> String {
        let source = a.appendingPathComponent("photo.txt")
        try write("hello copy", source)
        let result = try engine(job(.copy, [source], to: b)).run()
        try expect(result.failedCount == 0, "failed: \(result.items.map { $0.note ?? "" })")
        try expect(read(source) == "hello copy", "source changed")
        try expect(read(b.appendingPathComponent("photo.txt")) == "hello copy", "copy wrong")
        try expect(fm.fileExists(atPath: TransferStore.receiptURL(result).path), "no receipt")
        return "hash \(result.items[0].sha256?.prefix(12) ?? "")"
    }

    private static func verifiedMove() throws -> String {
        let source = a.appendingPathComponent("move.txt")
        try write("hello move", source)
        let result = try engine(job(.move, [source], to: b)).run()
        try expect(result.failedCount == 0, "failed")
        try expect(!fm.fileExists(atPath: source.path), "source still there")
        try expect(read(b.appendingPathComponent("move.txt")) == "hello move", "dest wrong")
        let leftovers = try fm.contentsOfDirectory(atPath: a.path).filter { $0.hasPrefix(".bf-") }
        try expect(leftovers.isEmpty, "quarantine left behind")
        return "ok"
    }

    private static func moveTree() throws -> String {
        let tree = a.appendingPathComponent("Tree", isDirectory: true)
        try write("one", tree.appendingPathComponent("1.txt"))
        try write("two", tree.appendingPathComponent("Sub/2.txt"))
        try write("hidden", tree.appendingPathComponent("Sub/.hidden"))
        try fm.createDirectory(at: tree.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        let result = try engine(job(.move, [tree], to: b)).run()
        try expect(result.failedCount == 0, "failed \(result.failedCount)")
        let moved = b.appendingPathComponent("Tree")
        try expect(read(moved.appendingPathComponent("1.txt")) == "one", "1.txt")
        try expect(read(moved.appendingPathComponent("Sub/2.txt")) == "two", "2.txt")
        try expect(read(moved.appendingPathComponent("Sub/.hidden")) == "hidden", ".hidden")
        try expect(fm.fileExists(atPath: moved.appendingPathComponent("Empty").path), "empty folder")
        try expect(!fm.fileExists(atPath: tree.path), "source tree remains")
        return "\(result.fileCount) files"
    }

    private static func noOverwrite() throws -> String {
        try write("existing", b.appendingPathComponent("same.txt"))
        let source = a.appendingPathComponent("same.txt")
        try write("incoming", source)
        _ = try engine(job(.copy, [source], to: b)).run()
        try expect(read(b.appendingPathComponent("same.txt")) == "existing", "existing overwritten")
        try expect(read(b.appendingPathComponent("same 2.txt")) == "incoming", "numbered copy missing")
        return "ok"
    }

    private static func sourceChanged() throws -> String {
        let source = a.appendingPathComponent("changing.txt")
        try write("before", source)
        let e = engine(job(.move, [source], to: b))
        e.hookAfterVerify = { _ in try write("after edit", source) }
        let result = try e.run()
        try expect(result.items[0].state == .failed, "should fail")
        try expect(read(source) == "after edit", "edited source lost")
        try expect(read(b.appendingPathComponent("changing.txt")) == "before", "verified copy lost")
        return result.items[0].note ?? ""
    }

    private static func corruptedCopy() throws -> String {
        let source = a.appendingPathComponent("corrupt.txt")
        try write("good data", source)
        let e = engine(job(.move, [source], to: b))
        e.hookAfterCopy = { target in try write("bad data!", target) }   // same size, different bytes
        let result = try e.run()
        try expect(result.items[0].state == .failed, "should fail")
        try expect(read(source) == "good data", "source lost")
        try expect(!fm.fileExists(atPath: b.appendingPathComponent("corrupt.txt").path), "bad copy left in place")
        try expect(RecentlyDeleted.entries(in: b).count == 1, "bad copy not in Recently Deleted")
        return "ok"
    }

    private static func resumeAfterVerify() throws -> String {
        let source = a.appendingPathComponent("crash.txt")
        try write("survive", source)
        let first = engine(job(.move, [source], to: b))
        first.hookAfterVerify = { _ in throw CancellationError() }
        do { _ = try first.run(); throw Failure(description: "should have stopped") } catch is CancellationError {}
        let saved = try journal(first.job.id)
        try expect(saved.items[0].state == .verified, "journal state \(saved.items[0].state)")
        try expect(fm.fileExists(atPath: source.path), "source removed before resume")
        let result = try engine(saved).run()
        try expect(result.failedCount == 0, "resume failed")
        try expect(!fm.fileExists(atPath: source.path), "source remains")
        try expect(read(b.appendingPathComponent("crash.txt")) == "survive", "dest wrong")
        return "ok"
    }

    private static func resumeFromQuarantine() throws -> String {
        let source = a.appendingPathComponent("quarantine.txt")
        try write("in limbo", source)
        let first = engine(job(.move, [source], to: b))
        first.hookAfterVerify = { _ in throw CancellationError() }
        do { _ = try first.run() } catch is CancellationError {}
        // Simulate being killed right after the source was renamed away.
        var saved = try journal(first.job.id)
        let quarantine = a.appendingPathComponent(".bf-removing-test-quarantine.txt")
        try fm.moveItem(at: source, to: quarantine)
        saved.items[0].quarantine = quarantine.path
        try TransferStore.save(saved)
        let result = try engine(try journal(saved.id)).run()
        try expect(result.failedCount == 0, "resume failed: \(result.items[0].note ?? "")")
        try expect(!fm.fileExists(atPath: quarantine.path), "quarantine left")
        try expect(!fm.fileExists(atPath: source.path), "source remains")
        try expect(read(b.appendingPathComponent("quarantine.txt")) == "in limbo", "dest wrong")
        return "ok"
    }

    private static func resumePartial() throws -> String {
        let source = a.appendingPathComponent("partial.txt")
        try write("complete contents", source)
        let first = engine(job(.copy, [source], to: b))
        first.hookAfterCopy = { _ in throw CancellationError() }
        do { _ = try first.run() } catch is CancellationError {}
        let target = b.appendingPathComponent("partial.txt")
        try write("compl", target)   // what a killed copy might leave
        let result = try engine(try journal(first.job.id)).run()
        try expect(result.failedCount == 0, "resume failed")
        try expect(read(target) == "complete contents", "copy not repaired")
        try expect(RecentlyDeleted.entries(in: b).count == 1, "partial not kept in Recently Deleted")
        return "ok"
    }

    private static func sameLocationRename() throws -> String {
        let source = a.appendingPathComponent("local.txt")
        try write("rename me", source)
        let sub = a.appendingPathComponent("Sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let result = try engine(job(.move, [source], to: sub, sourceRoot: a, destinationRoot: a)).run()
        try expect(result.items.first?.kind == .rename, "not a rename")
        try expect(read(sub.appendingPathComponent("local.txt")) == "rename me", "dest wrong")
        try expect(!fm.fileExists(atPath: source.path), "source remains")
        return "ok"
    }

    private static func trashRestore() throws -> String {
        let file = a.appendingPathComponent("Docs/r.txt")
        try write("restore me", file)
        let entry = try RecentlyDeleted.trash(file, root: a)
        try expect(!fm.fileExists(atPath: file.path), "still in place")
        try expect(RecentlyDeleted.entries(in: a).count == 1, "entry missing")
        try expect(try FileService.list(a.appendingPathComponent("Docs")).isEmpty, "deleted file still listed")
        try expect(try FileService.list(a).allSatisfy { $0.name != RecentlyDeleted.folderName }, "trash folder listed")
        let restored = try RecentlyDeleted.restore(entry, root: a)
        try expect(restored.path == file.path && read(file) == "restore me", "restore wrong")
        let again = try RecentlyDeleted.trash(file, root: a)
        try RecentlyDeleted.deleteForever(again, root: a)
        try expect(RecentlyDeleted.entries(in: a).isEmpty, "not deleted forever")
        return "ok"
    }

    private static func restoreMissingFolder() throws -> String {
        let file = a.appendingPathComponent("Deep/Er/x.txt")
        try write("x", file)
        let entry = try RecentlyDeleted.trash(file, root: a)
        try fm.removeItem(at: a.appendingPathComponent("Deep"))
        _ = try RecentlyDeleted.restore(entry, root: a)
        try expect(read(file) == "x", "not restored into recreated folder")
        return "ok"
    }

    private static func intoItself() throws -> String {
        let folder = a.appendingPathComponent("Loop", isDirectory: true)
        let inner = folder.appendingPathComponent("Inner", isDirectory: true)
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        let e = engine(job(.copy, [folder], to: inner, sourceRoot: a, destinationRoot: a))
        do {
            _ = try e.run()
            throw Failure(description: "should refuse")
        } catch FileServiceError.intoItself {
            return "refused"
        }
    }

    private static func keepsDates() throws -> String {
        let source = a.appendingPathComponent("old.txt")
        try write("vintage", source)
        let date = Date(timeIntervalSince1970: 1_577_836_800)   // 1 Jan 2020
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        _ = try engine(job(.copy, [source], to: b)).run()
        let copied = try fm.attributesOfItem(atPath: b.appendingPathComponent("old.txt").path)[.modificationDate] as? Date
        try expect(copied.map { abs($0.timeIntervalSince(date)) < 1 } == true, "date \(String(describing: copied))")
        return "ok"
    }

    private static func largeFileMemory() throws -> String {
        let source = a.appendingPathComponent("big.bin")
        fm.createFile(atPath: source.path, contents: nil)
        let handle = try FileHandle(forWritingTo: source)
        let chunk = Data(repeating: 0xAB, count: 4 << 20)
        for i in 0..<50 {
            try autoreleasepool {
                var block = chunk
                block[0] = UInt8(i)
                try handle.write(contentsOf: block)
            }
        }
        try handle.close()

        let sampler = MemorySampler()
        sampler.start()
        let result = try engine(job(.move, [source], to: b)).run()
        let (baseline, peak) = sampler.stop()
        try expect(result.failedCount == 0, "move failed")
        let growth = Int64(peak) - Int64(baseline)
        try expect(growth < 120 << 20, "memory grew \(Format.size(growth))")
        return "peak growth \(Format.size(max(0, growth)))"
    }

    /// Samples the app's memory footprint on its own thread.
    private final class MemorySampler: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        private var peak: UInt64 = 0
        private var baseline: UInt64 = 0
        private let done = DispatchSemaphore(value: 0)

        func start() {
            baseline = SelfTest.footprint()
            peak = baseline
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let now = SelfTest.footprint()
                    lock.withLock { peak = max(peak, now) }
                    usleep(20_000)
                }
                done.signal()
            }
        }

        func stop() -> (UInt64, UInt64) {
            lock.withLock { running = false }
            done.wait()
            return (baseline, lock.withLock { peak })
        }
    }

    fileprivate static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
#endif
