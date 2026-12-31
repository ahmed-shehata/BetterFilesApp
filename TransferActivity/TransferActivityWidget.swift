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
            }
            .padding(14)
        } dynamicIsland: { context in
            let state = context.shown
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { AppIcon().frame(maxHeight: .infinity).padding(.leading, 6) }
                DynamicIslandExpandedRegion(.trailing) { Percent(state: state).frame(maxHeight: .infinity).padding(.trailing, 4) }
                DynamicIslandExpandedRegion(.center) { Names(state: state) }
                DynamicIslandExpandedRegion(.bottom) { Details(state: state).padding(.horizontal, 4) }
            } compactLeading: {
                Ring(state: state)
            } compactTrailing: {
                Text(state.phase == .running && state.speed.hasSuffix("/s") ? state.speed : state.percent)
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
        state.note = "No news for a while. Tap to check"
        return state
    }
}

private struct AppIcon: View {
    var body: some View {
        Image("Icon")
            .resizable()
            .frame(width: 38, height: 38)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct Names: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(state.name).font(.headline).truncationMode(.middle)
            Text(state.detail).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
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
            Text(state.percent)
                .font(.title2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
        }
    }
}

private struct Details: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        if state.phase == .running || state.phase == .paused {
            VStack(spacing: 5) {
                ProgressView(value: state.fraction).tint(state.phase == .running ? .blue : .orange)
                HStack {
                    if let note = state.note {
                        Text(note).foregroundStyle(.orange)
                        Spacer(minLength: 0)
                    } else {
                        Text(state.speed).fontWeight(.semibold)
                        Spacer()
                        Text(state.timeLeft)
                    }
                }
                .font(.subheadline.monospacedDigit())
                .lineLimit(1)
                HStack(spacing: 10) {
                    if state.phase == .running {
                        Button(intent: PauseTransferIntent(state.job)) { ButtonLabel("Pause", .primary) }
                    } else {
                        // Opens the app: iOS only lets a transfer start from there.
                        Link(destination: state.resumeURL) { ButtonLabel("Resume", .primary) }
                    }
                    Button(intent: StopTransferIntent(state.job)) { ButtonLabel("Stop", .red) }
                }
                .buttonStyle(.plain)
            }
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
                Circle().stroke(.white.opacity(0.25), lineWidth: 3)
                Circle().trim(from: 0, to: max(0.02, state.fraction))
                    .stroke(state.phase == .running ? .blue : .orange, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if state.phase == .paused { Image(systemName: "pause.fill").font(.system(size: 8)).foregroundStyle(.orange) }
            }
        }
        .frame(width: 20, height: 20)
        .padding(2)
        .accessibilityLabel(state.percent)
    }
}
