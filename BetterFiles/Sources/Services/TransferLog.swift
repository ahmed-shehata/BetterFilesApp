import Foundation
import UIKit

/// A short record of what happened to transfers while the app was off screen:
/// when iOS gave or took back background time, and when connections dropped.
/// Stays on the device unless the user shares it. No file or server names.
enum TransferLog {
    static var url: URL { TransferStore.support.appendingPathComponent("Transfer Log.txt") }
    private static let queue = DispatchQueue(label: "transfer-log", qos: .utility)
    private static let limit = 128 * 1024

    static func add(_ text: String) {
        let date = Date()
        queue.async {
            var data = (try? Data(contentsOf: url)) ?? Data()
            if data.count > limit { data = Data(data.suffix(limit / 2).drop { $0 != 10 }.dropFirst()) }
            data.append(Data("\(date.formatted(.iso8601.time(includingFractionalSeconds: false)))  \(text)\n".utf8))
            try? FileManager.default.createDirectory(at: TransferStore.support, withIntermediateDirectories: true)
            // Must stay writable while the device is locked.
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// What the log needs to make sense later.
    @MainActor static var system: String {
        let info = Bundle.main.infoDictionary
        return "BetterFiles \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")), "
            + "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion), "
            + "low power \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")"
    }
}
