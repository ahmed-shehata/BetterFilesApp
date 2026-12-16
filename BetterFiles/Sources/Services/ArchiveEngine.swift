import CUnrar
import Foundation
import PLzmaSDK
import ZIPFoundation
import ZipArchive

/// Archive formats BetterFiles can open. ZIP and 7z can also be created; RAR
/// can only be extracted (the RAR format's licence forbids creating it).
enum ArchiveFormat: String, Codable, CaseIterable, Identifiable {
    case zip
    case sevenZip = "7z"
    case rar

    static let creatable: [ArchiveFormat] = [.zip, .sevenZip]

    var id: String { rawValue }
    var fileExtension: String { rawValue }
    var title: String {
        switch self {
        case .zip: "ZIP"
        case .sevenZip: "7z"
        case .rar: "RAR"
        }
    }

    init?(url: URL) {
        switch url.pathExtension.lowercased() {
        case "zip": self = .zip
        case "7z": self = .sevenZip
        case "rar": self = .rar
        default: return nil
        }
    }
}

enum ArchiveError: LocalizedError {
    case nothingToCompress
    case testFailed
    case unsafePath(String)
    case unreadable
    case damaged
    case passwordRequired
    case wrongPassword
    case passwordNotKept
    case cannotCreate
    case notFirstVolume
    case missingVolume
    case dictionaryTooLarge

    var errorDescription: String? {
        switch self {
        case .nothingToCompress: "There was nothing to compress."
        case .testFailed: "The new archive didn't read back correctly, so it was discarded."
        case .unsafePath(let path):
            "The archive contains an item (\((path as NSString).lastPathComponent)) that would be written outside its folder, so nothing was extracted."
        case .unreadable: "The archive is damaged or not a supported format."
        case .damaged: "The archive is damaged (its checksums don't match), so nothing was extracted."
        case .passwordRequired: "This archive needs a password."
        case .wrongPassword: "Wrong password (or the archive is damaged), so nothing was extracted."
        case .passwordNotKept: "Passwords aren't saved, so this can't resume. Start it again."
        case .cannotCreate: "RAR archives can only be extracted, not created."
        case .notFirstVolume: "This is one part of a multi-part archive. Open the first part instead (.part1.rar)."
        case .missingVolume: "A part of this multi-part archive is missing. Put all parts in the same folder."
        case .dictionaryTooLarge: "This archive needs more memory to extract than an iPhone allows."
        }
    }
}

/// Things a queued job runner provides to `TransferCenter`.
protocol JobRunner: AnyObject {
    var job: TransferJob { get }
    func run() throws -> TransferJob
    /// Called from any thread when the job is cancelled.
    func abort()
}

extension TransferEngine: JobRunner {
    func abort() {}
}

/// Compresses items into a ZIP or 7z archive, or extracts one.
///
/// Work happens in a private temporary folder; results are moved into place
/// only after they've been checked, so an interrupted or failed run never
/// leaves half an archive or half a folder behind. New archives are read back
/// in full (every checksum) before they're kept. Archive jobs restart from the
/// beginning if interrupted.
final class ArchiveEngine: JobRunner, @unchecked Sendable {
    private(set) var job: TransferJob
    private let onProgress: (TransferEngine.Progress) -> Void
    private let fm = FileManager.default

    private var progress = TransferEngine.Progress()
    private var lastReport = Date.distantPast

    // Cancellation can arrive on any thread.
    private let lock = NSLock()
    private var aborted = false
    private var cancelHandlers: [() -> Void] = []

    /// Held in memory only; never written to the journal.
    private let password: String?

    init(job: TransferJob, password: String? = nil, onProgress: @escaping (TransferEngine.Progress) -> Void = { _ in }) {
        self.job = job
        self.password = password?.isEmpty == true ? nil : password
        self.onProgress = onProgress
    }

    private var workFolder: URL {
        fm.temporaryDirectory.appendingPathComponent("Archives/\(job.id.uuidString)", isDirectory: true)
    }

    func run() throws -> TransferJob {
        try TransferStore.save(job)
        try? fm.removeItem(at: workFolder)
        defer { try? fm.removeItem(at: workFolder) }
        job.items = []
        do {
            try fm.createDirectory(at: workFolder, withIntermediateDirectories: true)
            if job.isProtected == true, password == nil { throw ArchiveError.passwordNotKept }
            switch job.operation {
            case .compress: try compress()
            case .extract: try extract()
            default: throw CocoaError(.featureUnsupported)
            }
        } catch {
            if isCancelled { throw CancellationError() }
            let note = (error as? PLzmaSDK.Exception).map { "7z: \($0.reason.isEmpty ? $0.what : $0.reason)" }
                ?? error.localizedDescription
            job.items.append(TransferItem(kind: .file, source: job.sources.first ?? "", destination: "",
                                          state: .failed, note: note))
        }
        job.finishedAt = Date()
        try TransferStore.finish(job)
        return job
    }

    func abort() {
        lock.lock()
        aborted = true
        let handlers = cancelHandlers
        lock.unlock()
        handlers.forEach { $0() }
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted || Task.isCancelled
    }

    private func checkCancelled() throws {
        if isCancelled { throw CancellationError() }
    }

    /// Runs `body`, letting `abort()` interrupt it through `cancel`.
    private func cancellable<T>(_ cancel: @escaping () -> Void, _ body: () throws -> T) throws -> T {
        lock.lock()
        cancelHandlers.append(cancel)
        let already = aborted
        lock.unlock()
        defer {
            lock.lock()
            cancelHandlers.removeAll()
            lock.unlock()
        }
        if already { throw CancellationError() }
        return try body()
    }

    // MARK: - Progress

    private func report(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.2 else { return }
        lastReport = now
        onProgress(progress)
    }

    /// Overall progress for a step that covers `share` of the job starting at `start`.
    private func setFraction(_ fraction: Double, start: Double, share: Double) {
        let total = max(progress.bytesTotal, 1)
        progress.bytesDone = Int64((start + share * min(1, max(0, fraction))) * Double(total))
        report()
    }

    // MARK: - Compress

    private struct Entry {
        let url: URL
        let path: String
        let isDirectory: Bool
        let size: Int64
    }

    private func compress() throws {
        let format = ArchiveFormat(rawValue: job.format ?? "") ?? .zip
        let sources = job.sources.map { URL(fileURLWithPath: $0) }
        let folder = URL(fileURLWithPath: job.destinationFolder, isDirectory: true)
        let entries = try collectEntries(sources)
        let files = entries.filter { !$0.isDirectory }
        guard !entries.isEmpty else { throw ArchiveError.nothingToCompress }

        progress = TransferEngine.Progress(filesTotal: files.count, bytesTotal: max(files.reduce(0) { $0 + $1.size }, 1))
        progress.verb = "Compressing"
        report(force: true)

        let name = sources.count == 1 ? sources[0].lastPathComponent : "Archive"
        let archiveName = "\(name).\(format.fileExtension)"
        let temp = workFolder.appendingPathComponent(archiveName)

        // Half the bar for writing, half for reading everything back.
        switch (format, password) {
        case (.zip, nil): try writeZip(entries, to: temp)
        case (.zip, let password?): try writeEncryptedZip(entries, to: temp, password: password)
        case (.sevenZip, _): try write7z(entries, to: temp)
        case (.rar, _): throw ArchiveError.cannotCreate
        }
        progress.verb = "Testing"
        progress.current = archiveName
        progress.filesDone = files.count
        report(force: true)
        switch (format, password) {
        case (.zip, nil): try testZip(temp)
        case (.zip, let password?):
            // Extracting it is the test: every entry is decrypted and its CRC checked.
            let check = workFolder.appendingPathComponent("Check", isDirectory: true)
            try fm.createDirectory(at: check, withIntermediateDirectories: true)
            try unzipEncrypted(temp, to: check, password: password, start: 0.5, share: 0.5)
            try? fm.removeItem(at: check)
        case (.sevenZip, _): try test7z(temp)
        case (.rar, _): throw ArchiveError.cannotCreate
        }

        let final = FileService.uniqueURL(for: archiveName, in: folder, isDirectory: false)
        try FileService.coordinateWrite(at: final, options: .forReplacing) { target in
            try fm.moveItem(at: temp, to: target)
            // PLzmaSDK leaves the archive's own date at 1970.
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        }
        let size = (try? final.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let digest = try? FileHasher.sha256(of: final)
        let fileWord = files.count == 1 ? "1 file" : "\(files.count) files"
        job.items.append(TransferItem(kind: .file, source: sources[0].path, destination: final.path, size: size,
                                      state: .done, sha256: digest?.hash,
                                      note: "\(format.title) archive of \(fileWord)\(password == nil ? "" : ", AES-256 encrypted"), every file read back and checked"))
        progress.bytesDone = progress.bytesTotal
        progress.current = ""
        report(force: true)
    }

    /// Everything to archive, downloading iCloud items first. Paths inside the
    /// archive start at each selected item's name.
    private func collectEntries(_ sources: [URL]) throws -> [Entry] {
        var entries: [Entry] = []
        for source in sources {
            try checkCancelled()
            let real = try downloaded(source)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: real.path, isDirectory: &isDirectory) else { throw TransferError.missingSource }
            let rootName = real.lastPathComponent
            if !isDirectory.boolValue {
                entries.append(Entry(url: real, path: rootName, isDirectory: false, size: fileSize(real)))
                continue
            }
            entries.append(Entry(url: real, path: rootName, isDirectory: true, size: 0))
            for relative in try relativePaths(in: real) {
                let url = real.appendingPathComponent(relative)
                var childIsDirectory: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &childIsDirectory)
                entries.append(Entry(url: url, path: "\(rootName)/\(relative)", isDirectory: childIsDirectory.boolValue,
                                     size: childIsDirectory.boolValue ? 0 : fileSize(url)))
            }
        }
        return entries
    }

    /// Paths below `folder`, skipping BetterFiles' own files. Undownloaded
    /// iCloud files are downloaded and listed under their real names.
    private func relativePaths(in folder: URL) throws -> [String] {
        // A coordinated read of the folder makes iCloud fetch its contents.
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [], error: &coordinationError) { _ in }
        if let coordinationError { throw coordinationError }

        var result: [String] = []
        guard let walker = fm.enumerator(atPath: folder.path) else { return [] }
        while let relative = walker.nextObject() as? String {
            let components = relative.split(separator: "/").map(String.init)
            guard let last = components.last else { continue }
            if components.contains(where: FileService.isInternal) || last == ".DS_Store" {
                if FileService.isInternal(last) { walker.skipDescendants() }
                continue
            }
            if last.hasPrefix("."), last.hasSuffix(".icloud") {
                // Placeholder: ".Name.icloud" stands for "Name".
                let realName = String(last.dropFirst().dropLast(".icloud".count))
                let realRelative = (components.dropLast() + [realName]).joined(separator: "/")
                _ = try downloaded(folder.appendingPathComponent(realRelative))
                result.append(realRelative)
                continue
            }
            result.append(relative)
        }
        return result.sorted()
    }

    /// Makes sure an item's contents are on this device (coordinated reads
    /// download iCloud files) and returns its URL.
    @discardableResult
    private func downloaded(_ url: URL) throws -> URL {
        try checkCancelled()
        var coordinationError: NSError?
        var resolved = url
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            resolved = readURL
        }
        if let coordinationError { throw coordinationError }
        return fm.fileExists(atPath: url.path) ? url : resolved
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func writeZip(_ entries: [Entry], to url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        var written: Int64 = 0
        let total = Double(max(progress.bytesTotal, 1))
        for entry in entries {
            try checkCancelled()
            if !entry.isDirectory {
                progress.current = (entry.path as NSString).lastPathComponent
                report(force: true)
            }
            let step = Foundation.Progress(totalUnitCount: 1)
            let base = written
            let observer = step.observe(\.fractionCompleted) { [self] step, _ in
                setFraction((Double(base) + step.fractionCompleted * Double(entry.size)) / total, start: 0, share: 0.5)
            }
            try cancellable({ step.cancel() }) {
                try archive.addEntry(with: entry.path, fileURL: entry.url, compressionMethod: .deflate, progress: step)
            }
            observer.invalidate()
            if step.isCancelled { throw CancellationError() }
            if !entry.isDirectory {
                written += entry.size
                progress.filesDone += 1
            }
        }
    }

    private func testZip(_ url: URL) throws {
        let archive = try Archive(url: url, accessMode: .read)
        let fileEntries = archive.filter { $0.type == .file }
        let total = Double(max(fileEntries.reduce(0) { $0 + $1.uncompressedSize }, 1))
        var read: UInt64 = 0
        for entry in fileEntries {
            try checkCancelled()
            let step = Foundation.Progress(totalUnitCount: 1)
            let base = read
            let observer = step.observe(\.fractionCompleted) { [self] step, _ in
                setFraction((Double(base) + step.fractionCompleted * Double(entry.uncompressedSize)) / total, start: 0.5, share: 0.5)
            }
            let checksum = try cancellable({ step.cancel() }) {
                try archive.extract(entry, skipCRC32: false, progress: step) { _ in }
            }
            observer.invalidate()
            if step.isCancelled { throw CancellationError() }
            guard checksum == entry.checksum else { throw ArchiveError.testFailed }
            read += entry.uncompressedSize
        }
    }

    private func write7z(_ entries: [Entry], to url: URL) throws {
        let delegate = SevenZipProgress { [self] path, fraction in
            progress.current = (path as NSString).lastPathComponent
            setFraction(fraction, start: 0, share: 0.5)
        }
        let encoder = try Encoder(stream: try OutStream(path: try Path(url.path)), fileType: .sevenZ,
                                  method: .LZMA2, delegate: delegate)
        try encoder.setShouldStoreModificationTime(true)
        if let password {
            // AES-256 for the contents and the file list.
            try encoder.setPassword(password)
            try encoder.setShouldEncryptContent(true)
            try encoder.setShouldEncryptHeader(true)
        }
        let paths = entries.map(\.path)
        for entry in entries {
            // Files are added one by one so BetterFiles' own files stay out.
            // Folders with files come along with them; empty folders are added
            // directly (the vendored PLzmaSDK is patched to store folders).
            if entry.isDirectory, paths.contains(where: { $0.hasPrefix(entry.path + "/") }) { continue }
            try encoder.add(path: try Path(entry.url.path), mode: .default, archivePath: try Path(entry.path))
        }
        let ok = try cancellable({ try? encoder.abort() }) {
            guard try encoder.open() else { throw ArchiveError.nothingToCompress }
            return try encoder.compress()
        }
        try checkCancelled()
        guard ok else { throw ArchiveError.testFailed }
    }

    private func test7z(_ url: URL) throws {
        let delegate = SevenZipProgress { [self] _, fraction in setFraction(fraction, start: 0.5, share: 0.5) }
        let decoder = try Decoder(stream: try InStream(path: try Path(url.path)), fileType: .sevenZ, delegate: delegate)
        if let password { try decoder.setPassword(password) }
        let ok = try cancellable({ try? decoder.abort() }) {
            guard try decoder.open() else { throw ArchiveError.testFailed }
            return try decoder.test()
        }
        try checkCancelled()
        guard ok else { throw ArchiveError.testFailed }
    }

    // MARK: - Extract

    private func extract() throws {
        let archive = URL(fileURLWithPath: job.sources[0])
        let folder = URL(fileURLWithPath: job.destinationFolder, isDirectory: true)
        guard let format = ArchiveFormat(url: archive) else { throw ArchiveError.unreadable }
        let output = workFolder.appendingPathComponent("Output", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)

        let size = fileSize(archive)
        progress = TransferEngine.Progress(filesTotal: 1, bytesTotal: max(size, 1))
        progress.verb = "Extracting"
        progress.current = archive.lastPathComponent
        report(force: true)

        var coordinationError: NSError?
        var extractError: Error?
        NSFileCoordinator().coordinate(readingItemAt: archive, options: [], error: &coordinationError) { readURL in
            do {
                switch format {
                case .zip:
                    if SSZipArchive.isFilePasswordProtected(atPath: readURL.path) {
                        guard let password else { throw ArchiveError.passwordRequired }
                        try unzipEncrypted(readURL, to: output, password: password, start: 0, share: 1)
                    } else {
                        try extractZip(readURL, to: output)
                    }
                case .sevenZip: try extract7z(readURL, to: output)
                case .rar: try extractRar(readURL, to: output)
                }
            } catch let error as ArchiveError {
                extractError = error
            } catch {
                extractError = isCancelled ? CancellationError() : ArchiveError.damaged
            }
        }
        if let error = coordinationError ?? extractError { throw error }
        try checkCancelled()

        // Leave out Mac metadata folders.
        for junk in ["__MACOSX", ".DS_Store"] {
            try? fm.removeItem(at: output.appendingPathComponent(junk))
        }
        let top = try fm.contentsOfDirectory(at: output, includingPropertiesForKeys: [.isDirectoryKey])
        let fileCount = countFiles(in: output)

        // One item comes out as itself; several go into a folder named after the archive.
        let placed: URL
        if top.count == 1, let only = top.first {
            let isDirectory = (try? only.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            placed = FileService.uniqueURL(for: only.lastPathComponent, in: folder, isDirectory: isDirectory)
            try FileService.coordinateWrite(at: placed, options: .forReplacing) { target in
                try fm.moveItem(at: only, to: target)
            }
        } else {
            let name = archive.deletingPathExtension().lastPathComponent
            placed = FileService.uniqueURL(for: name, in: folder, isDirectory: true)
            try FileService.coordinateWrite(at: placed, options: .forReplacing) { target in
                try fm.moveItem(at: output, to: target)
            }
        }
        let fileWord = fileCount == 1 ? "1 file" : "\(fileCount) files"
        job.items.append(TransferItem(kind: .file, source: archive.path, destination: placed.path, size: size,
                                      state: .done, note: "Extracted \(fileWord), checksums verified"))
        progress.filesDone = 1
        progress.bytesDone = progress.bytesTotal
        progress.current = ""
        report(force: true)
    }

    private func extractZip(_ archive: URL, to output: URL) throws {
        let step = Foundation.Progress(totalUnitCount: 1)
        let observer = step.observe(\.fractionCompleted) { [self] step, _ in
            setFraction(step.fractionCompleted, start: 0, share: 1)
        }
        defer { observer.invalidate() }
        do {
            // Checks every CRC, and refuses entries that would land outside `output`.
            try cancellable({ step.cancel() }) {
                try fm.unzipItem(at: archive, to: output, skipCRC32: false, progress: step)
            }
        } catch Archive.ArchiveError.unreadableArchive {
            throw ArchiveError.unreadable
        } catch let error as CocoaError where error.code == .fileReadInvalidFileName {
            throw ArchiveError.unsafePath(error.userInfo[NSFilePathErrorKey] as? String ?? "")
        }
        if step.isCancelled { throw CancellationError() }
    }

    private func extract7z(_ archive: URL, to output: URL) throws {
        let delegate = SevenZipProgress { [self] path, fraction in
            if !path.isEmpty { progress.current = (path as NSString).lastPathComponent }
            setFraction(fraction, start: 0, share: 1)
        }
        if password == nil, SevenZipInfo.hasEncryptedHeader(archive) { throw ArchiveError.passwordRequired }
        let decoder = try Decoder(stream: try InStream(path: try Path(archive.path)), fileType: .sevenZ, delegate: delegate)
        if let password { try decoder.setPassword(password) }
        let ok = try cancellable({ try? decoder.abort() }) { () throws -> Bool in
            let opened: Bool
            do { opened = try decoder.open() } catch { opened = false }
            guard opened else { throw password == nil ? ArchiveError.unreadable : ArchiveError.wrongPassword }
            // Refuse anything that could escape the output folder.
            let items = try decoder.items()
            for index in 0..<items.count {
                let item = try items.item(at: index)
                if item.encrypted, password == nil { throw ArchiveError.passwordRequired }
                let path = try item.path().description
                if ArchivePaths.isUnsafe(path) { throw ArchiveError.unsafePath(path) }
            }
            do {
                return try decoder.extract(to: try Path(output.path))
            } catch {
                if password != nil, !isCancelled { throw ArchiveError.wrongPassword }
                throw error
            }
        }
        try checkCancelled()
        guard ok else { throw password == nil ? ArchiveError.damaged : ArchiveError.wrongPassword }
    }

    // MARK: - Password-protected ZIP (AES-256, via SSZipArchive)

    private func writeEncryptedZip(_ entries: [Entry], to url: URL, password: String) throws {
        let zip = SSZipArchive(path: url.path)
        guard zip.open() else { throw CocoaError(.fileWriteUnknown) }
        let total = Double(max(progress.bytesTotal, 1))
        var written: Int64 = 0
        for entry in entries {
            try checkCancelled()
            if entry.isDirectory {
                // Folder entries hold no data, so they aren't encrypted (as other tools do).
                guard zip.writeFolder(atPath: entry.url.path, withFolderName: entry.path, withPassword: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                continue
            }
            progress.current = (entry.path as NSString).lastPathComponent
            report(force: true)
            guard zip.writeFile(atPath: entry.url.path, withFileName: entry.path, compressionLevel: -1,
                                password: password, aes: true) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: entry.url.path])
            }
            written += entry.size
            progress.filesDone += 1
            setFraction(Double(written) / total, start: 0, share: 0.5)
        }
        guard zip.close() else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Extracts a password-protected ZIP. Every entry's CRC is checked and
    /// paths are kept inside `output`.
    private func unzipEncrypted(_ archive: URL, to output: URL, password: String, start: Double, share: Double) throws {
        guard SSZipArchive.isPasswordValidForArchive(atPath: archive.path, password: password, error: nil) else {
            throw ArchiveError.wrongPassword
        }
        let delegate = ZipProgress(
            shouldContinue: { [self] in !isCancelled },
            progress: { [self] loaded, total in setFraction(Double(loaded) / Double(max(total, 1)), start: start, share: share) }
        )
        var error: NSError?
        let ok = SSZipArchive.unzipFile(atPath: archive.path, toDestination: output.path, preserveAttributes: true,
                                        overwrite: false, password: password, error: &error, delegate: delegate)
        try checkCancelled()
        guard ok else { throw ArchiveError.damaged }
    }

    // MARK: - RAR (extract only, via UnRAR)

    private func extractRar(_ archive: URL, to output: URL) throws {
        try downloadOtherParts(of: archive)

        // List first: refuse unsafe paths and learn the size for progress.
        let listing = RarListing()
        var headersEncrypted: Int32 = 0
        let listed = withOptionalCString(password) { password in
            bf_rar_list(archive.path, password, &headersEncrypted, { context, entry in
                guard let context, let entry else { return 1 }
                let listing = Unmanaged<RarListing>.fromOpaque(context).takeUnretainedValue()
                listing.add(name: String(cString: entry.pointee.name), size: entry.pointee.size,
                            encrypted: entry.pointee.is_encrypted != 0)
                return 0
            }, Unmanaged.passUnretained(listing).toOpaque())
        }
        try throwRarError(listed, anyEncrypted: listing.anyEncrypted || headersEncrypted != 0)
        if let unsafe = listing.names.first(where: ArchivePaths.isUnsafe) { throw ArchiveError.unsafePath(unsafe) }
        if listing.anyEncrypted, password == nil { throw ArchiveError.passwordRequired }

        let total = Double(max(listing.totalSize, 1))
        let tracker = RarProgress { [self] bytes in
            setFraction(Double(bytes) / total, start: 0, share: 1)
            return isCancelled
        }
        let extracted = try cancellable({ tracker.cancel() }) {
            withOptionalCString(password) { password in
                bf_rar_extract(archive.path, output.path, password, { context, bytes in
                    guard let context else { return 1 }
                    return Unmanaged<RarProgress>.fromOpaque(context).takeUnretainedValue().add(bytes) ? 1 : 0
                }, Unmanaged.passUnretained(tracker).toOpaque())
            }
        }
        try throwRarError(extracted, anyEncrypted: listing.anyEncrypted || headersEncrypted != 0)
    }

    private func throwRarError(_ code: Int32, anyEncrypted: Bool) throws {
        switch code {
        case BF_RAR_OK: return
        case BF_RAR_ABORTED: throw CancellationError()
        case BF_RAR_MISSING_PASSWORD: throw password == nil ? ArchiveError.passwordRequired : ArchiveError.wrongPassword
        case BF_RAR_BAD_PASSWORD: throw ArchiveError.wrongPassword
        case BF_RAR_BAD_DATA: throw password != nil && anyEncrypted ? ArchiveError.wrongPassword : ArchiveError.damaged
        case BF_RAR_BAD_ARCHIVE, BF_RAR_UNKNOWN_FORMAT, BF_RAR_EOPEN: throw ArchiveError.unreadable
        case BF_RAR_ECREATE: throw CocoaError(.fileWriteUnknown)
        case BF_RAR_LARGE_DICT: throw ArchiveError.dictionaryTooLarge
        case BF_RAR_NOT_FIRST_VOLUME: throw ArchiveError.notFirstVolume
        case BF_RAR_MISSING_VOLUME: throw ArchiveError.missingVolume
        default: throw isCancelled ? CancellationError() : ArchiveError.damaged
        }
    }

    /// Multi-part RARs ("name.part1.rar", "name.part2.rar"...): make sure every
    /// part is on this device before UnRAR looks for it.
    private func downloadOtherParts(of archive: URL) throws {
        let name = archive.lastPathComponent
        guard let range = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) else { return }
        let stem = String(name[..<range.lowerBound])
        let folder = archive.deletingLastPathComponent()
        let siblings = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for sibling in siblings {
            var candidate = sibling
            if candidate.hasPrefix("."), candidate.hasSuffix(".icloud") {
                candidate = String(candidate.dropFirst().dropLast(".icloud".count))
            }
            if candidate != name, candidate.hasPrefix(stem + "."),
               candidate.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                try downloaded(folder.appendingPathComponent(candidate))
            }
        }
    }

    private func countFiles(in folder: URL) -> Int {
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var count = 0
        while let url = walker.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { count += 1 }
        }
        return count
    }
}

/// Forwards PLzmaSDK progress (any thread) to a closure.
private final class SevenZipProgress: EncoderDelegate, DecoderDelegate, @unchecked Sendable {
    private let handler: (String, Double) -> Void
    init(_ handler: @escaping (String, Double) -> Void) { self.handler = handler }
    func encoder(encoder: Encoder, path: String, progress: Double) { handler(path, progress) }
    func decoder(decoder: Decoder, path: String, progress: Double) { handler(path, progress) }
}

/// Path checks shared by the extractors.
enum ArchivePaths {
    /// True for paths that could land outside the extraction folder.
    static func isUnsafe(_ path: String) -> Bool {
        let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        return path.hasPrefix("/") || path.hasPrefix("\\") || parts.contains("..")
    }
}

/// Looks at a 7z file's end header: an encrypted file list is stored as an
/// encoded header whose coder is AES (06 F1 07 01).
enum SevenZipInfo {
    static func hasEncryptedHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let start = try? handle.read(upToCount: 32), start.count == 32,
              start.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) else { return false }
        func uint64(_ offset: Int) -> UInt64 {
            start.subdata(in: offset..<offset + 8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        }
        let nextOffset = uint64(12), nextSize = uint64(20)
        guard nextSize > 0, nextSize < 1 << 20, nextOffset < UInt64.max - 32 else { return false }
        guard (try? handle.seek(toOffset: 32 + nextOffset)) != nil,
              let header = try? handle.read(upToCount: Int(nextSize)), header.first == 0x17 else { return false }
        let aes: [UInt8] = [0x06, 0xF1, 0x07, 0x01]
        let bytes = [UInt8](header)
        return bytes.count >= 4 && (0...(bytes.count - 4)).contains { Array(bytes[$0..<$0 + 4]) == aes }
    }
}

/// Answers "does this archive need a password?" before extracting, so the
/// app can ask first. Reads under file coordination (downloads iCloud files).
enum ArchiveInspector {
    static func needsPassword(_ url: URL) -> Bool {
        guard let format = ArchiveFormat(url: url) else { return false }
        var result = false
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { readURL in
            switch format {
            case .zip:
                result = SSZipArchive.isFilePasswordProtected(atPath: readURL.path)
            case .sevenZip:
                if SevenZipInfo.hasEncryptedHeader(readURL) { result = true; return }
                guard let stream = try? InStream(path: try Path(readURL.path)),
                      let decoder = try? Decoder(stream: stream, fileType: .sevenZ),
                      (try? decoder.open()) == true, let items = try? decoder.items() else { return }
                result = (0..<items.count).contains { (try? items.item(at: $0))?.encrypted == true }
            case .rar:
                let listing = RarListing()
                var headersEncrypted: Int32 = 0
                let code = bf_rar_list(readURL.path, nil, &headersEncrypted, { context, entry in
                    guard let context, let entry else { return 1 }
                    Unmanaged<RarListing>.fromOpaque(context).takeUnretainedValue()
                        .add(name: "", size: 0, encrypted: entry.pointee.is_encrypted != 0)
                    return 0
                }, Unmanaged.passUnretained(listing).toOpaque())
                result = code == BF_RAR_MISSING_PASSWORD || headersEncrypted != 0 || listing.anyEncrypted
            }
        }
        return result
    }
}

private func withOptionalCString<T>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    guard let string else { return body(nil) }
    return string.withCString { body($0) }
}

/// Collects a RAR listing from the C callback.
private final class RarListing {
    private(set) var names: [String] = []
    private(set) var totalSize: Int64 = 0
    private(set) var anyEncrypted = false
    func add(name: String, size: Int64, encrypted: Bool) {
        names.append(name)
        totalSize += size
        anyEncrypted = anyEncrypted || encrypted
    }
}

/// Counts unpacked RAR bytes and carries cancellation into the C callback.
private final class RarProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var cancelled = false
    private let report: (Int64) -> Bool
    init(_ report: @escaping (Int64) -> Bool) { self.report = report }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    /// Returns true to abort.
    func add(_ count: Int64) -> Bool {
        lock.lock()
        bytes += count
        let total = bytes, stop = cancelled
        lock.unlock()
        return report(total) || stop
    }
}

/// SSZipArchive delegate: progress and stopping between entries.
private final class ZipProgress: NSObject, SSZipArchiveDelegate, @unchecked Sendable {
    private let shouldContinue: () -> Bool
    private let progress: (UInt64, UInt64) -> Void
    init(shouldContinue: @escaping () -> Bool, progress: @escaping (UInt64, UInt64) -> Void) {
        self.shouldContinue = shouldContinue
        self.progress = progress
    }
    func zipArchiveShouldUnzipFile(at fileIndex: Int, totalFiles: Int, archivePath: String, fileInfo: unz_file_info) -> Bool {
        shouldContinue()
    }
    func zipArchiveProgressEvent(_ loaded: UInt64, total: UInt64) {
        progress(loaded, total)
    }
}
