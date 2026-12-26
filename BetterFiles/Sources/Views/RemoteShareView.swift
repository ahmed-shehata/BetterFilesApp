import SwiftUI

/// Progress while files are fetched, then the system share sheet.
struct RemoteShareView: View {
    let share: TemporaryDownload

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
