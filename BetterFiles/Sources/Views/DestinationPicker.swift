import SwiftUI

/// Lets the user browse saved locations and pick a destination folder.
/// Calls `onPick` with the folder and the root of its location.
struct DestinationPicker: View {
    let title: String
    let actionTitle: String
    let excluded: Set<URL>
    let onPick: (URL, URL) -> Void
    /// Also offer saved servers, for copies.
    var onPickServer: ((RemoteServer, String) -> Void)?
    /// Show the last places used, which save with one tap.
    var showsRecents = false
    var onCancel: () -> Void = {}

    @Environment(LocationStore.self) private var store
    @Environment(RemoteServerStore.self) private var servers
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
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
                if onPickServer != nil, !servers.servers.isEmpty {
                    if !servers.favorites.isEmpty {
                        Section("Favorites") {
                            ForEach(servers.favorites) { favorite in
                                if let server = servers.server(favorite.serverID) {
                                    NavigationLink(value: RemoteRoute(server: server, path: favorite.path, title: favorite.name)) {
                                        Label("\(favorite.name) on \(server.title)", systemImage: "star.fill")
                                    }
                                }
                            }
                        }
                    }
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
                DestinationFolderView(route: route, actionTitle: actionTitle, excluded: excluded) { url in
                    pick(url, route.root)
                }
            }
            .navigationDestination(for: RemoteRoute.self) { route in
                RemoteDestinationView(route: route, actionTitle: actionTitle) { path in
                    pick(route.server, path)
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
