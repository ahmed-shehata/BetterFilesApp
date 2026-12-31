import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A single entry in a folder listing.
struct FileItem: Identifiable, Hashable {
    enum CloudState: Hashable {
        /// Not stored in a cloud provider.
        case local
        /// Cloud item with a local copy.
        case downloaded
        /// Cloud item that only exists as a placeholder.
        case notDownloaded
        /// Cloud item that is being downloaded.
        case downloading
    }

    /// The real URL of the item. For legacy `.name.icloud` placeholders this is
    /// the URL the file will have once downloaded.
    let url: URL
    var name: String
    let isDirectory: Bool
    /// Nil if unknown, e.g. when a server doesn't say.
    var size: Int64?
    let modified: Date?
    let created: Date?
    let contentType: UTType?
    let isHidden: Bool
    let cloud: CloudState
    /// For folders: how many visible items are directly inside (nil if unknown).
    var childCount: Int?
    /// Another app's folder (or BetterFiles' own) shown inside On My iPhone.
    var isAppFolder = false
    /// A folder that acts as one file, e.g. some Pages documents.
    var isPackage = false

    /// Why iOS wouldn't give this item's size and dates, if it didn't.
    var detailsProblem: String?

    var id: URL { url }

    var childCountLabel: String? {
        guard let childCount else { return nil }
        return childCount == 1 ? "1 item" : "\(childCount) items"
    }

    /// What to show as the size of a file, or nil if there's nothing useful to say.
    var sizeLabel: String? {
        if let size { return Format.size(size) }
        switch cloud {
        case .notDownloaded: return "In iCloud"
        case .downloading: return "Downloading…"
        case .local, .downloaded: return nil
        }
    }

    var isAvailableLocally: Bool {
        cloud == .local || cloud == .downloaded
    }

    var kindDescription: String {
        if isDirectory { return "Folder" }
        return contentType?.localizedDescription ?? (url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased() + " file")
    }

    var symbol: String {
        if isAppFolder { return "folder.fill.badge.gearshape" }
        if isDirectory { return "folder.fill" }
        guard let type = contentType else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "archivebox" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .text) { return "doc.text" }
        if type.conforms(to: .application) || type.conforms(to: .executable) { return "app" }
        return "doc"
    }

    var tint: Color {
        if isDirectory { return .accentColor }
        guard let type = contentType else { return .secondary }
        if type.conforms(to: .image) { return .orange }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .purple }
        if type.conforms(to: .audio) { return .pink }
        if type.conforms(to: .pdf) { return .red }
        if type.conforms(to: .archive) { return .brown }
        if type.conforms(to: .spreadsheet) { return .green }
        return .secondary
    }
}

extension FileItem {
    /// An item on a server. The URL only identifies it; it isn't a local file.
    init(remote entry: RemoteEntry, in folder: String) {
        url = URL(fileURLWithPath: RemotePath.join(folder, entry.name), isDirectory: entry.isDirectory)
        name = entry.name
        isDirectory = entry.isDirectory
        size = entry.size
        modified = entry.modified?.ifKnown
        created = nil
        contentType = entry.isDirectory ? .folder : UTType(filenameExtension: (entry.name as NSString).pathExtension)
        isHidden = entry.name.hasPrefix(".")
        cloud = .local
    }

    static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey,
        .creationDateKey, .contentTypeKey, .isHiddenKey, .isUbiquitousItemKey,
        .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
    ]

    /// The real name behind an older iCloud placeholder (`.name.icloud`), or nil if it isn't one.
    static func placeholderName(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return nil }
        return String(name.dropFirst().dropLast(".icloud".count))
    }

    /// Builds an item from a URL returned by a directory listing.
    init?(listingURL url: URL) {
        var name = url.lastPathComponent
        var realURL = url
        var isPlaceholder = false

        // Older iCloud Drive versions store undownloaded files as `.name.icloud`.
        if let realName = Self.placeholderName(name) {
            name = realName
            realURL = url.deletingLastPathComponent().appendingPathComponent(name)
            isPlaceholder = true
        }

        let values = FileDetails.values(of: url, Set(Self.resourceKeys))
        // Treat packages (e.g. .pages, .key) as files, not folders.
        let basics = FileDetails(of: url, values: values)
        let isDirectory = !isPlaceholder && basics.isDirectory && !(values?.isPackage ?? false)

        let cloud: CloudState
        if isPlaceholder {
            cloud = (values?.ubiquitousItemIsDownloading ?? false) ? .downloading : .notDownloaded
        } else if values?.isUbiquitousItem == true {
            switch values?.ubiquitousItemDownloadingStatus {
            case .some(.notDownloaded):
                cloud = (values?.ubiquitousItemIsDownloading ?? false) ? .downloading : .notDownloaded
            default:
                cloud = .downloaded
            }
        } else {
            cloud = .local
        }

        self.url = realURL
        self.name = name
        self.isDirectory = isDirectory
        self.size = isPlaceholder ? FileService.placeholderSize(url) : basics.size
        self.modified = basics.modified?.ifKnown
        self.created = basics.created?.ifKnown
        self.detailsProblem = basics.problem
        self.contentType = isPlaceholder
            ? UTType(filenameExtension: realURL.pathExtension)
            : (values?.contentType ?? (isDirectory ? .folder : UTType(filenameExtension: realURL.pathExtension)))
        self.isHidden = !isPlaceholder && ((values?.isHidden ?? false) || name.hasPrefix("."))
        self.cloud = cloud
        self.isPackage = !isPlaceholder && (values?.isDirectory ?? false) && (values?.isPackage ?? false)
    }
}
