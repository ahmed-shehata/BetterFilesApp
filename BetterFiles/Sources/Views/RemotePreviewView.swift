import AVFoundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Shows a file on a server without saving it. Text is read into memory;
/// anything else is fetched to a temporary file, deleted when this closes.
struct RemotePreviewView: View {
    let item: FileItem
    let path: String
    let server: RemoteServer
    /// Called just before this closes, so the next screen can open afterwards.
    let onShare: () -> Void
    let onCopy: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(TransferCenter.self) private var transfers
    @State private var content = Content.loading
    @State private var download: TemporaryDownload?
    @State private var attempt = 0
    @State private var allowsBig = false

    private enum Content {
        case loading
        /// `isWhole` is false if only the start of the file is shown.
        case text(String, isWhole: Bool)
        case file(URL)
        case big
        case unsupported
        case failed(String)
    }

    /// Bigger files ask first, because they have to load completely.
    private static let bigSize: Int64 = 50_000_000

    var body: some View {
        NavigationStack {
            main
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }.accessibilityIdentifier("closePreview")
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button("Copy To…", systemImage: "square.and.arrow.down") { close(then: onCopy) }
                        Button("Share", systemImage: "square.and.arrow.up") { close(then: onShare) }
                    }
                }
        }
        .task(id: attempt) { await load() }
        .onDisappear { download?.discard() }
    }

    @ViewBuilder
    private var main: some View {
        switch content {
        case .loading:
            VStack(spacing: 12) {
                if let download, download.progress.overallFraction > 0 {
                    ProgressView(value: download.progress.overallFraction)
                } else {
                    ProgressView()
                }
                Text(download?.progress.problem ?? download?.progress.speedText ?? "Loading…")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 280)
            .padding()
        case .text(let text, let isWhole):
            TextPreviewView(text: text)
                .ignoresSafeArea(edges: .bottom)
                .safeAreaInset(edge: .bottom) {
                    if !isWhole {
                        Text("Showing the first \(Format.size(Int64(TextPreview.limit)))\(item.size.map { " of \(Format.size($0))" } ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(.bar)
                    }
                }
        case .file(let url):
            QuickLookView(url: url).ignoresSafeArea(edges: .bottom)
        case .big:
            ContentUnavailableView {
                Label("Large File", systemImage: item.symbol)
            } description: {
                Text("All \(Format.size(item.size)) has to load before it can be shown.")
            } actions: {
                Button("Load Preview") {
                    allowsBig = true
                    attempt += 1
                }
                .buttonStyle(.borderedProminent)
            }
        case .unsupported:
            ContentUnavailableView("No Preview", systemImage: item.symbol,
                                   description: Text("This kind of file can't be shown here. You can still copy or share it."))
        case .failed(let reason):
            ContentUnavailableView {
                Label("Couldn't Load Preview", systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button("Try Again") { attempt += 1 }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func close(then action: () -> Void) {
        action()
        dismiss()
    }

    private func load() async {
        content = .loading
        UIApplication.shared.isIdleTimerDisabled = true
        let result = await fetch()
        UIApplication.shared.isIdleTimerDisabled = transfers.active != nil
        if Task.isCancelled { download?.discard() } else { content = result }
    }

    private func fetch() async -> Content {
        let type = item.contentType
        if !allowsBig, TextPreview.isWorthTrying(type) {
            do {
                if let (text, isWhole) = try await readText() { return .text(text, isWhole: isWhole) }
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        // Not text, so only worth loading if iOS knows the type.
        guard let type, !type.isDynamic, type != .data, !type.conforms(to: .archive), Self.isPlayable(type) else { return .unsupported }
        // Without a size it could be anything, so ask then too.
        if !allowsBig, (item.size ?? .max) > Self.bigSize { return .big }

        let download = TemporaryDownload(paths: [path], server: server)
        self.download = download
        guard let url = await download.fetch()?.first else { return .failed(download.problem ?? "The file couldn't be loaded.") }
        return QLPreviewController.canPreview(url as NSURL) ? .file(url) : .unsupported
    }

    /// Nil if it isn't text.
    private func readText() async throws -> (String, Bool)? {
        guard let client = RemoteServerStore.client(for: server.id) else { return nil }
        let path = path
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                defer { client.disconnect() }
                try client.connect()
                guard let start = try client.readStart(of: path, limit: TextPreview.limit, isWanted: TextPreview.looksLikeText),
                      let text = TextPreview.text(from: start.data, isWhole: start.isWhole) else { return nil }
                return (text, start.isWhole)
            }.value
        } onCancel: {
            client.abort()
        }
    }

    /// iOS can't play every kind of video or sound, e.g. MKV.
    private static func isPlayable(_ type: UTType) -> Bool {
        guard type.conforms(to: .audiovisualContent) else { return true }
        return AVURLAsset.audiovisualTypes().contains { UTType($0.rawValue).map(type.conforms(to:)) ?? false }
    }
}

/// Handles long text smoothly, and lets it be selected and searched.
private struct TextPreviewView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isFindInteractionEnabled = true
        view.alwaysBounceVertical = true
        view.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        view.accessibilityIdentifier = "textPreview"
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}

private struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Source { Source(url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
