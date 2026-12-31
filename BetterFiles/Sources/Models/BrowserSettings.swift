import Foundation

enum SortKey: String, CaseIterable, Identifiable {
    case name, modified, size, kind
    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "Name"
        case .modified: "Date Modified"
        case .size: "Size"
        case .kind: "Kind"
        }
    }
}

enum ViewMode: String, CaseIterable, Identifiable {
    case list, grid
    var id: String { rawValue }
}

/// How files get from one server to another.
enum RelayMethod: String, CaseIterable, Identifiable {
    /// Download each file to this device, then upload it.
    case storeFirst
    /// Upload while downloading, without storing anything.
    case passThrough

    static let key = "relayMethod"
    static var current: RelayMethod { UserDefaults.standard.string(forKey: key).flatMap(RelayMethod.init) ?? .storeFirst }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .storeFirst: "Download, Then Upload"
        case .passThrough: "Both at Once"
        }
    }

    var detail: String {
        switch self {
        case .storeFirst: "Each file is stored on this device until it's uploaded. Usually faster over Wi-Fi."
        case .passThrough: "Nothing is stored on this device. Can be faster on a wired connection."
        }
    }
}

enum FileSorter {
    static func sorted(_ items: [FileItem], by key: SortKey, ascending: Bool, foldersFirst: Bool) -> [FileItem] {
        items.sorted { a, b in
            if foldersFirst, a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            let order: ComparisonResult
            switch key {
            case .name:
                order = a.name.localizedStandardCompare(b.name)
            case .modified:
                order = compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .size:
                order = compare(a.size ?? -1, b.size ?? -1)
            case .kind:
                let kinds = a.kindDescription.localizedStandardCompare(b.kindDescription)
                order = kinds == .orderedSame ? a.name.localizedStandardCompare(b.name) : kinds
            }
            if order == .orderedSame {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}

enum Format {
    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func date(_ date: Date?) -> String {
        guard let date = date?.ifKnown else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func relative(_ date: Date?) -> String {
        guard let date = date?.ifKnown else { return "" }
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

extension Date {
    /// Nil for the first days of 1970 and 1980. That's what servers and drives
    /// give when they have no date, because their clocks count from there.
    var ifKnown: Date? {
        let day: TimeInterval = 86400
        let seconds = timeIntervalSince1970
        return abs(seconds) <= day || abs(seconds - 3652 * day) <= day ? nil : self
    }
}
