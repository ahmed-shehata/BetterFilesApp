import Foundation
import Observation
import UIKit

/// Queues and runs transfer jobs one at a time in the background, and keeps
/// interrupted jobs so they can be resumed.
@MainActor
@Observable
final class TransferCenter {
    struct Active {
        let job: TransferJob
        var progress: TransferEngine.Progress
    }

    private(set) var active: Active?
    private(set) var lastFinished: TransferJob?
    private(set) var interrupted: [TransferJob] = []
    /// Bumped whenever a job changes files on disk, so open folders reload.
    private(set) var revision = 0

    private var queue: [TransferJob] = []
    private var work: Task<TransferJob?, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        interrupted = TransferStore.unfinished()
    }

    func start(_ operation: TransferJob.Operation, sources: [URL], to folder: URL, sourceRoot: URL, destinationRoot: URL) {
        let job = TransferJob(
            operation: operation,
            sources: sources.map(\.path),
            destinationFolder: folder.path,
            sourceRoot: sourceRoot.path,
            destinationRoot: destinationRoot.path
        )
        queue.append(job)
        pump()
    }

    func resume(_ job: TransferJob) {
        interrupted.removeAll { $0.id == job.id }
        queue.append(job)
        pump()
    }

    func discard(_ job: TransferJob) {
        interrupted.removeAll { $0.id == job.id }
        TransferStore.discard(job)
    }

    func cancel() {
        work?.cancel()
    }

    func dismissLastFinished() {
        lastFinished = nil
    }

    private func pump() {
        guard work == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        active = Active(job: job, progress: TransferEngine.Progress())
        lastFinished = nil
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "BetterFiles transfer") { [weak self] in
            // Out of background time: stop cleanly; the journal lets it resume.
            Task { @MainActor in self?.work?.cancel() }
        }

        let task = Task.detached(priority: .userInitiated) { [weak self] () -> TransferJob? in
            let engine = TransferEngine(job: job) { progress in
                Task { @MainActor [weak self] in self?.active?.progress = progress }
            }
            do {
                return try engine.run()
            } catch is CancellationError {
                // Cancelled or out of time: keep the journal for resuming.
                try? TransferStore.save(engine.job)
                return nil
            } catch {
                // Couldn't even plan the job (e.g. a folder into itself): report it.
                var failed = engine.job
                failed.items.append(TransferItem(kind: .file, source: job.sources.first ?? "", destination: "",
                                                 state: .failed, note: error.localizedDescription))
                failed.finishedAt = Date()
                try? TransferStore.finish(failed)
                return failed
            }
        }
        work = task
        Task {
            let result = await task.value
            finish(job: job, result: result)
        }
    }

    private func finish(job: TransferJob, result: TransferJob?) {
        if let result {
            lastFinished = result
            if result.failedCount == 0 {
                // Successes clear themselves; failures stay until dismissed.
                Task {
                    try? await Task.sleep(for: .seconds(6))
                    if lastFinished?.id == result.id { lastFinished = nil }
                }
            }
        } else if let saved = TransferStore.unfinished().first(where: { $0.id == job.id }) {
            interrupted.append(saved)
        }
        active = nil
        work = nil
        revision += 1
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        pump()
    }
}
