import ActivityKit
import Foundation
import UIKit

/// Our own Live Activity: speed, time left and buttons on the Lock Screen and in
/// the Dynamic Island. It only shows how a transfer is doing. Running in the
/// background is `ContinuedTransfer`'s work, which iOS shows separately.
@MainActor
final class TransferActivity {
    typealias State = TransferActivityAttributes.ContentState

    private var activity: Activity<TransferActivityAttributes>?
    /// The latest state, whether or not it's on screen yet.
    private(set) var state: State?
    private var sentAt = Date.distantPast
    private var waiting: Task<Void, Never>?
    /// Keeps changes in order: each waits for the one before.
    private var last: Task<Void, Never>?

    /// Often enough to feel live. Off screen iOS may hold back frequent changes, so there are fewer.
    private var interval: TimeInterval { UIApplication.shared.applicationState == .background ? 5 : 1 }
    /// Without news for this long, something may be wrong. Not sooner, because
    /// iOS can show changes late while the transfer is doing fine.
    private static let staleAfter: TimeInterval = 10 * 60
    private var watch: Task<Void, Never>?

    /// Takes over what an earlier run of the app left behind. Returns the job
    /// it was about, if it's still on screen.
    func adopt() -> UUID? {
        for old in Activity<TransferActivityAttributes>.activities {
            if activity == nil, old.activityState == .active || old.activityState == .stale {
                activity = old
                state = old.content.state
                watchOver()
            } else {
                Task { await old.end(nil, dismissalPolicy: .immediate) }
            }
        }
        return state?.job
    }

    /// Quick jobs are over before it's worth showing anything.
    func begin(_ state: State) {
        if let activity, activity.activityState != .active, activity.activityState != .stale { self.activity = nil }
        self.state = state
        waiting?.cancel()
        waiting = nil
        guard activity == nil else { return send() }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.waiting = nil
            self?.open()
        }
    }

    /// iOS only allows new ones while the app is on screen, so this is the last chance.
    func appIsLeaving() {
        guard activity == nil, state?.phase == .running else { return }
        waiting?.cancel()
        waiting = nil
        open()
    }

    func update(_ new: State) {
        guard let old = state, old != new else { return }
        state = new
        guard activity != nil else { return }
        let wait = interval - Date().timeIntervalSince(sentAt)
        if old.phase != new.phase || old.note != new.note || old.isLive != new.isLive || wait <= 0 { return send() }
        guard waiting == nil else { return }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.send()
        }
    }

    /// Takes it off the screen, or leaves the result on the Lock Screen for a while.
    func end(_ final: State? = nil, linger: Bool = false) {
        waiting?.cancel()
        waiting = nil
        state = nil
        guard let ending = activity else { return }
        activity = nil
        watch?.cancel()
        let content = final.map { ActivityContent(state: $0, staleDate: nil) }
        enqueue { await ending.end(content, dismissalPolicy: linger ? .after(.now + 15 * 60) : .immediate) }
    }

    /// The app shows the result itself, so the one on the Lock Screen can go.
    func clearResults() {
        for old in Activity<TransferActivityAttributes>.activities where old.activityState == .ended {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func open() {
        guard activity == nil, let state, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            activity = try Activity.request(attributes: TransferActivityAttributes(), content: content(state))
            sentAt = Date()
            watchOver()
        } catch {
            TransferLog.add("iOS refused the Live Activity: \((error as NSError).domain) \((error as NSError).code)")
        }
    }

    /// Notes when iOS takes the card away or stops showing changes, to explain a card that looks stuck.
    private func watchOver() {
        watch?.cancel()
        guard let activity else { return }
        watch = Task {
            for await state in activity.activityStateUpdates where state != .active {
                guard !Task.isCancelled else { return }
                TransferLog.add("Live Activity is now \(state)")
            }
        }
    }

    private func send() {
        waiting?.cancel()
        waiting = nil
        guard let activity, let state else { return }
        sentAt = Date()
        #if targetEnvironment(simulator)
        // A device ignores this, so the Simulator should too.
        if BackgroundKeeper.isPlaying, UIApplication.shared.applicationState == .background { return }
        #endif
        let content = content(state)
        enqueue { await activity.update(content) }
    }

    private func content(_ state: State) -> ActivityContent<State> {
        var stale: Date?
        if state.phase == .running {
            // An estimate can be off, so it gets some more time.
            stale = state.clock.map { $0.upperBound + max(60, $0.upperBound.timeIntervalSinceNow * 0.25) } ?? .now + Self.staleAfter
        }
        return ActivityContent(state: state, staleDate: stale, relevanceScore: 100)
    }

    /// Waits until everything so far has reached the screen.
    func settle() async { await last?.value }

    private func enqueue(_ change: @escaping @Sendable () async -> Void) {
        let before = last
        last = Task {
            await before?.value
            await change()
        }
    }
}

extension TransferActivityAttributes.ContentState {
    init(_ job: TransferJob, _ progress: TransferEngine.Progress = .init()) {
        self.init(job: job.id, name: job.shortName)
        fraction = progress.overallFraction
        if progress.filesTotal > 0 { detail = [progress.positionText, progress.sizeText].compactMap { $0 }.joined(separator: " · ") }
        speed = progress.rateText ?? (progress.filesTotal > 0 ? progress.verb : "Starting…")
        timeLeft = progress.timeLeftText ?? ""
        note = progress.problem
        if progress.filesTotal > 0 {
            total = [progress.filesTotal == 1 ? "1 file" : "\(progress.filesTotal) files",
                     progress.bytesTotal > 0 ? Format.size(progress.bytesTotal) : nil].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// For when no more changes will get through: the widget goes on by itself.
    mutating func estimate(from progress: TransferEngine.Progress) {
        isLive = false
        guard let left = progress.secondsLeft, fraction < 1 else { return }
        began = .now - left * fraction / (1 - fraction)
        ends = .now + left
    }
}
