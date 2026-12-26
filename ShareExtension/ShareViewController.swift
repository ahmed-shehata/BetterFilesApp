import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "BetterFiles" in the share sheet: collects the shared files, then opens the
/// app to pick a place. The app does the copying, so it gets the same progress,
/// checks and resume as every other transfer.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let state = ShareState()
    private let id = UUID()
    private var work: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let host = UIHostingController(rootView: ShareView(state: state, onCancel: { [weak self] in self?.cancel() },
                                                           onDone: { [weak self] in self?.complete() }))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        work = Task { await collect() }
    }

    private func collect() async {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        state.total = providers.count
        do {
            let folder = try SharedInbox.begin(id)
            var failed = 0
            for provider in providers {
                // One at a time: extensions have very little memory.
                do { try await SharedFile.save(provider, in: folder) } catch { failed += 1 }
                try Task.checkCancellation()
                state.done += 1
            }
            guard failed < providers.count else { throw CocoaError(.fileReadUnknown) }
            try SharedInbox.finish(id)
            if failed > 0 {
                state.phase = .ready("\(failed) of \(providers.count) couldn't be read. Open BetterFiles to save the rest.")
            } else if await openApp() {
                complete()
            } else {
                state.phase = .ready("Open BetterFiles to choose where to save.")
            }
        } catch {
            SharedInbox.cancel(id)
            guard !(error is CancellationError) else { return }
            state.phase = .failed("These files couldn't be read. There may not be enough free space.")
        }
    }

    /// Share extensions have no direct way to open their app, so ask the
    /// application object that hosts this view.
    private func openApp() async -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                return await withCheckedContinuation { continuation in
                    application.open(SharedInbox.openURL, options: [:]) { continuation.resume(returning: $0) }
                }
            }
            responder = current.next
        }
        return false
    }

    private func cancel() {
        work?.cancel()
        SharedInbox.cancel(id)
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    private func complete() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

/// Copies one shared item into a folder without loading it into memory.
enum SharedFile {
    static func save(_ provider: NSItemProvider, in folder: URL) async throws {
        if let type = provider.registeredTypeIdentifiers.first(where: isFile) {
            do {
                try await saveRepresentation(of: provider, type: type, in: folder)
                return
            } catch {
                if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) { throw error }
            }
        }
        try await saveFileURL(of: provider, in: folder)
    }

    /// A real file format, not a link to one.
    private static func isFile(_ identifier: String) -> Bool {
        guard let type = UTType(identifier) else { return !identifier.isEmpty }
        return !type.conforms(to: .url) && !type.conforms(to: .directory)
    }

    private static func saveRepresentation(of provider: NSItemProvider, type: String, in folder: URL) async throws {
        let suggested = provider.suggestedName
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                // The file only exists until this returns.
                continuation.resume(with: Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    try FileManager.default.copyItem(at: url, to: SharedInbox.place(name(suggested, for: url, type: type), in: folder))
                })
            }
        }
    }

    /// The name the user knows, with the extension of the actual file.
    private static func name(_ suggested: String?, for url: URL, type: String) -> String {
        guard let suggested, !suggested.isEmpty else { return url.lastPathComponent }
        var ext = url.pathExtension
        if ext.isEmpty { ext = UTType(type)?.preferredFilenameExtension ?? "" }
        if ext.isEmpty || (suggested as NSString).pathExtension.lowercased() == ext.lowercased() { return suggested }
        return "\(suggested).\(ext)"
    }

    private static func saveFileURL(of provider: NSItemProvider, in folder: URL) async throws {
        let item = try await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
        guard let url = item as? URL ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }), url.isFileURL else {
            throw CocoaError(.fileReadUnknown)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordination) { url in
            do { try FileManager.default.copyItem(at: url, to: SharedInbox.place(url.lastPathComponent, in: folder)) } catch { failure = error }
        }
        if let error = coordination ?? failure { throw error }
    }
}

@Observable
final class ShareState {
    enum Phase: Equatable { case collecting, ready(String), failed(String) }
    var phase = Phase.collecting
    var done = 0
    var total = 0
}

private struct ShareView: View {
    let state: ShareState
    let onCancel: () -> Void
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                switch state.phase {
                case .collecting:
                    ProgressView(value: Double(state.done), total: Double(max(state.total, 1)))
                        .frame(maxWidth: 240)
                    Text(state.total == 1 ? "Getting your file ready…" : "Getting \(state.total) files ready…")
                        .foregroundStyle(.secondary)
                case .ready(let message):
                    Image(systemName: "tray.and.arrow.down.fill").font(.largeTitle).foregroundStyle(.tint)
                    Text(message).multilineTextAlignment(.center)
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                    Text(message).multilineTextAlignment(.center)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("BetterFiles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if state.phase == .collecting {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("Done", action: onDone) }
                }
            }
        }
    }
}
