import SwiftUI

/// File icon: a Quick Look thumbnail when available, otherwise a symbol.
struct ItemIcon: View {
    let item: FileItem
    let side: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: side * 0.14, style: .continuous))
                if item.isVideo {
                    Image(systemName: "play.fill")
                        .font(.system(size: side * 0.22, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                }
            } else {
                Image(systemName: item.symbol)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(item.tint)
                    .padding(side * 0.16)
                    .frame(width: side, height: side)
            }
        }
        .frame(width: side, height: side)
        .task(id: "\(item.url.path)|\(item.modified?.timeIntervalSince1970 ?? 0)|\(item.isAvailableLocally)") {
            thumbnail = await Thumbnails.shared.image(for: item, side: side, scale: displayScale)
        }
    }
}

/// Small badge describing an item's iCloud state.
struct CloudBadge: View {
    let state: FileItem.CloudState

    var body: some View {
        switch state {
        case .notDownloaded:
            Image(systemName: "icloud.and.arrow.down")
                .foregroundStyle(.tint)
                .accessibilityLabel("Not downloaded")
        case .downloading:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Downloading")
        case .local, .downloaded:
            EmptyView()
        }
    }
}

struct FileRow: View {
    let item: FileItem
    /// When set (search results), shows the item's folder relative to this root.
    var searchRoot: URL?

    var body: some View {
        HStack(spacing: 12) {
            ItemIcon(item: item, side: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 4)
            CloudBadge(state: item.cloud)
        }
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        if let searchRoot {
            let parent = item.url.deletingLastPathComponent().standardizedFileURL.path
            let root = searchRoot.standardizedFileURL.path
            let relative = parent.hasPrefix(root) ? String(parent.dropFirst(root.count)) : parent
            return relative.isEmpty ? "In this folder" : "In " + relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let date = Format.relative(item.modified)
        if item.isAppFolder {
            // iOS calls app folders "Documents" and hides which app they're from.
            let label = item.name == "Documents" ? "App folder · hold to name" : "App folder"
            return [label, item.childCountLabel].compactMap { $0 }.joined(separator: " · ")
        }
        if item.isDirectory {
            guard let count = item.childCountLabel else { return date }
            return date.isEmpty ? count : "\(count) · \(date)"
        }
        let parts = [item.sizeLabel, date.isEmpty ? nil : date].compactMap { $0 }
        return parts.isEmpty ? item.kindDescription : parts.joined(separator: " · ")
    }
}

struct FileGridCell: View {
    let item: FileItem

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                ItemIcon(item: item, side: 72)
                CloudBadge(state: item.cloud)
                    .padding(4)
                    .background(.thinMaterial, in: Circle())
                    .opacity(item.isAvailableLocally ? 0 : 1)
            }
            Text(item.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
            Text((item.isDirectory ? item.childCountLabel : item.sizeLabel) ?? Format.relative(item.modified))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .contentShape(Rectangle())
    }
}
