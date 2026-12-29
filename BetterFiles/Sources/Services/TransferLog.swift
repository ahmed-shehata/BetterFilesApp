import Foundation
import Network
import UIKit

/// A short record of what happened to transfers while the app was off screen:
/// when iOS gave or took back background time, and when connections dropped.
/// Detailed logs, turned on in Settings, add how fast each file went and how the
/// connection was doing. Stays on the device unless the user shares it. No file
/// or server names, addresses or passwords.
enum TransferLog {
    static var url: URL { TransferStore.support.appendingPathComponent("Transfer Log.txt") }
    private static let queue = DispatchQueue(label: "transfer-log", qos: .utility)
    private static var limit: Int { (isDetailed ? 512 : 128) * 1024 }

    static let detailedKey = "detailedTransferLogs"
    static var isDetailed: Bool { UserDefaults.standard.bool(forKey: detailedKey) }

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

    static func clear() {
        queue.sync { try? FileManager.default.removeItem(at: url) }
    }

    /// Notes which network is in use whenever it changes, while detailed logs are on.
    @MainActor static func watchNetwork() {
        network?.cancel()
        network = nil
        guard isDetailed else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let kinds = path.availableInterfaces.map { interface in
                switch interface.type {
                case .wifi: "Wi-Fi"
                case .cellular: "cellular"
                case .wiredEthernet: "wired"
                case .loopback: "loopback"
                default: "VPN or other"
                }
            }
            add("Network: \(path.status == .satisfied ? kinds.joined(separator: ", ") : "none")"
                + (path.isExpensive ? ", expensive" : "") + (path.isConstrained ? ", Low Data Mode" : ""))
        }
        monitor.start(queue: queue)
        network = monitor
    }
    @MainActor private static var network: NWPathMonitor?

    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// What the log needs to make sense later.
    @MainActor static var system: String {
        let info = Bundle.main.infoDictionary
        return "BetterFiles \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")), "
            + "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion), "
            + "low power \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")"
    }
}
