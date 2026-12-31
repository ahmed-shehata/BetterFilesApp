import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TransferActivityBundle: WidgetBundle {
    var body: some Widget { TransferActivityWidget() }
}

struct TransferActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferActivityAttributes.self) { context in
            let state = context.shown
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    AppIcon()
                    Names(state: state)
                    Percent(state: state)
                }
                Details(state: state)
                Buttons(state: state)
            }
            .padding(14)
        } dynamicIsland: { context in
            let state = context.shown
            return DynamicIsland {
                // iOS cuts off everything past 160 points, and the camera takes the
                // middle of the top. So the buttons go beside it, not in a row below.
                DynamicIslandExpandedRegion(.leading) { AppIcon(size: 32).padding(.leading, 6) }
                DynamicIslandExpandedRegion(.trailing) { Buttons(state: state, isCompact: true).padding(.trailing, 4) }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 5) {
                        HStack(spacing: 12) {
                            Names(state: state)
                            Percent(state: state)
                        }
                        Details(state: state)
                    }
                    .padding(.horizontal, 6)
                    .dynamicTypeSize(...DynamicTypeSize.large)
                }
            } compactLeading: {
                Ring(state: state)
            } compactTrailing: {
                Group {
                    if let clock = state.clock {
                        Countdown(clock: clock).frame(maxWidth: 52)
                    } else {
                        Text(state.phase == .running && state.speed.hasSuffix("/s") ? state.speed : state.percent)
                    }
                }
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            } minimal: {
                Ring(state: state)
            }
            .keylineTint(.blue)
        }
    }
}

private extension ActivityViewContext<TransferActivityAttributes> {
    /// Without news for a long time the app may have been ended, but it can also
    /// still be busy, so this doesn't claim that anything was paused.
    var shown: TransferActivityAttributes.ContentState {
        guard isStale, state.phase == .running else { return state }
        var state = state
        state.note = state.clock == nil ? "No news for a while. Tap to check" : "Taking longer than expected. Tap to check"
        return state
    }
}

private struct AppIcon: View {
    var size: CGFloat = 38

    var body: some View {
        Image("Icon")
            .resizable()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Time left by the clock, without the app.
private struct Countdown: View {
    let clock: ClosedRange<Date>

    var body: some View {
        Text(timerInterval: clock, countsDown: true)
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
    }
}

private struct Names: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(state.name).font(.headline).truncationMode(.middle)
            Text(state.isLive || state.phase != .running ? state.detail : state.total).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Percent: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case .done: Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange)
        case .running, .paused:
            if let clock = state.clock {
                Countdown(clock: clock)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .frame(width: clock.upperBound.timeIntervalSinceNow >= 3600 ? 92 : 66)
            } else if state.isLive || state.phase == .paused {
                Text(state.percent)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }
}

private struct Details: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        if state.phase == .running || state.phase == .paused {
            VStack(spacing: 5) {
                if let clock = state.clock {
                    ProgressView(timerInterval: clock, countsDown: false, label: {}, currentValueLabel: {}).tint(.blue).frame(height: 4)
                } else {
                    ProgressView(value: state.fraction).tint(state.phase == .running ? .blue : .orange).frame(height: 4)
                }
                HStack {
                    if let note = state.note {
                        Text(note).foregroundStyle(.orange)
                        Spacer(minLength: 0)
                    } else if state.clock != nil {
                        Text("About \(state.speed)").fontWeight(.semibold)
                        Spacer()
                        Text("Estimated").foregroundStyle(.secondary)
                    } else if !state.isLive {
                        Text("Running in the background")
                        Spacer(minLength: 0)
                    } else {
                        Text(state.speed).fontWeight(.semibold)
                        Spacer()
                        Text(state.timeLeft)
                    }
                }
                .font(.subheadline.monospacedDigit())
                .lineLimit(1)
            }
        }
    }
}

private struct Buttons: View {
    let state: TransferActivityAttributes.ContentState
    /// Small ones with only a symbol.
    var isCompact = false

    var body: some View {
        if state.phase == .running || state.phase == .paused {
            HStack(spacing: 10) {
                if state.phase == .running {
                    Button(intent: PauseTransferIntent(state.job)) { label("Pause", "pause.fill", .primary) }
                } else {
                    // Opens the app: iOS only lets a transfer start from there.
                    Link(destination: state.resumeURL) { label("Resume", "play.fill", .primary) }
                }
                Button(intent: StopTransferIntent(state.job)) { label("Stop", "xmark", .red) }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private func label(_ text: String, _ symbol: String, _ color: Color) -> some View {
        if isCompact {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(color)
                .frame(width: 44, height: 32)
                .background(.fill.secondary, in: Capsule())
                .contentShape(Capsule())
                .accessibilityLabel(text)
        } else {
            ButtonLabel(text, color)
        }
    }
}

private struct ButtonLabel: View {
    let text: String
    let color: Color

    init(_ text: String, _ color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(.fill.secondary, in: Capsule())
            .contentShape(Capsule())
    }
}

private struct Ring: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        ZStack {
            switch state.phase {
            case .done: Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark").font(.caption.bold()).foregroundStyle(.orange)
            case .running, .paused:
                if let clock = state.clock {
                    ProgressView(timerInterval: clock, countsDown: false, label: {}, currentValueLabel: {})
                        .progressViewStyle(.circular)
                        .tint(.blue)
                } else {
                    Circle().stroke(.white.opacity(0.25), lineWidth: 3)
                    Circle().trim(from: 0, to: max(0.02, state.fraction))
                        .stroke(state.phase == .running ? .blue : .orange, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                if state.phase == .paused { Image(systemName: "pause.fill").font(.system(size: 8)).foregroundStyle(.orange) }
            }
        }
        .frame(width: 20, height: 20)
        .padding(2)
        .accessibilityLabel(state.percent)
    }
}
