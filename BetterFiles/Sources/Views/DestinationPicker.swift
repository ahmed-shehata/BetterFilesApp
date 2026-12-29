import SwiftUI

/// Lets the user browse saved locations and pick a destination folder.
/// Calls `onPick` with the folder and the root of its location.
struct DestinationPicker: View {
    let title: String
    let actionTitle: String
    let excluded: Set<URL>
    let onPick: (URL, URL) -> Void
    /// Also offer saved servers.
    var onPickServer: ((RemoteServer, String) -> Void)?
    /// Show the last places used, which save with one tap.
    var showsRecents = false
    /// Places on servers where these items can't go, like a folder inside itself.
    var isRemoteBlocked: (RemoteServer, String) -> Bool = { _, _ in false }
    var onCancel: () -> Void = {}

    @Environment(LocationStore.self) private var store
    @Environment(RemoteServerStore.self) private var servers
    @Environment(\.dismiss) private var dismiss
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if showsRecents { recents }
                if !store.locations.isEmpty {
                    Section("Locations") {
                        ForEach(store.locations) { location in
                            if let url = store.url(for: location) {
                                NavigationLink(value: FolderRoute(url: url, title: location.name, root: url)) {
                                    Label(location.name, systemImage: StorageKind(url: url).symbol)
                                }
                            }
                        }
                    }
                }
                Section("On This \(UIDevice.current.model)") {
                    NavigationLink(value: FolderRoute(url: store.appFolder, title: "BetterFiles", root: store.appFolder)) {
                        Label("BetterFiles", systemImage: StorageKind.appFolder.symbol)
                    }
                }
                favorites
                if onPickServer != nil, !servers.servers.isEmpty {
                    Section("Servers") {
                        ForEach(servers.servers) { server in
                            NavigationLink(value: RemoteRoute(server: server, path: server.startPath, title: server.title)) {
                                Label(server.title, systemImage: "server.rack")
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: FolderRoute.self) { route in
                DestinationFolderView(route: route, actionTitle: actionTitle, excluded: excluded,
                                      onCreate: { path.append($0) }) { url in
                    pick(url, route.root)
                }
            }
            .navigationDestination(for: RemoteRoute.self) { route in
                RemoteDestinationView(route: route, actionTitle: actionTitle, isBlocked: { isRemoteBlocked(route.server, $0) }, onCreate: { path.append($0) }) { folder in
                    pick(route.server, folder)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                        onCancel()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var favorites: some View {
        // Leaves out what's being moved or copied, and anything inside it.
        let folders = store.favorites.compactMap { favorite in
            store.folder(of: favorite).map { (id: favorite.id, folder: $0.folder, root: $0.root) }
        }.filter { place in
            !excluded.contains { RootView.steps(from: $0.standardizedFileURL.path, to: place.folder.standardizedFileURL.path) != nil }
        }
        let remote = onPickServer == nil ? [] : servers.favorites
        if !folders.isEmpty || !remote.isEmpty {
            Section("Favorites") {
                ForEach(folders, id: \.id) { place in
                    let name = store.shownName(of: place.folder)
                    NavigationLink(value: FolderRoute(url: place.folder, title: name, root: place.root)) {
                        Label(name, systemImage: "star.fill")
                    }
                }
                ForEach(remote) { favorite in
                    if let server = servers.server(favorite.serverID) {
                        NavigationLink(value: RemoteRoute(server: server, path: favorite.path, title: favorite.name)) {
                            Label("\(favorite.name) on \(server.title)", systemImage: "star.fill")
                        }
                    }
                }
            }
        }
    }

    private func pick(_ folder: URL, _ root: URL) {
        RecentDestination.add(folder: folder, root: root, store: store)
        dismiss()
        onPick(folder, root)
    }

    private func pick(_ server: RemoteServer, _ path: String) {
        let name = path == "/" || path.isEmpty ? server.title : "\(RemotePath.name(path)) on \(server.title)"
        RecentDestination.add(RecentDestination(place: .server(server.id), path: path, name: name))
        dismiss()
        onPickServer?(server, path)
    }

    @ViewBuilder
    private var recents: some View {
        let options = RecentDestination.all().compactMap { recent -> (recent: RecentDestination, symbol: String, save: () -> Void)? in
            if case .server(let id) = recent.place {
                guard onPickServer != nil, let server = servers.server(id) else { return nil }
                return (recent, "server.rack", { pick(server, recent.path) })
            }
            guard let (folder, root) = recent.folder(in: store) else { return nil }
            return (recent, "clock.arrow.circlepath", { pick(folder, root) })
        }.prefix(4)
        if !options.isEmpty {
            Section {
                ForEach(options, id: \.recent.id) { option in
                    Button(action: option.save) {
                        HStack {
                            Label(option.recent.name, systemImage: option.symbol)
                            Spacer()
                            Text("Save").foregroundStyle(.tint)
                        }
                    }
                    .foregroundStyle(.primary)
                }
            } header: {
                Text("Recent")
            } footer: {
                Text("Saves straight away.")
            }
        }
    }
}

private struct DestinationFolderView: View {
    let route: FolderRoute
    let actionTitle: String
    let excluded: Set<URL>
    /// Opens a folder that was just made.
    let onCreate: (FolderRoute) -> Void
    let onPick: (URL) -> Void

    @State private var folders: [FileItem]?

    var body: some View {
        List(folders ?? []) { folder in
            NavigationLink(value: FolderRoute(url: folder.url, title: folder.name, root: route.root)) {
                Label(folder.name, systemImage: "folder.fill")
            }
            .disabled(excluded.contains(folder.url))
        }
        .overlay {
            if folders == nil {
                ProgressView()
            } else if folders?.isEmpty == true {
                ContentUnavailableView("No Subfolders", systemImage: "folder")
            }
        }
        .navigationTitle(route.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button(actionTitle) { onPick(route.url) }
                    .buttonStyle(.borderedProminent)
                    .disabled(excluded.contains(route.url))
            }
        }
        .newFolderButton(isEnabled: folders != nil && !excluded.contains(route.url), taken: (folders ?? []).map(\.name)) { name in
            let folder = route.url
            let made = try await Task.detached(priority: .userInitiated) {
                try FileService.createFolder(named: name, in: folder)
            }.value
            onCreate(FolderRoute(url: made, title: made.lastPathComponent, root: route.root))
        }
        .task {
            let folder = route.url
            let items = await Task.detached(priority: .userInitiated) {
                (try? FileService.list(folder)) ?? []
            }.value
            folders = items
                .filter { $0.isDirectory && !$0.isHidden }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}

extension View {
    /// A New Folder button for picking a destination. `create` makes the
    /// folder and opens it, so the next tap can save there. `taken` are the
    /// names of the folders already here.
    func newFolderButton(isEnabled: Bool, taken: [String], create: @escaping (String) async throws -> Void) -> some View {
        modifier(NewFolderButton(isEnabled: isEnabled, taken: taken, create: create))
    }
}

private struct NewFolderButton: ViewModifier {
    let isEnabled: Bool
    let taken: [String]
    let create: (String) async throws -> Void

    @State private var isNaming = false
    @State private var name = ""
    @State private var isCreating = false
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .disabled(isCreating)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if isCreating {
                        ProgressView()
                    } else {
                        Button("New Folder", systemImage: "folder.badge.plus") {
                            name = ""
                            isNaming = true
                        }
                        .disabled(!isEnabled)
                        .accessibilityIdentifier("newDestinationFolder")
                    }
                }
            }
            .alert("New Folder", isPresented: $isNaming) {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("newDestinationFolderName")
                Button("Cancel", role: .cancel) {}
                Button("Create") { start() }
            }
            .alert("Couldn't Create Folder", isPresented: isPresented($problem)) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
    }

    private func start() {
        let wanted: String
        do {
            wanted = try FileService.validated(name)
        } catch {
            problem = error.localizedDescription
            return
        }
        if let same = taken.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
            problem = "“\(same)” already exists in this folder."
            return
        }
        isCreating = true
        Task {
            do { try await create(wanted) } catch { problem = error.localizedDescription }
            isCreating = false
        }
    }
}
