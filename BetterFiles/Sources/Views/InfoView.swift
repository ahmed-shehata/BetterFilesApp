import SwiftUI

struct InfoView: View {
    let item: FileItem

    @Environment(\.dismiss) private var dismiss
    @State private var folderSize: FileService.FolderSize?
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

                Section {
                    LabeledContent("Kind", value: item.kindDescription)
                    LabeledContent("Size", value: sizeText)
                    if let folderSize {
                        LabeledContent("Contains", value: containsText(folderSize))
                        if folderSize.cloudFiles > 0 {
                            LabeledContent("In iCloud Only", value: "\(Format.size(folderSize.cloudBytes)) in \(count(folderSize.cloudFiles, "file"))")
                        }
                    }
                    LabeledContent("Created", value: Format.date(item.created))
                    LabeledContent("Modified", value: Format.date(item.modified))
                    if item.cloud != .local {
                        LabeledContent("iCloud", value: cloudText)
                    }
                } footer: {
                    if let problem = item.detailsProblem {
                        Text("iOS wouldn't give this file's details: \(problem)").textSelection(.enabled)
                    }
                }

                if !item.isDirectory, !item.isPackage {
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
                if item.isDirectory || item.isPackage {
                    for await size in FileService.folderSizes(item.url) {
                        folderSize = size
                    }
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
        if item.isDirectory || item.isPackage {
            guard let folderSize else { return "Calculating…" }
            return Format.size(folderSize.bytes) + (folderSize.finished ? "" : " so far…")
        }
        return item.size == nil ? "Unknown" : Format.size(item.size)
    }

    private func containsText(_ size: FileService.FolderSize) -> String {
        size.folders == 0 ? count(size.files, "file") : "\(count(size.files, "file")) in \(count(size.folders, "folder"))"
    }

    private func count(_ n: Int, _ noun: String) -> String {
        "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")"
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
