import BackgroundTasks
import Foundation
import os

/// Keeps a transfer running after the user leaves the app (iOS 26+).
///
/// Uses `BGContinuedProcessingTask`: iOS shows the job as a system Live Activity
/// (Lock Screen and Dynamic Island) with our title, subtitle and progress, and
/// lets the user cancel it there. Cancelling, or the system ending the task,
/// calls `onExpire`. The job itself keeps going: it pauses with the app and
/// continues when BetterFiles is opened again.
@available(iOS 26.0, *)
final class ContinuedTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private var task: BGContinuedProcessingTask?
    private var title: String
    private var subtitle = ""
    private var fraction: Double = 0
    private var completed: Bool?
    private let onExpire: @Sendable () -> Void

    private init(title: String, onExpire: @escaping @Sendable () -> Void) {
        self.title = title
        self.onExpire = onExpire
    }

    /// Registers and submits a task for this job. Must be called from the
    /// foreground in response to a user action. Returns nil if iOS can't run
    /// it right now (the caller falls back to a short background task).
    static func begin(for job: TransferJob, onExpire: @escaping @Sendable () -> Void) -> ContinuedTransfer? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        // Unique per run: registering the same identifier twice terminates the app.
        let identifier = "\(bundleID).transfer.\(job.id.uuidString.prefix(8))-\(UUID().uuidString.prefix(8))"
        let wrapper = ContinuedTransfer(title: job.title, onExpire: onExpire)

        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Logger.transfers.notice("Continued processing task launched by the system")
            wrapper.attach(task)
        }
        guard registered else {
            Logger.transfers.error("Continued processing: could not register \(identifier, privacy: .public)")
            return nil
        }

        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: job.title, subtitle: "Starting…")
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Logger.transfers.error("Continued processing unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return wrapper
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        lock.lock()
        defer { lock.unlock() }
        task.expirationHandler = { [weak self, onExpire] in
            self?.expire()
            onExpire()
        }
        task.progress.totalUnitCount = 1000
        if let completed {
            // The job finished before iOS started the task.
            task.progress.completedUnitCount = 1000
            task.setTaskCompleted(success: completed)
            return
        }
        self.task = task
        apply()
    }

    func update(fraction: Double, subtitle: String) {
        lock.lock()
        defer { lock.unlock() }
        self.fraction = fraction
        self.subtitle = subtitle
        apply()
    }

    func finish(success: Bool, summary: String) {
        lock.lock()
        defer { lock.unlock() }
        guard completed == nil else { return }
        completed = success
        if let task {
            task.updateTitle(title, subtitle: summary)
            task.progress.completedUnitCount = 1000
            task.setTaskCompleted(success: success)
            self.task = nil
        }
    }

    /// iOS ended the task. Say the job is paused, not failed, then hand it back.
    private func expire() {
        lock.lock()
        defer { lock.unlock() }
        guard completed == nil, let task else { return }
        completed = false
        task.updateTitle(title, subtitle: "Paused · continues when you open BetterFiles")
        task.setTaskCompleted(success: false)
        self.task = nil
    }

    /// Call with the lock held.
    private func apply() {
        guard let task else { return }
        task.progress.completedUnitCount = Int64((fraction * 1000).rounded())
        if task.subtitle != subtitle || task.title != title {
            task.updateTitle(title, subtitle: subtitle)
        }
    }
}
