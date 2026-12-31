import ActivityKit
import AppIntents
import Foundation

/// The running transfer as the Lock Screen and the Dynamic Island show it. The
/// app fills in finished text, so the widget only has to draw it.
struct TransferActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable { case running, paused, done, failed }

        var job: UUID
        var phase = Phase.running
        /// What is being moved, e.g. a folder's name.
        var name: String
        /// "18 of 52 · 1.1 GB of 3.2 GB"
        var detail = ""
        var fraction: Double = 0
        /// "12.4 MB/s", or what is happening when there's no speed to show.
        var speed = ""
        /// "3 min left"
        var timeLeft = ""
        /// Shown instead of the speed when something needs attention.
        var note: String?

        /// False while the app can't change this. iOS ignores changes from an app
        /// that plays audio off screen, so the widget then moves by the clock.
        var isLive = true
        /// When it started and will end at this speed, if that's known.
        var began: Date?
        var ends: Date?
        /// "52 files · 3.2 GB"
        var total = ""

        var clock: ClosedRange<Date>? {
            guard !isLive, phase == .running, let began, let ends, began < ends else { return nil }
            return began...ends
        }

        /// Whole numbers that only say 100 when everything is there.
        var percent: String { "\(min(Int(fraction * 100), fraction < 1 ? 99 : 100))%" }
        var resumeURL: URL { URL(string: "betterfiles://resume/\(job.uuidString)")! }
    }
}

/// The buttons. iOS runs these in the app, not in the widget.
enum TransferActions {
    enum Action { case pause, stop }
    /// Set by the app.
    @MainActor static var run: ((Action, UUID) -> Void)?
}

struct PauseTransferIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause Transfer"
    static let isDiscoverable = false
    @Parameter(title: "Transfer") var job: String

    init() {}
    init(_ job: UUID) { self.job = job.uuidString }

    @MainActor func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: job) { TransferActions.run?(.pause, id) }
        return .result()
    }
}

struct StopTransferIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Transfer"
    static let isDiscoverable = false
    @Parameter(title: "Transfer") var job: String

    init() {}
    init(_ job: UUID) { self.job = job.uuidString }

    @MainActor func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: job) { TransferActions.run?(.stop, id) }
        return .result()
    }
}
