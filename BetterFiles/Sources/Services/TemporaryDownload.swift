import Foundation
import Observation

/// Fetches files from a server to a temporary folder, for sharing or previewing.
/// They're deleted afterwards.
@MainActor
@Observable
final class TemporaryDownload: Identifiable {
    private(set) var progress = TransferEngine.Progress()
    private(set) var problem: String?
    let title: String

    @ObservationIgnored private let engine: RemoteEngine
    @ObservationIgnored private let folder: URL

    private nonisolated static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Anything left from last time, e.g. if the app was closed while sharing.
    nonisolated static func removeLeftovers() {
        try? FileManager.default.removeItem(at: root)
    }

    init(paths: [String], server: RemoteServer) {
        title = paths.count == 1 ? "“\(RemotePath.name(paths[0]))”" : "\(paths.count) files"
        folder = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var job = TransferJob(operation: .download, sources: paths, destinationFolder: folder.path, sourceRoot: "/", destinationRoot: folder.path)
        job.serverID = server.id
        let relay = Relay()
        engine = RemoteEngine(job: job) { progress in Task { @MainActor in relay.download?.progress = progress } }
        engine.keepsRecord = false
        relay.download = self
    }

    /// The engine reports from its own thread, and is made before `self` is ready.
    private final class Relay: @unchecked Sendable { weak var download: TemporaryDownload? }

    /// Returns the files, or nil if it was cancelled or failed.
    func fetch() async -> [URL]? {
        let folder = folder, engine = engine
        do {
            let result = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    return try engine.run()
                }.value
            } onCancel: {
                engine.abort()
            }
            // Sharing only some of them could go unnoticed.
            if let failed = result.items.first(where: { $0.state == .failed }) {
                problem = failed.note ?? "The file couldn't be downloaded."
                discard()
                return nil
            }
            return result.items.map { URL(fileURLWithPath: $0.destination) }
        } catch {
            if !(error is CancellationError) { problem = error.localizedDescription }
            discard()
            return nil
        }
    }

    func discard() {
        try? FileManager.default.removeItem(at: folder)
    }
}
