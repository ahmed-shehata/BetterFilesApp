import SwiftUI

struct InfoView: View {
    let item: FileItem

    @Environment(\.dismiss) private var dismiss
    @State private var folderSize: (bytes: Int64, files: Int)?
    @State private var hash: String?
    @State private var hashing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        ItemIcon(item: item, side: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name)
                                .font(.headline)
                                .textSelection(.enabled)
                            Text(item.kindDescription)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if item.isAppFolder {
                    Section("App Folder") {
                        LabeledContent("Name from iOS", value: (try? item.url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? "None")
                        LabeledContent("App ID", value: LocationStore.containerBundleID(for: item.url) ?? "Not readable")
                        let lookup = AppLookup.report(for: item.url)
                        LabeledContent("App lookup", value: lookup.method)
                        LabeledContent("Apps visible", value: "\(lookup.appsSeen) (\(lookup.containersSeen) with folders)")
                        LabeledContent("Matched app", value: lookup.match.map { "\($0.name) (\($0.bundleID))" } ?? "None")
                        Text(item.url.path)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                }

                Section {
                    LabeledContent("Kind", value: item.kindDescription)
                    LabeledContent("Size", value: sizeText)
                    if item.isDirectory, let folderSize {
                        LabeledContent("Contains", value: folderSize.files == 1 ? "1 file" : "\(folderSize.files) files")
                    }
                    LabeledContent("Created", value: Format.date(item.created))
                    LabeledContent("Modified", value: Format.date(item.modified))
                    if item.cloud != .local {
                        LabeledContent("iCloud", value: cloudText)
                    }
                }

                if !item.isDirectory {
                    Section("SHA-256") {
                        if let hash {
                            Text(hash)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                        } else if hashing {
                            HStack { ProgressView(); Text("Calculating…").foregroundStyle(.secondary) }
                        } else {
                            Button("Calculate Checksum") { calculateHash() }
                        }
                    }
                }

                Section("Where") {
                    Text(item.url.deletingLastPathComponent().path)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                if item.isDirectory {
                    folderSize = await FileService.folderSize(item.url)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func calculateHash() {
        hashing = true
        let url = item.url
        Task {
            let digest = await Task.detached(priority: .userInitiated) {
                try? FileHasher.coordinatedSHA256(of: url)
            }.value
            hash = digest?.hash ?? "Couldn't read the file."
            hashing = false
        }
    }

    private var sizeText: String {
        if item.isDirectory {
            guard let folderSize else { return "Calculating…" }
            return Format.size(folderSize.bytes) + " (downloaded files)"
        }
        return item.cloud == .notDownloaded ? "Not downloaded" : Format.size(item.size)
    }

    private var cloudText: String {
        switch item.cloud {
        case .downloaded: "Downloaded"
        case .notDownloaded: "Not downloaded"
        case .downloading: "Downloading…"
        case .local: "Local"
        }
    }
}
