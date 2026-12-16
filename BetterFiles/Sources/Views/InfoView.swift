import SwiftUI

struct InfoView: View {
    let item: FileItem

    @Environment(\.dismiss) private var dismiss
    @State private var folderSize: (bytes: Int64, files: Int)?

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
