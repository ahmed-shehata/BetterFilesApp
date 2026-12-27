import Foundation

/// Something being copied has the same name as something already there.
struct NameConflict {
    enum Kind {
        /// Two files: the new one can replace the old one.
        case file
        /// Two folders: the new one can be merged into the old one.
        case folder
        /// A file and a folder, or something that only works as a whole
        /// (packages and links). These can only be kept side by side.
        case different
    }

    /// The new item, as listed in the job's `sources`.
    let source: String
    let name: String
    let kind: Kind
    var oldSize: Int64?
    var oldDate: Date?
    var newSize: Int64?
    var newDate: Date?

    /// Compares two items on this device.
    static func kind(new: URL, old: URL) -> Kind {
        let isFolder = FileDetails(current: new).isDirectory
        guard isFolder == FileDetails(current: old).isDirectory, !isLink(old) else { return .different }
        guard isFolder else { return .file }
        return isPackage(new) || isPackage(old) ? .different : .folder
    }

    static func isPackage(_ url: URL) -> Bool {
        !url.pathExtension.isEmpty && FileDetails.values(of: URL(fileURLWithPath: url.path), [.isPackageKey])?.isPackage == true
    }

    static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }
}

enum NameChoice: Equatable {
    /// Replace a file, or merge a folder into the one that's there.
    case replace
    case keepBoth
    case skip
}

/// The user chose to stop when asked about a name. Nothing was copied yet.
struct StoppedByUser: Error {}

/// Asks what to do about names that are taken. Returns a choice for every
/// conflict's `source`, or nil to stop the whole job.
typealias NameResolver = ([NameConflict]) -> [String: NameChoice]?
