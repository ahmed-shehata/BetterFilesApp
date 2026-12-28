import SwiftUI

/// Bottom banner showing the running transfer, its result, or interrupted jobs.
struct TransferBanner: View {
    @Environment(TransferCenter.self) private var transfers
    /// Whether the folder a job ended in can still be opened.
    let canShow: (TransferJob) -> Bool
    @State private var receipt: TransferJob?

    var body: some View {
        VStack(spacing: 8) {
            if let active = transfers.active {
                card {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(active.job.title).font(.subheadline.bold()).lineLimit(1)
                            Spacer()
                            Button("Stop", role: .cancel) { transfers.cancel() }
                                .font(.subheadline)
                                .accessibilityIdentifier("stopTransfer")
                        }
                        ProgressView(value: fraction(active.progress))
                        Text(detail(active.progress))
                            .font(.caption)
                            .foregroundStyle(active.progress.problem == nil ? Color.secondary : .orange)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let speed = active.progress.speedText {
                            Text(speed)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("transferSpeed")
                        }
                    }
                }
            } else if let job = transfers.lastFinished {
                card {
                    HStack(spacing: 10) {
                        Image(systemName: job.failedCount == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(job.failedCount == 0 ? .green : .orange)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.title).font(.subheadline.bold()).lineLimit(2)
                            Text(summary(job)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if job.items.contains(where: { $0.state == .done }), canShow(job) {
                            Button("Show") { transfers.show(job) }
                                .font(.subheadline.bold())
                                .accessibilityHint("Opens the folder")
                                .accessibilityIdentifier("showResult")
                        }
                        Button("Details") { receipt = job }.font(.subheadline)
                        Button { transfers.dismissLastFinished() } label: {
                            Image(systemName: "xmark").font(.caption.bold())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("transferResult")
            }
            ForEach(transfers.interrupted) { job in
                card {
                    HStack(spacing: 10) {
                        Image(systemName: "pause.circle.fill").foregroundStyle(.orange).font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.title).font(.subheadline.bold()).lineLimit(1)
                            Text(transfers.stopReasons[job.id] == nil ? "Interrupted. Nothing was lost." : "Connection dropped. Your place is kept.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Resume") { transfers.resume(job) }.font(.subheadline.bold())
                        Button("Discard", role: .destructive) { transfers.discard(job) }.font(.subheadline)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 4)
        .animation(.default, value: transfers.active?.progress.filesDone)
        .sheet(item: $receipt) { job in
            NavigationStack { ReceiptView(job: job) }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private func fraction(_ p: TransferEngine.Progress) -> Double {
        p.overallFraction
    }

    private func detail(_ p: TransferEngine.Progress) -> String {
        if let problem = p.problem { return problem }
        return p.current.isEmpty ? p.positionText : "\(p.positionText) · \(p.verb) \(p.current)"
    }

    private func summary(_ job: TransferJob) -> String {
        let files = job.items.filter { $0.kind != .directory }
        if job.operation.isArchive {
            if let failed = files.first(where: { $0.state == .failed }) { return failed.note ?? "Failed" }
            let name = files.first.map { URL(fileURLWithPath: $0.destination).lastPathComponent } ?? ""
            return job.operation == .compress ? "Created \(name), checked" : "Extracted to \(name)"
        }
        if job.sharedBatch != nil, job.failedCount == 0 { return files.count == 1 ? "1 file saved" : "\(files.count) files saved" }
        if job.failedCount == 0, !files.isEmpty, files.allSatisfy({ $0.kind == .rename }) {
            return files.count == 1 ? "Moved instantly within this location" : "\(files.count) items moved instantly within this location"
        }
        // Only empty folders.
        if files.isEmpty, job.failedCount == 0 {
            let action = job.isMove ? "moved" : "copied"
            return job.sources.count == 1 ? "Folder \(action)" : "\(job.sources.count) folders \(action)"
        }
        let done = job.doneCount == 1 ? "1 file" : "\(job.doneCount) files"
        if job.failedCount > 0 { return "\(done) \(job.doneWord), \(job.failedCount) failed. Originals kept." }
        return "\(done) \(job.doneWord)"
    }
}

/// Receipt for one transfer: every file with its result and SHA-256.
struct ReceiptView: View {
    let job: TransferJob
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                LabeledContent("Started", value: Format.date(job.createdAt))
                LabeledContent("Finished", value: Format.date(job.finishedAt))
                LabeledContent("Files", value: "\(job.doneCount) \(job.doneWord), \(job.failedCount) failed")
                LabeledContent("Size", value: Format.size(job.totalBytes))
            }
            Section("Files") {
                ForEach(job.items.filter { $0.kind != .directory }) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: icon(item.state)).foregroundStyle(color(item.state))
                            Text(URL(fileURLWithPath: item.destination.isEmpty ? item.source : item.destination).lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let hash = item.sha256 {
                            Text("SHA-256 \(hash)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if let note = item.note {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(job.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: TransferStore.receiptURL(job)) { Image(systemName: "square.and.arrow.up") }
            }
        }
    }

    private func icon(_ state: TransferItem.State) -> String {
        switch state {
        case .done: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .verified: "checkmark.circle"
        case .pending: "circle.dashed"
        }
    }

    private func color(_ state: TransferItem.State) -> Color {
        switch state {
        case .done: .green
        case .failed: .red
        case .verified, .pending: .secondary
        }
    }
}

/// History of finished transfers.
struct ActivityView: View {
    @Environment(TransferCenter.self) private var transfers
    @State private var receipts: [TransferJob]?

    var body: some View {
        List(receipts ?? []) { job in
            NavigationLink {
                ReceiptView(job: job)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title).lineLimit(1)
                    Text("\(Format.date(job.finishedAt)) · \(job.doneCount) \(job.doneWord)\(job.failedCount > 0 ? ", \(job.failedCount) failed" : "")")
                        .font(.caption)
                        .foregroundStyle(job.failedCount > 0 ? .orange : .secondary)
                }
            }
        }
        .overlay {
            if receipts == nil {
                ProgressView()
            } else if receipts?.isEmpty == true {
                ContentUnavailableView("No Activity Yet", systemImage: "checkmark.seal",
                                       description: Text("Copies, moves, uploads and downloads show up here with a receipt."))
            }
        }
        .navigationTitle("Activity")
        .toolbar {
            if TransferLog.exists {
                ShareLink("Share Transfer Log", item: TransferLog.url)
                    .accessibilityIdentifier("shareTransferLog")
            }
        }
        .task(id: transfers.revision) {
            receipts = await Task.detached { TransferStore.allReceipts() }.value
        }
    }
}
