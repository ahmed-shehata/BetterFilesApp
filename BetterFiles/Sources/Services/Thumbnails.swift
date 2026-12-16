import ImageIO
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers

extension FileItem {
    var isImage: Bool { !isDirectory && (contentType?.conforms(to: .image) ?? false) }
    var isVideo: Bool {
        !isDirectory && ((contentType?.conforms(to: .movie) ?? false) || (contentType?.conforms(to: .video) ?? false))
    }
    /// Photos and videos open in the swipeable gallery.
    var isMedia: Bool { isImage || isVideo }

    /// Types worth asking Quick Look for a real thumbnail. Plain text and
    /// source code are left out: their thumbnails are mostly blank pages.
    var wantsThumbnail: Bool {
        guard !isDirectory, let type = contentType else { return false }
        let visual: [UTType] = [.image, .movie, .video, .pdf, .presentation, .spreadsheet,
                                .rtf, .rtfd, .usdz, .threeDContent, .epub]
        if visual.contains(where: type.conforms(to:)) { return true }
        // Pages, Numbers, Keynote and similar document packages.
        return type.conforms(to: .compositeContent) && !type.conforms(to: .text)
    }
}

/// Generates and caches Quick Look thumbnails.
actor Thumbnails {
    static let shared = Thumbnails()

    private let cache = NSCache<NSString, UIImage>()
    /// Items Quick Look couldn't thumbnail, so we don't keep asking.
    private var failed = Set<String>()

    init() {
        cache.countLimit = 600
    }

    func image(for item: FileItem, side: CGFloat, scale: CGFloat) async -> UIImage? {
        guard item.wantsThumbnail else { return nil }
        // Undownloaded cloud files: iCloud often keeps a server-side thumbnail,
        // which Quick Look returns without downloading the file.
        let key = "\(item.url.path)|\(item.modified?.timeIntervalSince1970 ?? 0)|\(Int(side))|\(item.isAvailableLocally)"
        if let cached = cache.object(forKey: key as NSString) { return cached }
        if failed.contains(key) { return nil }

        let request = QLThumbnailGenerator.Request(
            fileAt: item.url,
            size: CGSize(width: side, height: side),
            scale: scale,
            representationTypes: .thumbnail
        )
        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else {
            failed.insert(key)
            return nil
        }
        let image = representation.uiImage
        cache.setObject(image, forKey: key as NSString)
        return image
    }
}

/// Loads a full-screen image downsampled to display size, so huge photos
/// don't use hundreds of megabytes.
enum ImageLoader {
    static func load(_ url: URL, maxPixels: CGFloat) -> UIImage? {
        var coordinationError: NSError?
        var image: UIImage?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(readURL as CFURL, options) else { return }
            let thumbOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ] as CFDictionary
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) {
                image = UIImage(cgImage: cgImage)
            }
        }
        return image
    }
}
