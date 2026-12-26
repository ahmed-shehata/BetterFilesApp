import SwiftUI

/// Fetches files from a server to a temporary folder for the share sheet.
/// They're deleted afterwards.
@MainActor
@Observable
final class RemoteShare: Identifiable {
    private(set) var progress = TransferEngine.Progress()
    private(set) var problem: String?
    let title: String

    @ObservationIgnored private let engine: FTPEngine
    @ObservationIgnored private let folder: URL

    private nonisolated static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Sharing", isDirectory: true)
    }

    /// Anything left from last time, e.g. if the app was closed while sharing.
    nonisolated static func removeLeftovers() {
        try? FileManager.default.removeItem(at: root)
    }

    init(paths: [String], server: FTPServer) {
        title = paths.count == 1 ? "“\(FTPClient.name(paths[0]))”" : "\(paths.count) files"
        folder = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var job = TransferJob(operation: .download, sources: paths, destinationFolder: folder.path, sourceRoot: "/", destinationRoot: folder.path)
        job.serverID = server.id
        let relay = Relay()
        engine = FTPEngine(job: job) { progress in Task { @MainActor in relay.share?.progress = progress } }
        engine.keepsRecord = false
        relay.share = self
    }

    /// The engine reports from its own thread, and is made before `self` is ready.
    private final class Relay: @unchecked Sendable { weak var share: RemoteShare? }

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

/// Progress while files are fetched, then the system share sheet.
struct RemoteShareView: View {
    let share: RemoteShare

    @Environment(\.dismiss) private var dismiss
    @Environment(TransferCenter.self) private var transfers
    @State private var files: [URL]?

    var body: some View {
        VStack(spacing: 14) {
            if let problem = share.problem {
                Label("Couldn't Share \(share.title)", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(problem).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("OK") { dismiss() }.buttonStyle(.borderedProminent)
            } else {
                Text("Getting \(share.title) ready").font(.headline).lineLimit(1).truncationMode(.middle)
                ProgressView(value: share.progress.overallFraction)
                Text(share.progress.problem ?? share.progress.speedText ?? "Connecting…")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(share.progress.problem == nil ? Color.secondary : .orange)
                Button("Cancel", role: .cancel) { dismiss() }
            }
        }
        .padding(24)
        .presentationDetents([.height(220)])
        .interactiveDismissDisabled()
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            let files = await share.fetch()
            UIApplication.shared.isIdleTimerDisabled = transfers.active != nil
            guard let files else { return }
            guard !Task.isCancelled else { return share.discard() }
            self.files = files
            dismiss()
        }
        .onDisappear {
            // Only now: a share sheet opened over this one would close along with it.
            guard let files else { return }
            Task {
                await AlertPresenter.share(files)
                // Some apps keep reading for a moment after the sheet closes.
                try? await Task.sleep(for: .seconds(60))
                share.discard()
            }
        }
    }
}
