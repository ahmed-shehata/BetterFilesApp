import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers

/// Generates and caches Quick Look thumbnails for downloaded files.
actor Thumbnails {
    static let shared = Thumbnails()

    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 400
    }

    func image(for item: FileItem, side: CGFloat, scale: CGFloat) async -> UIImage? {
        guard !item.isDirectory, item.isAvailableLocally, let type = item.contentType,
              type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .pdf)
                || type.conforms(to: .presentation) || type.conforms(to: .spreadsheet)
        else { return nil }

        let key = "\(item.url.path)|\(item.modified?.timeIntervalSince1970 ?? 0)|\(Int(side))" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let request = QLThumbnailGenerator.Request(
            fileAt: item.url,
            size: CGSize(width: side, height: side),
            scale: scale,
            representationTypes: .thumbnail
        )
        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else {
            return nil
        }
        let image = representation.uiImage
        cache.setObject(image, forKey: key)
        return image
    }
}
