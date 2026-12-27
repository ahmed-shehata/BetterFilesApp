import UIKit

/// Shows one alert at a time over whatever is on screen, including sheets.
/// SwiftUI alerts are dropped silently when something else is already presented.
@MainActor
enum AlertPresenter {
    /// Waits for the app to be on screen, shows the alert and returns once it's
    /// closed: true if the user picked `action`.
    static func show(title: String, message: String, action: String?) async -> Bool {
        var picked = false
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let action {
            alert.addAction(UIAlertAction(title: "Later", style: .cancel))
            let main = UIAlertAction(title: action, style: .default) { _ in picked = true }
            alert.addAction(main)
            alert.preferredAction = main
        } else {
            alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        }
        while true {
            if let top = topController() {
                top.present(alert, animated: true)
                break
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        repeat {
            try? await Task.sleep(for: .milliseconds(200))
        } while alert.presentingViewController != nil
        return picked
    }

    struct Option<Value> {
        let title: String
        let value: Value
        var style: UIAlertAction.Style = .default
        var isPreferred = false

        init(_ title: String, _ value: Value, style: UIAlertAction.Style = .default, isPreferred: Bool = false) {
            self.title = title
            self.value = value
            self.style = style
            self.isPreferred = isPreferred
        }
    }

    /// Asks a question that needs an answer. If something else closes the alert
    /// (like the sheet under it going away), it's asked again.
    static func choose<Value>(title: String, message: String, options: [Option<Value>]) async -> Value {
        var picked: Value?
        while true {
            guard let top = topController() else {
                try? await Task.sleep(for: .milliseconds(400))
                continue
            }
            let alert = UIAlertController(title: title, message: message.isEmpty ? nil : message, preferredStyle: .alert)
            for option in options {
                let action = UIAlertAction(title: option.title, style: option.style) { _ in picked = option.value }
                alert.addAction(action)
                if option.isPreferred { alert.preferredAction = action }
            }
            top.present(alert, animated: true)
            repeat {
                try? await Task.sleep(for: .milliseconds(200))
            } while alert.presentingViewController != nil
            if let picked { return picked }
        }
    }

    /// Shows the share sheet and returns once the user is done with it.
    static func share(_ files: [URL]) async {
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        while true {
            if let top = topController() {
                // iPad shows it as a popover, which needs an anchor.
                sheet.popoverPresentationController?.sourceView = top.view
                sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
                sheet.popoverPresentationController?.permittedArrowDirections = []
                top.present(sheet, animated: true)
                break
            }
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
        }
        repeat {
            try? await Task.sleep(for: .milliseconds(300))
        } while sheet.presentingViewController != nil
    }

    /// Closes any open sheet. Returns whether there was one.
    static func closeSheets() async -> Bool {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        guard let root = windows.first?.rootViewController else { return false }
        // Never take an alert away before it's been read.
        func alertIsOpen() -> Bool {
            var top: UIViewController? = root
            while let current = top {
                if current is UIAlertController { return true }
                top = current.presentedViewController
            }
            return false
        }
        while alertIsOpen(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
        guard root.presentedViewController != nil, !Task.isCancelled else { return false }
        await withCheckedContinuation { continuation in
            root.dismiss(animated: true) { continuation.resume() }
        }
        return true
    }

    /// The front-most screen, or nil while something is opening, closing or already an alert.
    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first,
              var top = window.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        guard !(top is UIAlertController), !top.isBeingPresented, !top.isBeingDismissed, top.view.window != nil else { return nil }
        return top
    }
}
