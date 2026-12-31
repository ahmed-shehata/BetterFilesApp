import Foundation
import Observation
import UIKit
import UserNotifications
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
    /// Dropped connections and failed copies the user hasn't seen yet.
    private var alerts: [TransferAlert] = []
    private var isShowingAlerts = false
    /// Why an interrupted job stopped, when it wasn't the user's choice.
    private(set) var stopReasons: [UUID: String] = [:]
    private(set) var interrupted: [TransferJob] = []
    /// Set by "Show" until the folder has opened and pointed out the new items.
    private(set) var revealing: Reveal?
    /// The folder on screen, so "Show" can tell whether it got there.
    @ObservationIgnored var openFolder: (path: String, serverID: UUID?)?
    /// Files from the share sheet that still need a place.
    private(set) var shared: SharedInbox.Batch?
    /// Bumped whenever a job changes files on disk, so open folders reload.
    private(set) var revision = 0

    /// Called when files have been moved, so favorites can follow.
    @ObservationIgnored var onMove: ((TransferJob) -> Void)?

    private var queue: [TransferJob] = []
    /// Jobs that lost their connection while the app was off screen or the
    /// device was locked. They carry on by themselves when the app is back.
    private var resumeWhenActive: Set<UUID> = []
    /// Archive passwords by job, kept in memory only.
    private var passwords: [UUID: String] = [:]
    private var work: Task<TransferJob?, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// iOS 26+ continued-processing task (system Live Activity). Stored untyped
    /// because the class is only available on iOS 26.
    private var continued: AnyObject?
    private let keeper = BackgroundKeeper()
    private let activity = TransferActivity()
    /// Paused from the Live Activity, which stays to resume it from.
    private var pausedJob: UUID?
    /// A question about taken names is on screen, so the job can't go on.
    private var isAsking = false
    /// From the moment the app starts to leave the screen until it's back.
    private var isLeaving = false

    init() {
        interrupted = TransferStore.unfinished()
        if let id = activity.adopt() {
            if let job = interrupted.first(where: { $0.id == id }) { showPaused(job) } else { activity.end() }
        }
        keeper.onChange = { [weak self] in self?.keeperChanged(isRunning: $0) }
        TransferActions.run = { [weak self] action, id in self?.perform(action, id) }
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isLeaving = true
                self?.updateActivity()
                self?.activity.appIsLeaving()
            }
        }
        // Back in the app with a job still going: cover the next trip to the background too.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isLeaving = false
                self?.logProgress("App on screen")
                self?.renewBackgroundExecution()
                self?.resumeAfterBackground()
                self?.checkShared()
                self?.activity.clearResults()
                self?.updateActivity()
            }
        }
        for (name, text) in [(UIApplication.didEnterBackgroundNotification, "App off screen"),
                             (UIApplication.protectedDataWillBecomeUnavailableNotification, "Device locked"),
                             (UIApplication.protectedDataDidBecomeAvailableNotification, "Device unlocked")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.logProgress(text) }
            }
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

    /// Looks for files from the share sheet that nothing is saving yet.
    func checkShared() {
        let jobs = queue + interrupted + (active.map { [$0.job] } ?? [])
        shared = SharedInbox.waiting(except: Set(jobs.compactMap(\.sharedBatch))).first
    }

    /// Moves shared files out of the inbox to their place.
    func save(_ batch: SharedInbox.Batch, to folder: URL, destinationRoot: URL, destinationName: String?) {
        var job = TransferJob(operation: .move, sources: batch.files.map(\.path), destinationFolder: folder.path,
                              sourceRoot: batch.folder.path, destinationRoot: destinationRoot.path)
        job.destinationName = destinationName
        job.sharedBatch = batch.id
        queue.append(job)
        pump()
        checkShared()
    }

    func save(_ batch: SharedInbox.Batch, to server: RemoteServer, folder: String) {
        var job = TransferJob(operation: .upload, sources: batch.files.map(\.path), destinationFolder: folder,
                              sourceRoot: batch.folder.path, destinationRoot: "/")
        job.destinationName = server.title
        job.serverID = server.id
        job.sharedBatch = batch.id
        startRemote(job)
        checkShared()
    }

    /// The user doesn't want these after all. Only the shared copies go; the originals stay.
    func discard(_ batch: SharedInbox.Batch) {
        SharedInbox.remove(batch.id)
        checkShared()
    }

    /// Clears what was saved. Anything that failed stays, to try again.
    private func clearShared(_ job: TransferJob) {
        guard let id = job.sharedBatch else { return }
        if job.failedCount == 0 {
            SharedInbox.remove(id)
        } else {
            for item in job.items where item.state == .done && job.sources.contains(item.source) {
                try? FileManager.default.removeItem(atPath: item.source)
            }
        }
    }

    func download(_ paths: [String], from server: RemoteServer, to folder: URL, destinationRoot: URL, destinationName: String?,
                  isMove: Bool = false) {
        var job = TransferJob(operation: .download, sources: paths, destinationFolder: folder.path,
                              sourceRoot: "/", destinationRoot: destinationRoot.path)
        job.destinationName = destinationName
        job.serverID = server.id
        if isMove { job.removesSource = true }
        startRemote(job)
    }

    /// Copies or moves between two servers, or two folders on one.
    func relay(_ paths: [String], from source: RemoteServer, to server: RemoteServer, folder: String, isMove: Bool) {
        var job = TransferJob(operation: .relay, sources: paths, destinationFolder: folder, sourceRoot: "/", destinationRoot: "/")
        job.destinationName = source.id == server.id && folder != "/" ? RemotePath.name(folder) : server.title
        job.serverID = server.id
        job.sourceServerID = source.id
        if isMove { job.removesSource = true }
        startRemote(job)
    }

    func upload(_ sources: [URL], sourceRoot: URL, to server: RemoteServer, folder: String, isMove: Bool = false) {
        var job = TransferJob(operation: .upload, sources: sources.map(\.path), destinationFolder: folder,
                              sourceRoot: sourceRoot.path, destinationRoot: "/")
        job.destinationName = server.title
        job.serverID = server.id
        if isMove { job.removesSource = true }
        startRemote(job)
    }

    private func startRemote(_ job: TransferJob) {
        TransferNotifier.requestPermission()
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
        stopReasons[job.id] = nil
        alerts.removeAll { $0.id == job.id }
        queue.append(job)
        pump()
    }

    func discard(_ job: TransferJob) {
        interrupted.removeAll { $0.id == job.id }
        passwords[job.id] = nil
        stopReasons[job.id] = nil
        resumeWhenActive.remove(job.id)
        TransferStore.discard(job)
        if activity.state?.job == job.id { activity.end() }
        if let id = job.sharedBatch { SharedInbox.remove(id) }
    }

    /// A folder on this server is open and its connection was lost. A copy that
    /// dropped at the same time has its own alert, so there's no second one.
    func serverDropped(_ server: RemoteServer, reason: String) {
        func uses(_ job: TransferJob) -> Bool { job.serverID == server.id || job.sourceServerID == server.id }
        guard active.map({ uses($0.job) }) != true,
              !interrupted.contains(where: { uses($0) && stopReasons[$0.id] != nil }) else { return }
        raise(TransferAlert(id: server.id, title: "Connection Dropped", message: "\(server.title) is no longer connected. \(reason)"))
    }

    private func showAlerts() {
        guard !isShowingAlerts else { return }
        isShowingAlerts = true
        Task {
            while let alert = alerts.first {
                let resume = await AlertPresenter.show(title: alert.title, message: alert.message, action: alert.canResume ? "Resume" : nil)
                alerts.removeAll { $0 == alert }
                if resume, let job = interrupted.first(where: { $0.id == alert.id }) { self.resume(job) }
            }
            isShowingAlerts = false
        }
    }

    /// Tells the user in the app, and with a notification if they're elsewhere.
    private func raise(_ alert: TransferAlert) {
        alerts.removeAll { $0.id == alert.id }
        alerts.append(alert)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        if UIApplication.shared.applicationState != .active { TransferNotifier.post(alert) }
        showAlerts()
    }

    func cancel() {
        work?.cancel()
    }

    /// A button in the Live Activity. Neither one throws anything away: the job
    /// can still be resumed or discarded in the app.
    private func perform(_ action: TransferActions.Action, _ id: UUID) {
        TransferLog.add("Live Activity: \(action)")
        if active?.job.id == id {
            pausedJob = action == .pause ? id : nil
            if action == .stop { activity.end() }
            cancel()
        } else if action == .pause, let job = interrupted.first(where: { $0.id == id }) {
            showPaused(job)
        } else if activity.state?.job == id {
            activity.end()
        }
    }

    /// "Resume" in the Live Activity opens the app with this.
    func open(_ url: URL) {
        checkShared()
        guard url.host() == "resume", let id = UUID(uuidString: url.lastPathComponent),
              let job = interrupted.first(where: { $0.id == id }) else { return }
        resumeWhenActive.remove(id)
        resume(job)
    }

    /// Opens the folder a finished job put things in.
    func show(_ job: TransferJob) {
        let reveal = Reveal(job)
        revealing = reveal
        lastFinished = nil
        Task {
            // Long enough for a slow server. Normally the folder ends it sooner.
            try? await Task.sleep(for: .seconds(20))
            finishRevealing(reveal)
        }
    }

    func hasOpened(_ reveal: Reveal) -> Bool {
        guard let openFolder, openFolder.serverID == reveal.serverID else { return false }
        if reveal.serverID != nil { return RemotePath.isSame(openFolder.path, as: reveal.folder) }
        return reveal.isIn(URL(fileURLWithPath: openFolder.path))
    }

    func finishRevealing(_ reveal: Reveal) {
        if revealing == reveal { revealing = nil }
    }

    func dismissLastFinished() {
        lastFinished = nil
    }

    private func pump() {
        guard work == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        active = Active(job: job, progress: TransferEngine.Progress())
        lastFinished = nil
        pausedJob = nil
        beginBackgroundExecution(for: job)
        showActivity(for: job)
        // Auto-lock would suspend the app and cut the connection.
        UIApplication.shared.isIdleTimerDisabled = true
        let password = passwords[job.id]

        let task = Task.detached(priority: .userInitiated) { [weak self] () -> TransferJob? in
            let report: (TransferEngine.Progress) -> Void = { progress in
                Task { @MainActor [weak self] in self?.update(progress) }
            }
            let runner: JobRunner
            if job.operation.isArchive {
                runner = ArchiveEngine(job: job, password: password, onProgress: report)
            } else if job.operation.isRemote {
                runner = Self.remoteEngine(job, self, report)
            } else {
                let engine = TransferEngine(job: job, onProgress: report)
                engine.resolveNames = { [weak self] in Self.askAboutNames($0, job, self) }
                runner = engine
            }
            do {
                return try await withTaskCancellationHandler {
                    try runner.run()
                } onCancel: {
                    runner.abort()
                }
            } catch is StoppedByUser {
                // Nothing was copied yet, so there's nothing to resume.
                TransferStore.discard(job)
                return nil
            } catch is CancellationError {
                // Cancelled or out of time: keep the journal for resuming.
                try? TransferStore.save(runner.job)
                return nil
            } catch let dropped as ConnectionDropped {
                // Kept for resuming too, but the user needs to hear about it.
                try? TransferStore.save(runner.job)
                await self?.connectionDropped(job, reason: dropped.reason)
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

    /// Only while something is running.
    private func logProgress(_ text: String) {
        guard let active else { return }
        TransferLog.add("\(text), \(Int(active.progress.overallFraction * 100))% done")
    }

    private func finish(job: TransferJob, result: TransferJob?) {
        if result != nil { passwords[job.id] = nil }
        if let result {
            clearShared(result)
            if result.isMove { onMove?(result) }
            lastFinished = result
            if result.failedCount > 0 { raise(.failed(result)) }
            if result.failedCount == 0 {
                // Successes clear themselves; failures stay until dismissed.
                Task {
                    try? await Task.sleep(for: .seconds(10))
                    if lastFinished?.id == result.id { lastFinished = nil }
                }
            }
        } else if let saved = TransferStore.unfinished().first(where: { $0.id == job.id }) {
            interrupted.append(saved)
        }
        logProgress(result.map { "Finished with \($0.failedCount) failed" } ?? (resumeWhenActive.contains(job.id) ? "Paused" : "Stopped"))
        active = nil
        work = nil
        revision += 1
        checkShared()
        // One background task covers the whole queue.
        if queue.isEmpty || !continueBackgroundExecution(with: queue[0]) {
            endBackgroundExecution(result: result, isPaused: resumeWhenActive.contains(job.id))
        }
        // The next job takes over the Live Activity.
        if queue.isEmpty { wrapUp(job, result) }
        pump()
        if work == nil { UIApplication.shared.isIdleTimerDisabled = false }
        resumeAfterBackground()
    }

    private func connectionDropped(_ job: TransferJob, reason: String) {
        stopReasons[job.id] = reason
        if UIApplication.shared.applicationState == .active {
            raise(.dropped(job, reason: reason))
        } else {
            resumeWhenActive.insert(job.id)
            TransferNotifier.post(.paused(job))
        }
    }

    private func resumeAfterBackground() {
        guard UIApplication.shared.applicationState == .active else { return }
        for job in interrupted where resumeWhenActive.contains(job.id) {
            Logger.transfers.notice("Back on screen; resuming \(job.title, privacy: .public)")
            resumeWhenActive.remove(job.id)
            resume(job)
        }
    }

    private nonisolated static func remoteEngine(_ job: TransferJob, _ center: TransferCenter?, _ report: @escaping (TransferEngine.Progress) -> Void) -> RemoteEngine {
        let engine = RemoteEngine(job: job, onProgress: report)
        engine.resolveNames = { [weak center] in askAboutNames($0, job, center) }
        engine.isInBackground = {
            DispatchQueue.main.sync { UIApplication.shared.applicationState == .background }
        }
        engine.log = { TransferLog.add($0) }
        engine.logsDetails = { TransferLog.isDetailed }
        engine.isDeviceLocked = {
            DispatchQueue.main.sync { !UIApplication.shared.isProtectedDataAvailable }
        }
        return engine
    }

    /// Holds the job, off the main thread, until the user has answered.
    private nonisolated static func askAboutNames(_ conflicts: [NameConflict], _ job: TransferJob, _ center: TransferCenter?) -> [String: NameChoice]? {
        final class Box: @unchecked Sendable { var answer: [String: NameChoice]? }
        let box = Box()
        let answered = DispatchSemaphore(value: 0)
        Task { @MainActor in
            if UIApplication.shared.applicationState == .background { TransferNotifier.post(.question(job)) }
            center?.active?.progress.problem = "Waiting for your answer"
            center?.isAsking = true
            center?.updateActivity()
            box.answer = await NamePrompt.ask(conflicts, job: job)
            center?.active?.progress.problem = nil
            center?.isAsking = false
            center?.updateActivity()
            answered.signal()
        }
        answered.wait()
        return box.answer
    }

    private func update(_ progress: TransferEngine.Progress) {
        active?.progress = progress
        if #available(iOS 26.0, *), let continued = continued as? ContinuedTransfer {
            let subtitle = progress.problem ?? (progress.current.isEmpty ? progress.positionText : "\(progress.positionText) · \(progress.verb) \(progress.current)")
            continued.update(fraction: progress.overallFraction, subtitle: subtitle)
        }
        updateActivity()
    }

    // MARK: - Live Activity

    /// Only when iOS isn't showing its own card for the transfer, so there's never two.
    private func showActivity(for job: TransferJob) {
        if continued == nil {
            activity.begin(.init(job, active?.progress ?? .init()))
        } else {
            activity.end()
        }
    }

    private func updateActivity() {
        guard let active else { return }
        var state = TransferActivityAttributes.ContentState(active.job, active.progress)
        if continued == nil, backgroundTask == .invalid, !keeper.isRunning, UIApplication.shared.applicationState == .background {
            state.phase = .paused
            state.note = "Waiting for you to open BetterFiles"
        }
        // Its button then opens the app, where the question is.
        if isAsking { state.phase = .paused }
        if keeper.holdsBackLiveActivity, isLeaving, state.phase == .running { state.estimate(from: active.progress) }
        activity.update(state)
    }

    /// Shows the result, then lets iOS suspend the app.
    private func wrapUp(_ job: TransferJob, _ result: TransferJob?) {
        guard isLeaving, keeper.isRunning else {
            endActivity(job, result)
            keeper.stop()
            return
        }
        // iOS ignores the result while silent audio plays, so that stops first.
        // A little background time covers the rest.
        var time = UIBackgroundTaskIdentifier.invalid
        func finishTime() {
            guard time != .invalid else { return }
            UIApplication.shared.endBackgroundTask(time)
            time = .invalid
        }
        time = UIApplication.shared.beginBackgroundTask(withName: "Show result") { MainActor.assumeIsolated { finishTime() } }
        let waits = keeper.holdsBackLiveActivity
        if waits { keeper.stop() }
        Task {
            if waits { try? await Task.sleep(for: .seconds(1.5)) }
            // Unless something else started meanwhile.
            if work == nil { endActivity(job, result) }
            await activity.settle()
            try? await Task.sleep(for: .seconds(1))
            if work == nil { keeper.stop() }
            finishTime()
        }
    }

    private func endActivity(_ job: TransferJob, _ result: TransferJob?) {
        guard var state = activity.state else { return }
        state.isLive = true
        let isOnScreen = UIApplication.shared.applicationState == .active
        if let result {
            state.phase = result.failedCount == 0 ? .done : .failed
            state.fraction = 1
            state.detail = result.failedCount == 0 ? "Done · \(result.doneCount) \(result.doneWord)" : "\(result.doneCount) \(result.doneWord), \(result.failedCount) failed"
            activity.end(state, linger: !isOnScreen)
        } else if interrupted.contains(where: { $0.id == job.id }), pausedJob == job.id || (resumeWhenActive.contains(job.id) && !isOnScreen) {
            state.phase = .paused
            state.note = pausedJob == job.id ? "Paused" : "Connection dropped. Your place is kept"
            activity.update(state)
        } else {
            activity.end()
        }
    }

    /// For a job from an earlier run of the app.
    private func showPaused(_ job: TransferJob) {
        guard var state = activity.state, state.job == job.id else { return }
        state.phase = .paused
        state.note = "Paused"
        activity.update(state)
    }

    // MARK: - Background execution

    /// Server transfers use silent audio or location, unless that's off in Settings, because a
    /// server drops the connection when the app is suspended. The rest
    /// prefers iOS 26's continued processing (keeps running, system Live
    /// Activity with progress and cancel). Otherwise asks for the usual short
    /// background time; if that runs out the job stops and can be resumed.
    ///
    /// When iOS ends the background time, the job is NOT cancelled:
    /// the app is simply suspended mid-job and carries on when reopened.
    /// If iOS quits the app instead, the journal resumes it on next launch.
    private func beginBackgroundExecution(for job: TransferJob) {
        if keeper.isRunning { return }
        // Off screen, iOS allows neither new audio nor a new card, so what's running stays.
        let canSwitch = continued == nil || UIApplication.shared.applicationState != .background
        if job.operation.isRemote, canSwitch, keeper.start() {
            TransferLog.add("\(job.noun) running with \(keeper.method?.rawValue ?? ""), \(Date().formatted(.iso8601.year().month().day())). \(TransferLog.system)")
            endSystemTask()
            return
        }
        guard continued == nil, backgroundTask == .invalid else { return }
        TransferLog.add("\(job.noun) running, \(Date().formatted(.iso8601.year().month().day())). \(TransferLog.system)")
        if #available(iOS 26.0, *),
           let task = ContinuedTransfer.begin(for: job, onExpire: { [weak self] in
               Task { @MainActor in self?.backgroundTimeEnded() }
           }) {
            continued = task
            Logger.transfers.notice("Started \(job.title, privacy: .public) with continued processing")
            return
        }
        Logger.transfers.notice("Started \(job.title, privacy: .public) with short background time")
        beginShortBackgroundTask()
    }

    private func beginShortBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "BetterFiles transfer") { [weak self] in
            // Must end the task right away, or iOS quits the app.
            MainActor.assumeIsolated { self?.backgroundTimeEnded() }
        }
    }

    /// A phone call can take over the audio, and location can be turned off. Short background time covers what it can.
    private func keeperChanged(isRunning: Bool) {
        guard work != nil else { return }
        if !isRunning {
            beginShortBackgroundTask()
        } else {
            endSystemTask()
        }
        updateActivity()
    }

    /// The setting was changed, maybe during a transfer.
    func keepRunningChanged() {
        TransferLog.add("Keep running in background: \(KeepRunningMethod.current)")
        guard let job = active?.job, work != nil, job.operation.isRemote else { return }
        keeper.stop()
        beginBackgroundExecution(for: job)
        showActivity(for: job)
    }

    /// Not needed while the keeper runs. iOS shows its own card for it, which
    /// would say the transfer had stopped when only the task was ended.
    private func endSystemTask() {
        if #available(iOS 26.0, *), let task = continued as? ContinuedTransfer { task.finish(success: true, summary: "Still running") }
        continued = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    /// iOS took back the background time (or the user stopped the Live Activity).
    /// Keep the job's place instead of failing it.
    private func backgroundTimeEnded() {
        logProgress("iOS ended the background time")
        Logger.transfers.notice("Background time ended; job pauses with the app and continues when it's reopened")
        // A server closes the connection while the app is suspended, so say it's waiting.
        if let job = active?.job, job.operation.isRemote, UIApplication.shared.applicationState != .active {
            TransferNotifier.post(.paused(job))
        }
        continued = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        updateActivity()
    }

    private func renewBackgroundExecution() {
        if keeper.canSwitchToLocation { return keepRunningChanged() }
        guard let job = active?.job, work != nil, continued == nil, backgroundTask == .invalid, !keeper.isRunning else { return }
        Logger.transfers.notice("Renewing background time for \(job.title, privacy: .public)")
        beginBackgroundExecution(for: job)
        showActivity(for: job)
    }

    private func continueBackgroundExecution(with job: TransferJob) -> Bool {
        if #available(iOS 26.0, *), let task = continued as? ContinuedTransfer { return task.continueWith(job) }
        return false
    }

    private func endBackgroundExecution(result: TransferJob?, isPaused: Bool) {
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
                    ? (result.operation.isArchive ? "Done · checked" : "Done · \(result.doneCount) \(result.doneWord)")
                    : "\(result.doneCount) \(result.doneWord), \(result.failedCount) failed"
            } else {
                summary = isPaused ? "Paused · continues when you open BetterFiles" : "Stopped · open BetterFiles to resume"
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

/// The folder to open after a transfer, and the new items in it to point out.
struct Reveal: Equatable {
    let id = UUID()
    let folder: String
    /// Nil for a folder on this device.
    let serverID: UUID?
    let names: Set<String>

    init(_ job: TransferJob) {
        folder = job.destinationFolder
        serverID = job.operation.isToServer ? job.serverID : nil
        let base = folder.hasSuffix("/") ? folder : folder + "/"
        names = Set(job.items.compactMap { item in
            guard item.state != .failed, item.destination.hasPrefix(base) else { return nil }
            return item.destination.dropFirst(base.count).split(separator: "/").first.map(String.init)
        })
    }

    /// Whether this folder is the one being shown.
    func isIn(_ url: URL) -> Bool {
        serverID == nil && url.standardizedFileURL.path == URL(fileURLWithPath: folder).standardizedFileURL.path
    }
}

extension TransferEngine.Progress {
    /// "340 MB of 1.2 GB · 12 MB/s · 1 min left", for transfers over a network.
    var speedText: String? {
        guard let rateText, let sizeText else { return nil }
        return [sizeText, rateText, timeLeftText].compactMap { $0 }.joined(separator: " · ")
    }

    private var bytesSoFar: Int64 { min(bytesTotal, bytesDone + Int64(Double(currentSize) * currentFraction)) }

    var sizeText: String? {
        bytesTotal > 0 ? "\(Format.size(bytesSoFar)) of \(Format.size(bytesTotal))" : nil
    }

    var rateText: String? {
        guard let rate = bytesPerSecond, rate > 0 else { return nil }
        return "\(Format.size(Int64(rate)))/s"
    }

    var secondsLeft: Double? {
        guard let rate = bytesPerSecond, rate > 0, bytesTotal > 0 else { return nil }
        let left = Double(bytesTotal - bytesSoFar) * passes / rate
        return left >= 1 && left < 86400 * 7 ? left : nil
    }

    var timeLeftText: String? {
        guard let left = secondsLeft else { return nil }
        let time = Duration.seconds(left).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 1))
        return "\(time) left"
    }

    /// "3 of 4" while the third file is being worked on; "4 of 4" once done.
    var positionText: String {
        let position = current.isEmpty ? filesDone : min(filesDone + 1, max(filesTotal, 1))
        return "\(position) of \(filesTotal)"
    }
}

/// Something went wrong with a transfer and the user should know.
struct TransferAlert: Identifiable, Equatable {
    /// The job's ID.
    let id: UUID
    let title: String
    let message: String
    var canResume = false

    static func dropped(_ job: TransferJob, reason: String) -> TransferAlert {
        TransferAlert(id: job.id, title: "Connection Dropped",
                      message: "\(job.title) has stopped. \(reason)\n\nYour place is kept, so you can resume.", canResume: true)
    }

    static func failed(_ job: TransferJob) -> TransferAlert {
        let failed = job.items.filter { $0.state == .failed }
        let path = failed.first.map { $0.destination.isEmpty ? $0.source : $0.destination } ?? ""
        let reason = failed.first?.note ?? "Something went wrong."
        let what = failed.count == 1
            ? "“\((path as NSString).lastPathComponent)” failed: \(reason)"
            : "\(failed.count) items failed. The first was “\((path as NSString).lastPathComponent)”: \(reason)"
        return TransferAlert(id: job.id, title: "\(job.noun) Failed", message: what)
    }

    static func question(_ job: TransferJob) -> TransferAlert {
        TransferAlert(id: job.id, title: "Some Names Are Taken",
                      message: "\(job.title) needs your answer. Open BetterFiles to continue.")
    }

    static func paused(_ job: TransferJob) -> TransferAlert {
        TransferAlert(id: job.id, title: "Transfer Paused",
                      message: "\(job.title) is waiting. Open BetterFiles to continue.")
    }
}

/// Local notifications for problems while the app isn't on screen.
enum TransferNotifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ alert: TransferAlert) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.message
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: alert.id.uuidString, content: content, trigger: nil))
    }
}
