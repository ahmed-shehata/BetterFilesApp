#if DEBUG
import Foundation
import ZIPFoundation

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
            ("replace keeps the old file in Recently Deleted", replaceFile),
            ("merge folders", mergeFolders),
            ("skip, keep both and stop", skipAndStop),
            ("failed replace keeps the old file", failedReplace),
            ("replace resumes after a crash", resumeReplace),
            ("copying in place never asks", copyInPlace),
            ("source changed during move", sourceChanged),
            ("corrupted copy is rejected", corruptedCopy),
            ("resume after crash before removal", resumeAfterVerify),
            ("resume after crash during removal", resumeFromQuarantine),
            ("resume replaces partial copy", resumePartial),
            ("same-location move is a rename", sameLocationRename),
            ("move to another location on the same storage is instant", sameStorageMove),
            ("copy on the same storage is verified", sameStorageCopy),
            ("resume an older build's journal", oldJournalResume),
            ("resume after iOS moves the app's container", containerMoved),
            ("resumed file-by-file move renames the rest", resumedMoveRenames),
            ("trash, restore and delete forever", trashRestore),
            ("restore recreates missing folder", restoreMissingFolder),
            ("folder into itself is refused", intoItself),
            ("keeps modification date", keepsDates),
            ("200 MB move with flat memory", largeFileMemory),
            ("FTP listings and addresses", ftpParsing),
            ("copy needs its own size in free space", spaceCheck),
            ("search index follows changes", searchIndex),
            ("copy, move and sizes when iOS gives no details", refusedDetails),
            ("instant move when iOS gives no details", refusedInstantMove),
            ("changed source is kept when iOS gives no details", refusedChangedSource),
            ("zip round trip", { try archiveRoundTrip(.zip) }),
            ("7z round trip", { try archiveRoundTrip(.sevenZip) }),
            ("several items extract into a folder", severalItems),
            ("corrupted zip is refused", { try corruptedArchive(.zip) }),
            ("corrupted 7z is refused", { try corruptedArchive(.sevenZip) }),
            ("zip path escape is refused", zipEscape),
            ("cancelled compress leaves nothing", cancelledCompress),
            ("zip with password", { try passwordRoundTrip(.zip) }),
            ("7z with password hides names", { try passwordRoundTrip(.sevenZip) }),
            ("rar extract", { try rar("test.rar") { _ in "ok" } }),
            ("rar with password", rarPassword),
            ("rar with encrypted names", { try rar("encrypted-header.rar", password: "password") { folder in
                try expect(fm.fileExists(atPath: folder.appendingPathComponent("encrypted-header/LICENSE.txt").path), "missing file")
                return "ok"
            } }),
            ("rar bad checksum is refused", { try rarFails("badcrc.rar", expecting: .damaged) }),
            ("rar multi-part", { try rar("volumes.part1.rar") { folder in
                let size = (try? folder.appendingPathComponent("1024px-1000_years_Old_Thanjavur_Brihadeeshwara_Temple_View_at_Sunrise.jpg")
                    .resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                try expect(size == 179_439, "size \(size)")
                return "5 parts joined"
            } }),
            ("rar later part is refused", { try rarFails("volumes.part2.rar", expecting: .notFirstVolume) }),
            ("rar unicode names", { try rar("multibyte.rar") { folder in
                try expect(read(folder.appendingPathComponent("アーカイブ/フォルダ/サンプル.txt")) != nil, "missing")
                return "ok"
            } }),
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

    /// A and B share storage on the Simulator; most cases test the copy path
    /// used between different storage.
    private static func engine(_ job: TransferJob) -> TransferEngine {
        let engine = TransferEngine(job: job)
        engine.treatAsOtherStorage = true
        return engine
    }

    private static func journal(_ id: UUID) throws -> TransferJob {
        guard let saved = TransferStore.unfinished().first(where: { $0.id == id }) else {
            throw Failure(description: "journal missing")
        }
        return saved
    }

    private static func archiveJob(_ op: TransferJob.Operation, _ sources: [URL], format: ArchiveFormat? = nil) -> TransferJob {
        var job = TransferJob(operation: op, sources: sources.map(\.path),
                              destinationFolder: sources[0].deletingLastPathComponent().path,
                              sourceRoot: a.path, destinationRoot: a.path)
        job.format = format?.rawValue
        return job
    }

    /// Relative path -> SHA-256 for every file under `folder` (folders as "dir").
    private static func snapshot(_ folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for relative in fm.enumerator(atPath: folder.path)?.allObjects as? [String] ?? [] {
            let url = folder.appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            result[relative] = isDirectory.boolValue ? "dir" : try FileHasher.sha256(of: url).hash
        }
        return result
    }

    private static func makeTree(_ root: URL) throws {
        try write("top", root.appendingPathComponent("top.txt"))
        try write("deep", root.appendingPathComponent("Sub/Deeper/deep.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: 3_000_000)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        try Data(bytes).write(to: root.appendingPathComponent("Sub/random.bin"))
    }

    // MARK: - Cases

    /// Runs `body` as if iOS refused every request for sizes, dates and kinds.
    private static func refusingDetails<T>(_ body: () throws -> T) rethrows -> T {
        FileDetails.refusesValues = true
        defer { FileDetails.refusesValues = false }
        return try body()
    }

    private static func refusedDetails() throws -> String {
        let tree = a.appendingPathComponent("Tree", isDirectory: true)
        try makeTree(tree)
        let expected = try snapshot(tree)
        return try refusingDetails {
            let bytes: Int64 = 3_000_007
            let size = FileService.folderSizeSync(a) { _ in }
            try expect(size.bytes == bytes && size.files == 3 && size.folders == 4, "folder size \(size)")
            let item = try FileService.list(a).first
            try expect(item?.isDirectory == true && item?.modified != nil, "folder listed as \(String(describing: item))")

            let copied = try engine(job(.copy, [tree], to: b)).run()
            try expect(copied.failedCount == 0, "copy failed: \(copied.items.compactMap(\.note))")
            try expect(copied.totalBytes == bytes, "copy counted \(copied.totalBytes)")
            try expect(try snapshot(b.appendingPathComponent("Tree")) == expected, "copy differs")

            let moved = try engine(job(.move, [tree], to: b)).run()
            try expect(moved.failedCount == 0, "move failed: \(moved.items.compactMap(\.note))")
            try expect(try snapshot(b.appendingPathComponent("Tree 2")) == expected, "move differs")
            try expect(!fm.fileExists(atPath: tree.path), "source left behind")

            try fm.moveItem(at: b.appendingPathComponent("Tree"), to: tree)
            let made = try ArchiveEngine(job: archiveJob(.compress, [tree], format: .zip)).run()
            try expect(made.failedCount == 0 && made.totalBytes > 2_900_000, "archive counted \(made.totalBytes)")
            return "\(expected.count) entries identical, \(copied.totalBytes) bytes counted"
        }
    }

    private static func spaceCheck() throws -> String {
        let source = a.appendingPathComponent("big.bin")
        let size: Int64 = 5_000_000
        try Data(count: Int(size)).write(to: source)
        for shared in [false, true] {
            func run(free: Int64?) throws -> TransferJob {
                let engine = TransferEngine(job: job(.copy, [source], to: b))
                engine.treatAsOtherStorage = !shared
                engine.freeSpace = { _ in free }
                return try engine.run()
            }
            let enough = size + FileService.spareSpace
            try expect(try run(free: enough).failedCount == 0, "refused with enough space")
            try expect(try run(free: nil).failedCount == 0, "refused with unknown space")
            let before = try fm.contentsOfDirectory(atPath: b.path)
            let refused = try run(free: enough - 1)
            try expect(refused.failedCount == 1, "copied without enough space")
            try expect(try fm.contentsOfDirectory(atPath: b.path) == before, "left something behind")
        }
        let real = FileService.freeSpace(at: b)
        try expect((real ?? 0) > 0, "no free space reported")
        return "\(Format.size(real)) free here"
    }

    private static func searchIndex() throws -> String {
        defer { SearchIndex.remove(a) }
        func search() -> FolderSearch.Update {
            let done = DispatchSemaphore(value: 0)
            var last = FolderSearch.Update()
            let search = FolderSearch(root: a, includeHidden: false)
            Task.detached {
                for await update in search.results(for: "invoice") { last = update }
                done.signal()
            }
            done.wait()
            return last
        }
        func names(_ update: FolderSearch.Update) -> [String] { update.items.map(\.name).sorted() }

        try write("1", a.appendingPathComponent("One/invoice 1.txt"))
        try write("2", a.appendingPathComponent("Two/Deep/Invoice 2.txt"))
        try write("3", a.appendingPathComponent("Two/other.txt"))
        // Folders changed in the last moments are always read again.
        Thread.sleep(forTimeInterval: 2.2)
        let first = search()
        try expect(names(first) == ["Invoice 2.txt", "invoice 1.txt"] && !first.startedFromSaved, "first: \(names(first))")
        let again = search()
        try expect(names(again) == names(first) && again.startedFromSaved && again.foldersRead == 0, "again: read \(again.foldersRead)")
        try fm.removeItem(at: a.appendingPathComponent("One/invoice 1.txt"))
        try fm.moveItem(at: a.appendingPathComponent("Two"), to: a.appendingPathComponent("Renamed"))
        try write("4", a.appendingPathComponent("Renamed/invoice 4.txt"))
        let changed = search()
        try expect(names(changed) == ["Invoice 2.txt", "invoice 4.txt"], "after changes: \(names(changed))")
        return "\(first.foldersChecked) folders, none read twice"
    }

    private static func refusedInstantMove() throws -> String {
        let source = a.appendingPathComponent("one.txt")
        try write("one", source)
        return try refusingDetails {
            let moved = try TransferEngine(job: job(.move, [source], to: b)).run()
            try expect(moved.items.first?.kind == .rename && moved.failedCount == 0, "not instant: \(moved.items)")
            try expect(read(b.appendingPathComponent("one.txt")) == "one", "missing")
            return moved.items.first?.note ?? ""
        }
    }

    private static func refusedChangedSource() throws -> String {
        let source = a.appendingPathComponent("one.txt")
        try write("before", source)
        return try refusingDetails {
            let engine = engine(job(.move, [source], to: b))
            engine.hookAfterVerify = { _ in try write("edited", source) }
            let moved = try engine.run()
            try expect(moved.failedCount == 1, "edit not noticed")
            try expect(read(source) == "edited", "edited source lost")
            return moved.items.first?.note ?? ""
        }
    }

    // MARK: Taken names

    private static func trashed(_ root: URL) -> [String] {
        RecentlyDeleted.entries(in: root).compactMap { read($0.item) }.sorted()
    }

    private static func leftovers(_ root: URL) -> [String] {
        (fm.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { $0.contains(".bf-") }
    }

    /// Copy, move between storage and instant move.
    private static func eachWay(_ body: (TransferJob.Operation, Bool) throws -> Void) throws {
        for (operation, instant) in [(TransferJob.Operation.copy, false), (.move, false), (.copy, true), (.move, true)] {
            for root in [a!, b!] {
                try fm.removeItem(at: root)
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
            }
            try body(operation, instant)
            try expect(leftovers(a).isEmpty && leftovers(b).isEmpty, "leftovers \(leftovers(a) + leftovers(b))")
        }
    }

    private static func replaceFile() throws -> String {
        try eachWay { operation, instant in
            let source = a.appendingPathComponent("one.txt"), target = b.appendingPathComponent("one.txt")
            try write("new", source)
            try write("old", target)
            let runner = instant ? TransferEngine(job: job(operation, [source], to: b)) : engine(job(operation, [source], to: b))
            var asked: [NameConflict] = []
            runner.resolveNames = { asked = $0; return [source.path: .replace] }
            let done = try runner.run()
            try expect(done.failedCount == 0, "failed \(done.items.compactMap(\.note))")
            try expect(asked.count == 1 && asked[0].kind == .file && asked[0].oldSize == 3, "asked \(asked)")
            try expect(read(target) == "new" && trashed(b) == ["old"], "target \(read(target) ?? "-"), trash \(trashed(b))")
            try expect(fm.fileExists(atPath: source.path) == (operation == .copy), "source")
            try expect(!fm.fileExists(atPath: b.appendingPathComponent("one 2.txt").path), "kept both")
        }
        return "copied and moved, both ways"
    }

    private static func mergeFolders() throws -> String {
        try eachWay { operation, instant in
            let source = a.appendingPathComponent("Trip"), target = b.appendingPathComponent("Trip")
            try write("new", source.appendingPathComponent("same.txt"))
            try write("added", source.appendingPathComponent("Day 1/added.txt"))
            try write("new", source.appendingPathComponent("Day 1/same.txt"))
            try write("fresh", source.appendingPathComponent("Day 2/fresh.txt"))
            try write("file", source.appendingPathComponent("odd"))
            try write("old", target.appendingPathComponent("same.txt"))
            try write("old", target.appendingPathComponent("Day 1/same.txt"))
            try write("keep", target.appendingPathComponent("Day 1/keep.txt"))
            try write("inside", target.appendingPathComponent("odd/inside.txt"))
            let runner = instant ? TransferEngine(job: job(operation, [source], to: b)) : engine(job(operation, [source], to: b))
            runner.resolveNames = { $0.first?.kind == .folder ? [source.path: .replace] : nil }
            let done = try runner.run()
            try expect(done.failedCount == 0, "failed \(done.items.compactMap(\.note))")
            let expected = ["same.txt": "new", "Day 1/added.txt": "added", "Day 1/same.txt": "new", "Day 1/keep.txt": "keep",
                            "Day 2/fresh.txt": "fresh", "odd/inside.txt": "inside", "odd 2": "file"]
            for (path, text) in expected {
                try expect(read(target.appendingPathComponent(path)) == text, "\(operation) \(path): \(read(target.appendingPathComponent(path)) ?? "-")")
            }
            try expect(trashed(b) == ["old", "old"], "trash \(trashed(b))")
            try expect(fm.fileExists(atPath: source.path) == (operation == .copy), "source folder")
        }
        return "nothing lost in the folder that was there"
    }

    private static func skipAndStop() throws -> String {
        let one = a.appendingPathComponent("one.txt"), two = a.appendingPathComponent("two.txt"), three = a.appendingPathComponent("three.txt")
        for url in [one, two, three] { try write("new", url) }
        for name in ["one.txt", "two.txt"] { try write("old", b.appendingPathComponent(name)) }
        let stopped = engine(job(.copy, [one, two, three], to: b))
        stopped.resolveNames = { _ in nil }
        do {
            try stopped.run()
            throw Failure(description: "ran on")
        } catch is StoppedByUser {}
        try expect(!fm.fileExists(atPath: b.appendingPathComponent("three.txt").path), "copied after stop")
        let runner = engine(job(.move, [one, two, three], to: b))
        runner.resolveNames = { _ in [one.path: .skip, two.path: .keepBoth] }
        let done = try runner.run()
        try expect(done.sources.count == 2 && done.failedCount == 0, "job \(done.sources)")
        try expect(read(one) == "new" && read(b.appendingPathComponent("one.txt")) == "old", "skip")
        try expect(read(b.appendingPathComponent("two.txt")) == "old" && read(b.appendingPathComponent("two 2.txt")) == "new", "keep both")
        try expect(read(b.appendingPathComponent("three.txt")) == "new", "others")
        return "ok"
    }

    private static func failedReplace() throws -> String {
        let source = a.appendingPathComponent("one.txt"), target = b.appendingPathComponent("one.txt")
        try write("new", source)
        try write("old", target)
        let runner = engine(job(.move, [source], to: b))
        runner.resolveNames = { _ in [source.path: .replace] }
        runner.hookAfterCopy = { try write("bad", $0) }
        let done = try runner.run()
        try expect(done.failedCount == 1, "not refused")
        try expect(read(target) == "old" && read(source) == "new", "changed something")
        try expect(trashed(b).isEmpty && leftovers(b).isEmpty, "left \(trashed(b)) \(leftovers(b))")
        return done.items.first?.note ?? ""
    }

    private static func resumeReplace() throws -> String {
        let source = a.appendingPathComponent("one.txt"), target = b.appendingPathComponent("one.txt")
        try write("new", source)
        try write("old", target)
        let runner = engine(job(.move, [source], to: b))
        runner.resolveNames = { _ in [source.path: .replace] }
        runner.hookAfterVerify = { _ in throw CancellationError() }
        do {
            try runner.run()
            throw Failure(description: "ran on")
        } catch is CancellationError {}
        try expect(read(target) == "old" && read(source) == "new", "swapped too early")
        // Quit right after the swap, before it was written down.
        let saved = try journal(runner.job.id)
        let copy = saved.items[0].replacementURL
        try RecentlyDeleted.replace(target, with: copy, root: b)
        let done = try engine(saved).run()
        try expect(done.failedCount == 0, "failed \(done.items.compactMap(\.note))")
        try expect(read(target) == "new" && trashed(b) == ["old"] && !fm.fileExists(atPath: source.path), "after resume")
        return "ok"
    }

    private static func copyInPlace() throws -> String {
        let source = a.appendingPathComponent("one.txt")
        try write("one", source)
        let runner = TransferEngine(job: job(.copy, [source], to: a, destinationRoot: a))
        runner.resolveNames = { _ in nil }
        try runner.run()
        try expect(read(source) == "one" && read(a.appendingPathComponent("one 2.txt")) == "one", "not both")
        return "ok"
    }

    private static func archiveRoundTrip(_ format: ArchiveFormat) throws -> String {
        let tree = a.appendingPathComponent("Tree", isDirectory: true)
        try makeTree(tree)
        let expected = try snapshot(tree)
        // BetterFiles' own files and Finder junk stay out.
        try write("x", tree.appendingPathComponent(".bf-removing-x"))
        try write("x", tree.appendingPathComponent(".DS_Store"))

        let made = try ArchiveEngine(job: archiveJob(.compress, [tree], format: format)).run()
        try expect(made.failedCount == 0, "compress failed: \(made.items.map { $0.note ?? "" })")
        let archive = a.appendingPathComponent("Tree.\(format.fileExtension)")
        try expect(fm.fileExists(atPath: archive.path), "no archive")
        try fm.moveItem(at: tree, to: a.appendingPathComponent("Original"))

        let opened = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(opened.failedCount == 0, "extract failed: \(opened.items.map { $0.note ?? "" })")
        let actual = try snapshot(tree)
        try expect(actual == expected, "contents differ: \(Set(actual.keys).symmetricDifference(expected.keys).sorted())")
        let size = (try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "\(expected.count) entries identical, archive \(size / 1024) KB"
    }

    private static func severalItems() throws -> String {
        let one = a.appendingPathComponent("one.txt"), two = a.appendingPathComponent("two.txt")
        try write("1", one)
        try write("2", two)
        let made = try ArchiveEngine(job: archiveJob(.compress, [one, two], format: .zip)).run()
        try expect(made.failedCount == 0, "compress failed")
        let archive = a.appendingPathComponent("Archive.zip")
        let opened = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(opened.failedCount == 0, "extract failed")
        try expect(read(a.appendingPathComponent("Archive/one.txt")) == "1", "one missing")
        try expect(read(a.appendingPathComponent("Archive/two.txt")) == "2", "two missing")
        return "ok"
    }

    private static func corruptedArchive(_ format: ArchiveFormat) throws -> String {
        let tree = a.appendingPathComponent("Tree", isDirectory: true)
        try makeTree(tree)
        _ = try ArchiveEngine(job: archiveJob(.compress, [tree], format: format)).run()
        try fm.removeItem(at: tree)
        let archive = a.appendingPathComponent("Tree.\(format.fileExtension)")
        var data = try Data(contentsOf: archive)
        let middle = data.count / 2
        data[middle] ^= 0xFF
        data[middle + 1] ^= 0xFF
        try data.write(to: archive)
        let opened = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(opened.failedCount == 1, "corruption not detected")
        let left = try fm.contentsOfDirectory(atPath: a.path)
        try expect(left == [archive.lastPathComponent], "partial output left: \(left)")
        return opened.items.first?.note ?? ""
    }

    private static func zipEscape() throws -> String {
        let archive = a.appendingPathComponent("evil.zip")
        let zip = try Archive(url: archive, accessMode: .create)
        let payload = Data("gotcha".utf8)
        try zip.addEntry(with: "../escaped.txt", type: .file, uncompressedSize: Int64(payload.count)) { position, size in
            payload.subdata(in: Int(position)..<Int(position) + size)
        }
        let opened = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(opened.failedCount == 1, "escape not refused")
        try expect(!fm.fileExists(atPath: base.appendingPathComponent("escaped.txt").path), "file escaped")
        return opened.items.first?.note ?? ""
    }

    private static func cancelledCompress() throws -> String {
        let tree = a.appendingPathComponent("Tree", isDirectory: true)
        try makeTree(tree)
        let engine = ArchiveEngine(job: archiveJob(.compress, [tree], format: .sevenZip))
        engine.abort()
        do {
            _ = try engine.run()
            throw Failure(description: "not cancelled")
        } catch is CancellationError {}
        let left = try fm.contentsOfDirectory(atPath: a.path)
        try expect(left == ["Tree"], "left behind: \(left)")
        TransferStore.discard(engine.job)
        return "ok"
    }

    private static func passwordRoundTrip(_ format: ArchiveFormat) throws -> String {
        let tree = a.appendingPathComponent("Tree", isDirectory: true)
        try makeTree(tree)
        let expected = try snapshot(tree)
        var job = archiveJob(.compress, [tree], format: format)
        job.isProtected = true
        let made = try ArchiveEngine(job: job, password: "s3cret ü").run()
        try expect(made.failedCount == 0, "compress failed: \(made.items.map { $0.note ?? "" })")
        let archive = a.appendingPathComponent("Tree.\(format.fileExtension)")
        try expect(ArchiveInspector.needsPassword(archive), "not detected as protected")
        if format == .sevenZip { try expect(SevenZipInfo.hasEncryptedHeader(archive), "names not encrypted") }
        try fm.removeItem(at: tree)

        let missing = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(missing.items.first?.note == ArchiveError.passwordRequired.errorDescription, "no password: \(missing.items.first?.note ?? "")")
        var wrongJob = archiveJob(.extract, [archive])
        wrongJob.isProtected = true
        let wrong = try ArchiveEngine(job: wrongJob, password: "nope").run()
        try expect(wrong.failedCount == 1 && !fm.fileExists(atPath: tree.path), "wrong password accepted")
        var rightJob = archiveJob(.extract, [archive])
        rightJob.isProtected = true
        let right = try ArchiveEngine(job: rightJob, password: "s3cret ü").run()
        try expect(right.failedCount == 0, "extract failed: \(right.items.map { $0.note ?? "" })")
        try expect(try snapshot(tree) == expected, "contents differ")
        let resumed = try ArchiveEngine(job: rightJob).run()
        try expect(resumed.items.first?.note == ArchiveError.passwordNotKept.errorDescription, "resume without password")
        return "\(expected.count) entries identical; missing and wrong passwords refused"
    }

    /// RAR fixtures are copied into Documents/rar-fixtures before the self-test
    /// (they can't be created here: RAR is extract-only).
    private static func rarFixture(_ name: String) throws -> URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fixtures = docs.appendingPathComponent("rar-fixtures", isDirectory: true)
        guard fm.fileExists(atPath: fixtures.appendingPathComponent(name).path) else {
            throw Failure(description: "fixture \(name) missing from Documents/rar-fixtures")
        }
        let base = (name as NSString).deletingPathExtension.replacingOccurrences(of: #"\.part\d+$"#, with: "", options: .regularExpression)
        for file in try fm.contentsOfDirectory(atPath: fixtures.path) where file.hasPrefix(base) {
            try fm.copyItem(at: fixtures.appendingPathComponent(file), to: a.appendingPathComponent(file))
        }
        return a.appendingPathComponent(name)
    }

    private static func rar(_ name: String, password: String? = nil, check: (URL) throws -> String) throws -> String {
        let archive = try rarFixture(name)
        var job = archiveJob(.extract, [archive])
        job.isProtected = password != nil
        let result = try ArchiveEngine(job: job, password: password).run()
        try expect(result.failedCount == 0, "failed: \(result.items.map { $0.note ?? "" })")
        // Paths in `check` are relative to the test folder (several items land
        // in a folder named after the archive; one item lands as itself).
        return try check(a)
    }

    private static func rarPassword() throws -> String {
        let archive = try rarFixture("encrypted.rar")
        try expect(ArchiveInspector.needsPassword(archive), "not detected as protected")
        let missing = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(missing.items.first?.note == ArchiveError.passwordRequired.errorDescription, "no password: \(missing.items.first?.note ?? "")")
        var job = archiveJob(.extract, [archive])
        job.isProtected = true
        let wrong = try ArchiveEngine(job: job, password: "wrong").run()
        try expect(wrong.items.first?.note == ArchiveError.wrongPassword.errorDescription, "wrong: \(wrong.items.first?.note ?? "")")
        let right = try ArchiveEngine(job: job, password: "password").run()
        try expect(right.failedCount == 0, "right failed: \(right.items.map { $0.note ?? "" })")
        try expect(fm.fileExists(atPath: a.appendingPathComponent("encrypted/README.md").path), "README missing")
        try expect(fm.fileExists(atPath: a.appendingPathComponent("encrypted/LICENSE.txt").path), "LICENSE missing")
        return "missing and wrong refused, right extracted"
    }

    private static func rarFails(_ name: String, expecting error: ArchiveError) throws -> String {
        let archive = try rarFixture(name)
        let result = try ArchiveEngine(job: archiveJob(.extract, [archive])).run()
        try expect(result.items.first?.note == error.errorDescription, "got: \(result.items.first?.note ?? "")")
        let left = try fm.contentsOfDirectory(atPath: a.path).filter { !$0.hasSuffix(".rar") }
        try expect(left.isEmpty, "output left behind: \(left)")
        return error.errorDescription ?? ""
    }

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

    private static func sameStorageMove() throws -> String {
        let folder = a.appendingPathComponent("Instant", isDirectory: true)
        try write("one", folder.appendingPathComponent("1.txt"))
        try write("two", folder.appendingPathComponent("Sub/2.txt"))
        let result = try TransferEngine(job: job(.move, [folder], to: b)).run()
        try expect(result.items.count == 1 && result.items[0].kind == .rename, "not a rename: \(result.items.map(\.kind))")
        try expect(result.failedCount == 0, "failed: \(result.items[0].note ?? "")")
        try expect(read(b.appendingPathComponent("Instant/Sub/2.txt")) == "two", "dest wrong")
        try expect(!fm.fileExists(atPath: folder.path), "source remains")
        return result.items[0].note ?? ""
    }

    private static func sameStorageCopy() throws -> String {
        let source = a.appendingPathComponent("clone.txt")
        try write("clone me", source)
        let result = try TransferEngine(job: job(.copy, [source], to: b)).run()
        try expect(result.failedCount == 0 && result.items[0].sha256 != nil, "not verified")
        try expect(read(source) == "clone me" && read(b.appendingPathComponent("clone.txt")) == "clone me", "contents wrong")
        return "ok"
    }

    /// A move journaled by build 18 (no modification date, source verified
    /// but not yet removed) must still finish after updating.
    private static func oldJournalResume() throws -> String {
        let source = a.appendingPathComponent("legacy.txt")
        try write("from build 18", source)
        let first = engine(job(.move, [source], to: b))
        first.hookAfterVerify = { _ in throw CancellationError() }
        do { _ = try first.run() } catch is CancellationError {}
        // Strip the field older builds didn't write, straight from the JSON on disk.
        let file = TransferStore.journalURL(first.job.id)
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var items = object["items"] as! [[String: Any]]
        items[0].removeValue(forKey: "modifiedTime")
        object["items"] = items
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        let saved = try journal(first.job.id)
        try expect(saved.items[0].modifiedTime == nil && saved.items[0].state == .verified, "fixture wrong")
        let result = try engine(saved).run()
        try expect(result.failedCount == 0, "resume failed: \(result.items[0].note ?? "")")
        try expect(!fm.fileExists(atPath: source.path), "source remains")
        try expect(read(b.appendingPathComponent("legacy.txt")) == "from build 18", "dest wrong")
        return "ok"
    }

    /// A move planned file by file (as older builds did) and resumed on a
    /// newer build renames the files it hasn't started instead of copying them.
    private static func resumedMoveRenames() throws -> String {
        let folder = a.appendingPathComponent("Planned", isDirectory: true)
        for n in 1...3 { try write("file \(n)", folder.appendingPathComponent("\(n).txt")) }
        let first = engine(job(.move, [folder], to: b))
        first.hookAfterVerify = { _ in throw CancellationError() }
        do { _ = try first.run() } catch is CancellationError {}
        let saved = try journal(first.job.id)
        try expect(saved.items.filter { $0.kind == .file }.count == 3, "fixture wrong: \(saved.items.map(\.kind))")
        let result = try TransferEngine(job: saved).run()
        try expect(result.failedCount == 0, "failed: \(result.items.compactMap(\.note))")
        let instant = result.items.filter { $0.note == "Moved instantly on the same storage" }.count
        try expect(instant == 2, "renamed \(instant) of 2")
        for n in 1...3 {
            try expect(read(b.appendingPathComponent("Planned/\(n).txt")) == "file \(n)", "dest \(n) wrong")
        }
        try expect(!fm.fileExists(atPath: folder.path), "source remains")
        return "\(instant) renamed"
    }

    /// An update can give the app a new container folder; a journal saved
    /// before it must follow the files to their new place.
    private static func containerMoved() throws -> String {
        let source = a.appendingPathComponent("moved-home.txt")
        try write("still here", source)
        let first = engine(job(.move, [source], to: b))
        first.hookAfterCopy = { _ in throw CancellationError() }
        do { _ = try first.run() } catch is CancellationError {}
        // Rewrite the journal as if it was saved under another container ID,
        // like a journal from before an update (older builds kept no homePath).
        let home = NSHomeDirectory()
        let fake = (home as NSString).deletingLastPathComponent + "/00000000-0000-0000-0000-000000000000"
        let file = TransferStore.journalURL(first.job.id)
        let text = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(of: home.replacingOccurrences(of: "/", with: "\\/"), with: fake.replacingOccurrences(of: "/", with: "\\/"))
            .replacingOccurrences(of: home, with: fake)
        var object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        object.removeValue(forKey: "homePath")
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        try expect(try journal(first.job.id).sources[0].hasPrefix(home), "journal not rebased on load")
        let result = try engine(try journal(first.job.id)).run()
        try expect(result.failedCount == 0, "resume failed: \(result.items.map { $0.note ?? "" })")
        try expect(!fm.fileExists(atPath: source.path), "source remains")
        try expect(read(b.appendingPathComponent("moved-home.txt")) == "still here", "dest wrong")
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

    private static func ftpParsing() throws -> String {
        let unix = FTPListing.line("-rw-r--r--   1 user group  4096 Jan  5  2024 a b.txt")
        try expect(unix?.name == "a b.txt" && unix?.size == 4096 && unix?.modified != nil, "unix file")
        let folder = FTPListing.line("drwxrwxrwx 1 0 0 0 Dec 26 10:01 games")
        try expect(folder?.isDirectory == true && folder?.name == "games", "unix folder")
        let link = FTPListing.line("lrwxrwxrwx 1 a b 7 Dec 26 10:01 l -> /x/y")
        try expect(link?.isLink == true && link?.name == "l", "link")
        let windows = FTPListing.line("12-26-26  03:04PM       <DIR>          My Dir")
        try expect(windows?.isDirectory == true && windows?.name == "My Dir", "windows folder")
        let machine = FTPListing.machineLine("type=file;size=12;modify=20261226190000; x y")
        try expect(machine?.name == "x y" && machine?.size == 12 && machine?.modified != nil, "machine listing")
        for stamp in ["19700101000000", "19800101000000"] {
            guard let entry = FTPListing.machineLine("type=dir;modify=\(stamp); x") else { throw CocoaError(.featureUnsupported) }
            try expect(entry.modified != nil && FileItem(remote: entry, in: "/").modified == nil, "missing date shown")
        }
        let cairo = TimeZone(identifier: "Africa/Cairo")!, now = Date(timeIntervalSince1970: 1_798_760_040)   // 31 Dec 2026, 23:34 UTC
        let changed = FTPListing.date(stamp: "20270101013300")!
        try expect(ServerClock.guess(from: [changed], now: now, local: cairo) == cairo, "local time not noticed")
        try expect(ServerClock.guess(from: [changed], now: now, local: .gmt) == nil, "local time guessed without reason")
        try expect(ServerClock.guess(from: [now, now + 86400], now: now, local: cairo) == nil, "wrong date taken for local time")
        try expect(FTPListing.date(stamp: "20270101013300", clock: cairo) == now - 60, "local time read wrong")
        try expect(ServerClock.zone(ahead: 3) == .gmt && ServerClock.zone(ahead: 1500) == nil, "clock")
        try expect(ServerClock.zone(ahead: -18001)?.secondsFromGMT() == -18000, "clock behind")
        if let machine { try expect(FileItem(remote: machine, in: "/").modified == machine.modified, "date lost") }
        try expect(FTPListing.passivePort("Entering Passive Mode (10,0,0,2,200,13)") == 51213, "passive port")
        let address = RemoteServer.parse("ftp://me:s%40c@10.0.0.2:2121/g")
        try expect(address?.host == "10.0.0.2" && address?.port == 2121 && address?.password == "s@c", "address")
        try expect(RemoteEngine.freeName("A.zip", isDirectory: false, taken: ["a.zip", "a 2.zip"]) == "A 3.zip", "free name")
        return "ok"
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

#if DEBUG
/// Debug-only: `-BetterFilesDemoOnMyIPhone` adds a fake On My iPhone root and
/// two fake app folders (paths shaped like the real ones), so the merged view
/// can be tried on a Simulator without the system picker.
enum DemoLocations {
    static func installIfRequested(into store: LocationStore) {
        guard ProcessInfo.processInfo.arguments.contains("-BetterFilesDemoOnMyIPhone") else { return }
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Demo", isDirectory: true)
        try? fm.removeItem(at: base)
        let root = base.appendingPathComponent("Containers/Shared/AppGroup/DEMO/File Provider Storage", isDirectory: true)
        let apps = [("VLC", "AAAA"), ("Pages", "BBBB"), ("Infuse", "CCCC")]
        /// Left as "Documents", like a freshly added real app folder.
        let unnamed = "Infuse"
        do {
            for folder in ["Downloads", "Scans", "Projects/Old"] {
                try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            try Data("demo".utf8).write(to: root.appendingPathComponent("notes.txt"))
            for (name, id) in apps {
                let docs = base.appendingPathComponent("Containers/Data/Application/\(id)/Documents", isDirectory: true)
                try fm.createDirectory(at: docs, withIntermediateDirectories: true)
                try Data(name.utf8).write(to: docs.appendingPathComponent(name == unnamed ? "Movie.mkv" : "\(name) file.txt"))
            }
        } catch {
            return
        }
        // Replace earlier demo entries, then add fresh ones.
        for location in store.locations where store.url(for: location)?.path.contains("/Caches/Demo/") == true {
            store.remove(location)
        }
        store.add(pickedURL: root)
        for (name, id) in apps {
            let docs = base.appendingPathComponent("Containers/Data/Application/\(id)/Documents", isDirectory: true)
            store.add(pickedURL: docs)
            if name != unnamed, let location = store.locations.last { store.rename(location, to: name) }
        }
    }
}
#endif
