import Foundation

/// Finds which installed app owns an app folder, by asking LaunchServices for
/// each app's data container. Uses private API, so it's only compiled in when
/// PRIVATE_APP_LOOKUP is set (never for App Store builds).
enum AppLookup {
    struct App {
        let name: String
        let bundleID: String
    }

    struct Report {
        var method = "Unavailable"
        var appsSeen = 0
        var containersSeen = 0
        var match: App?
    }

    /// The app whose data container holds this Documents folder.
    static func app(for documents: URL) -> App? {
        report(for: documents).match
    }

    static func report(for documents: URL) -> Report {
        #if PRIVATE_APP_LOOKUP
        let index = containerIndex
        var report = Report(method: index.method, appsSeen: index.appsSeen, containersSeen: index.apps.count)
        report.match = index.apps[normalized(documents.deletingLastPathComponent())]
        return report
        #else
        return Report()
        #endif
    }

    #if PRIVATE_APP_LOOKUP
    private struct Index {
        var method: String
        var appsSeen: Int
        var apps: [String: App]
    }

    private static let containerIndex: Index = {
        var index = Index(method: "None worked", appsSeen: 0, apps: [:])
        for (method, records) in [("LSApplicationRecord", applicationRecords()), ("LSApplicationWorkspace", workspaceProxies())] {
            guard let records, !records.isEmpty else { continue }
            var apps: [String: App] = [:]
            for record in records {
                guard let container = url(record, "dataContainerURL"),
                      let bundleID = string(record, "bundleIdentifier") else { continue }
                let name = string(record, "localizedName") ?? bundleID
                apps[normalized(container)] = App(name: name, bundleID: bundleID)
            }
            index = Index(method: method, appsSeen: records.count, apps: apps)
            if !apps.isEmpty { break }
        }
        return index
    }()

    /// iOS 14+: +[LSApplicationRecord enumeratorWithOptions:].
    private static func applicationRecords() -> [NSObject]? {
        guard let cls = NSClassFromString("LSApplicationRecord") as AnyObject?,
              cls.responds(to: NSSelectorFromString("enumeratorWithOptions:")) else { return nil }
        let selector = NSSelectorFromString("enumeratorWithOptions:")
        typealias Fn = @convention(c) (AnyObject, Selector, UInt) -> AnyObject?
        guard let imp = (cls as? NSObject.Type)?.method(for: selector) else { return nil }
        let call = unsafeBitCast(imp, to: Fn.self)
        guard let enumerator = call(cls, selector, 0) as? NSEnumerator else { return nil }
        return enumerator.allObjects.compactMap { $0 as? NSObject }
    }

    /// Older route: [[LSApplicationWorkspace defaultWorkspace] allInstalledApplications].
    private static func workspaceProxies() -> [NSObject]? {
        guard let cls = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("defaultWorkspace")),
              let workspace = cls.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject,
              workspace.responds(to: NSSelectorFromString("allInstalledApplications")) else { return nil }
        return workspace.perform(NSSelectorFromString("allInstalledApplications"))?
            .takeUnretainedValue() as? [NSObject]
    }

    private static func string(_ object: NSObject, _ key: String) -> String? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key) as? String
    }

    private static func url(_ object: NSObject, _ key: String) -> URL? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key) as? URL
    }
    #endif

    /// Container paths without the /private prefix or a trailing slash.
    private static func normalized(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        if path.hasPrefix("/private/") { path.removeFirst("/private".count) }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
