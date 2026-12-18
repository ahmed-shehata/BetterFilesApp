import Foundation
import Observation
import UIKit
import os

extension Logger {
    static let transfers = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterFiles", category: "transfers")
}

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
    /// Archive passwords by job, kept in memory only.
    private var passwords: [UUID: String] = [:]
    private var work: Task<TransferJob?, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// iOS 26+ continued-processing task (system Live Activity). Stored untyped
    /// because the class is only available on iOS 26.
    private var continued: AnyObject?

    init() {
        interrupted = TransferStore.unfinished()
        // Back in the app with a job still going: cover the next trip to the background too.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.renewBackgroundExecution() }
        }
    }

    func start(_ operation: TransferJob.Operation, sources: [URL], to folder: URL, sourceRoot: URL, destinationRoot: URL,
               destinationName: String? = nil) {
        var job = TransferJob(
            operation: operation,
            sources: sources.map(\.path),
            destinationFolder: folder.path,
            sourceRoot: sourceRoot.path,
            destinationRoot: destinationRoot.path
        )
        job.destinationName = destinationName
        queue.append(job)
        pump()
    }

    func compress(_ sources: [URL], format: ArchiveFormat, in folder: URL, root: URL, password: String? = nil) {
        var job = TransferJob(operation: .compress, sources: sources.map(\.path), destinationFolder: folder.path,
                              sourceRoot: root.path, destinationRoot: root.path)
        job.format = format.rawValue
        enqueue(job, password: password)
    }

    func uncompress(_ archive: URL, root: URL, password: String? = nil) {
        let job = TransferJob(operation: .extract, sources: [archive.path],
                              destinationFolder: archive.deletingLastPathComponent().path,
                              sourceRoot: root.path, destinationRoot: root.path)
        enqueue(job, password: password)
    }

    private func enqueue(_ job: TransferJob, password: String?) {
        var job = job
        if let password, !password.isEmpty {
            job.isProtected = true
            passwords[job.id] = password
        }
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
        passwords[job.id] = nil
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
        beginBackgroundExecution(for: job)
        let password = passwords[job.id]

        let task = Task.detached(priority: .userInitiated) { [weak self] () -> TransferJob? in
            let report: (TransferEngine.Progress) -> Void = { progress in
                Task { @MainActor [weak self] in self?.update(progress) }
            }
            let runner: JobRunner = job.operation.isArchive
                ? ArchiveEngine(job: job, password: password, onProgress: report)
                : TransferEngine(job: job, onProgress: report)
            do {
                return try await withTaskCancellationHandler {
                    try runner.run()
                } onCancel: {
                    runner.abort()
                }
            } catch is CancellationError {
                // Cancelled or out of time: keep the journal for resuming.
                try? TransferStore.save(runner.job)
                return nil
            } catch {
                // Couldn't even plan the job (e.g. a folder into itself): report it.
                var failed = runner.job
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
        if result != nil { passwords[job.id] = nil }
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
        endBackgroundExecution(result: result)
        pump()
    }

    private func update(_ progress: TransferEngine.Progress) {
        active?.progress = progress
        if #available(iOS 26.0, *), let continued = continued as? ContinuedTransfer {
            let subtitle = progress.current.isEmpty ? progress.positionText : "\(progress.positionText) · \(progress.verb) \(progress.current)"
            continued.update(fraction: progress.overallFraction, subtitle: subtitle)
        }
    }

    // MARK: - Background execution

    /// Prefers iOS 26's continued processing (keeps running, system Live
    /// Activity with progress and cancel). Otherwise asks for the usual short
    /// background time; if that runs out the job stops and can be resumed.
    ///
    /// When iOS ends the background time, the job is NOT cancelled:
    /// the app is simply suspended mid-job and carries on when reopened.
    /// If iOS quits the app instead, the journal resumes it on next launch.
    private func beginBackgroundExecution(for job: TransferJob) {
        if #available(iOS 26.0, *),
           let task = ContinuedTransfer.begin(for: job, onExpire: { [weak self] in
               Task { @MainActor in self?.backgroundTimeEnded() }
           }) {
            continued = task
            Logger.transfers.notice("Started \(job.title, privacy: .public) with continued processing")
            return
        }
        Logger.transfers.notice("Started \(job.title, privacy: .public) with short background time")
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "BetterFiles transfer") { [weak self] in
            // Must end the task right away, or iOS quits the app.
            MainActor.assumeIsolated { self?.backgroundTimeEnded() }
        }
    }

    /// iOS took back the background time (or the user stopped the Live Activity).
    /// Keep the job's place instead of failing it.
    private func backgroundTimeEnded() {
        Logger.transfers.notice("Background time ended; job pauses with the app and continues when it's reopened")
        continued = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func renewBackgroundExecution() {
        guard let job = active?.job, work != nil, continued == nil, backgroundTask == .invalid else { return }
        Logger.transfers.notice("Renewing background time for \(job.title, privacy: .public)")
        beginBackgroundExecution(for: job)
    }

    private func endBackgroundExecution(result: TransferJob?) {
        if let result {
            let seconds = (result.finishedAt ?? Date()).timeIntervalSince(result.createdAt)
            Logger.transfers.notice("Finished \(result.doneCount) done, \(result.failedCount) failed in \(seconds, format: .fixed(precision: 1))s")
        } else {
            Logger.transfers.notice("Stopped; journal kept for resume")
        }
        if #available(iOS 26.0, *), let task = continued as? ContinuedTransfer {
            let summary: String
            if let result {
                summary = result.failedCount == 0
                    ? (result.operation.isArchive ? "Done · checked" : "Done · \(result.doneCount) verified")
                    : "\(result.doneCount) verified, \(result.failedCount) failed"
            } else {
                summary = "Stopped · open BetterFiles to resume"
            }
            task.finish(success: result != nil && result?.failedCount == 0, summary: summary)
        }
        continued = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}

extension TransferEngine.Progress {
    /// "3 of 4" while the third file is being worked on; "4 of 4" once done.
    var positionText: String {
        let position = current.isEmpty ? filesDone : min(filesDone + 1, max(filesTotal, 1))
        return "\(position) of \(filesTotal)"
    }
}
