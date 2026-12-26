import Foundation
import UniformTypeIdentifiers

/// Decides whether a file is readable text, and turns its bytes into it.
enum TextPreview {
    /// How much of a long file is loaded.
    static let limit = 1_000_000

    /// Types to try as text. Unknown types are worth a look too: settings and
    /// log files often have endings iOS doesn't know.
    static func isWorthTrying(_ type: UTType?) -> Bool {
        guard let type, !type.isDynamic else { return true }
        if [.image, .rtf, .html, .audiovisualContent].contains(where: type.conforms(to:)) { return false }
        return type == .data || [.text, .propertyList, .script].contains(where: type.conforms(to:))
    }

    /// Whether the start of a file looks like text.
    static func looksLikeText(_ data: Data) -> Bool {
        if isUTF16(data) { return true }
        let sample = data.prefix(8192)
        // Tab, line breaks, form feed and escape (terminal colours) are normal in text.
        let odd = sample.filter { $0 < 32 && ![9, 10, 12, 13, 27].contains($0) }
        return !odd.contains(0) && odd.count * 100 <= sample.count
    }

    /// `isWhole` is false if the file continues, so it may be cut inside a character.
    static func text(from data: Data, isWhole: Bool) -> String? {
        guard looksLikeText(data) else { return nil }
        if isUTF16(data) { return String(data: isWhole ? data : data.prefix(data.count & ~1), encoding: .utf16) }
        var start = data
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { start = start.dropFirst(3) }
        for cut in 0...(isWhole ? 0 : min(3, start.count)) {
            if let text = String(data: start.dropLast(cut), encoding: .utf8) { return text }
        }
        // Older encodings, such as Windows Arabic or Western.
        var converted: NSString?
        let encoding = NSString.stringEncoding(for: Data(start), encodingOptions: [.allowLossyKey: false], convertedString: &converted, usedLossyConversion: nil)
        if encoding != 0, let converted { return converted as String }
        return String(data: start, encoding: .isoLatin1)
    }

    private static func isUTF16(_ data: Data) -> Bool { data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) }
}
