import SwiftUI
import UniformTypeIdentifiers

struct FolderRoute: Hashable {
    let url: URL
    let title: String
    /// The location this folder belongs to; Recently Deleted lives at its root.
    let root: URL
}

/// What the sidebar can show in the detail column.
enum SidebarItem: Hashable {
    case onMyDevice
    case location(UUID)
    case server(UUID)
    /// A folder on a server.
    case favorite(UUID)
    /// A folder in one of the locations.
    case folderFavorite(UUID)
    case recentlyDeleted
    case activity
    case settings
}

/// The one folder picker every screen shares. Two `.fileImporter`s in the
/// same hierarchy fight over presentation, so there's only this one.
@Observable
final class FolderPicker {
    var isPresented = false
}

/// "On My iPhone" or "On My iPad", as Files calls it.
enum DeviceStorage {
    static let name = "On My \(UIDevice.current.model)"
}

struct RootView: View {
    @Environment(LocationStore.self) private var store
    @Environment(RemoteServerStore.self) private var servers
    @Environment(TransferCenter.self) private var transfers
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var picker = FolderPicker()
    @State private var selection: SidebarItem?
    @State private var path = NavigationPath()
    @State private var renaming: Location?
    @State private var renameText = ""
    @State private var naming: Location?
    @State private var infoItem: FileItem?
    @State private var saving: SharedInbox.Batch?
    @State private var serverForm: ServerForm.Target?
    /// Lists scroll this much further, so their last rows aren't stuck behind the banner.
    @State private var bannerHeight: CGFloat = 0

    var body: some View {
        NavigationSplitView {
            sidebar
                .contentMargins(.bottom, bannerHeight, for: .scrollContent)
        } detail: {
            NavigationStack(path: $path) {
                detailRoot
                    .navigationDestination(for: FolderRoute.self) { route in
                        // Without an id, replacing the path keeps the old folder's files on screen.
                        FolderView(route: route).id(route)
                    }
                    .navigationDestination(for: RemoteRoute.self) { route in
                        RemoteFolderView(route: route).id(route)
                    }
            }
            .id(selection)
            .contentMargins(.bottom, bannerHeight, for: .scrollContent)
        }
        .environment(picker)
        .onChange(of: selection) {
            path = NavigationPath()
        }
        .onChange(of: transfers.revealing) { _, reveal in
            guard let reveal, let place = place(of: reveal) else { return }
            open(place, for: reveal)
        }
        .onAppear {
            // iPad opens with something in the detail column, like Files.
            if sizeClass == .regular, selection == nil { selection = .onMyDevice }
        }
        .task {
            // Reopen every saved location so interrupted transfers can resume.
            let urls = store.locations.map { store.url(for: $0) }
            // Not while one is unavailable, e.g. an unplugged drive: its index is still wanted.
            if !urls.contains(nil) {
                let roots = urls.compactMap { $0 } + [store.appFolder]
                Task.detached(priority: .utility) { SearchIndex.removeAll(except: roots) }
            }
        }
        .fileImporter(isPresented: $picker.isPresented, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): urls.forEach(store.add(pickedURL:))
            case .failure(let error): store.lastError = error.localizedDescription
            }
        }
        // Waits for the folder picker to finish closing before showing.
        .task(id: store.nextToName?.id) {
            guard naming == nil, store.nextToName != nil else { return }
            try? await Task.sleep(for: .milliseconds(600))
            naming = store.nextToName
        }
        .sheet(item: $naming, onDismiss: { naming = nil }) { location in
            NameAppFolderSheet(location: location) { name in
                store.rename(location, to: name)
                naming = nil
            }
        }
        .sheet(item: $infoItem) { InfoView(item: $0) }
        .sheet(item: $saving) { batch in
            DestinationPicker(
                title: batch.files.count == 1 ? "Save “\(batch.files[0].lastPathComponent)”" : "Save \(batch.files.count) Files",
                actionTitle: "Save Here", excluded: [],
                onPick: { folder, root in
                    transfers.save(batch, to: folder, destinationRoot: root, destinationName: store.shownName(of: folder))
                },
                onPickServer: { server, folder in transfers.save(batch, to: server, folder: folder) },
                showsRecents: true,
                onCancel: { transfers.discard(batch) }
            )
            .interactiveDismissDisabled()
        }
        .task(id: transfers.shared) {
            guard let batch = transfers.shared else { return }
            // Files were just shared, so that comes before whatever was left open here.
            if await AlertPresenter.closeSheets() { try? await Task.sleep(for: .milliseconds(600)) }
            if !Task.isCancelled { saving = batch }
        }
        .onOpenURL { transfers.open($0) }
        .sheet(item: $serverForm) { target in
            ServerForm(target: target) { selection = .server($0.id) }
        }
        .alert("Rename Location", isPresented: isPresented($renaming)) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if let renaming { store.rename(renaming, to: renameText) }
            }
        }
        .alert("Couldn't Add Folder", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.lastError ?? "")
        }
        .safeAreaInset(edge: .bottom) {
            TransferBanner { place(of: Reveal($0)) != nil }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannerHeight = $0 }
        }
    }

    // MARK: - Showing a folder

    private func open(_ place: Place, for reveal: Reveal) {
        if selection != nil, transfers.hasOpened(reveal) { return }
        if selection != nil, sizeClass == .compact {
            // An iPhone drops the new folders when the location changes while others are
            // open. Opening the folder on top works, and Back returns to where the user was.
            path.append(place.folder)
            return
        }
        if selection == place.item {
            path = place.path
            return
        }
        transfers.openFolder = nil
        selection = place.item
        guard !place.path.isEmpty else { return }
        Task {
            // The location has to be there first, or the folders inside it are dropped.
            // How long that takes varies, so check that the folder opened.
            for wait in [sizeClass == .compact ? 700 : 300, 1000, 1500, 2500] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard selection == place.item, !transfers.hasOpened(reveal),
                      path.isEmpty || path.count == place.path.count else { return }
                if !path.isEmpty {
                    path = NavigationPath()
                    try? await Task.sleep(for: .milliseconds(100))
                }
                path = place.path
            }
        }
    }

    private struct Place {
        let item: SidebarItem
        /// The folders to open under it, so Back works as usual.
        let path: NavigationPath
        /// Just the folder itself.
        let folder: any Hashable
    }

    private func place(of reveal: Reveal) -> Place? {
        if let id = reveal.serverID {
            guard let server = servers.server(id) else { return nil }
            let start = server.startPath.isEmpty ? servers.homeFolders[id] : server.startPath
            var path = NavigationPath()
            let name = RemotePath.name(reveal.folder)
            let folder = RemoteRoute(server: server, path: reveal.folder, title: name == "/" || name.isEmpty ? server.title : name)
            if let start, let steps = Self.steps(from: start, to: reveal.folder) {
                for step in steps { path.append(RemoteRoute(server: server, path: step, title: RemotePath.name(step))) }
            } else {
                path.append(folder)
            }
            return Place(item: .server(id), path: path, folder: folder)
        }

        let folder = URL(fileURLWithPath: reveal.folder).standardizedFileURL.path
        var roots: [(url: URL, location: Location?)] = [(store.appFolder, nil)]
        roots += store.locations.compactMap { location in store.url(for: location).map { ($0, location) } }
        // Added folders can be inside each other: the closest one wins.
        let matches = roots.compactMap { root in
            Self.steps(from: root.url.standardizedFileURL.path, to: folder).map { (root: root, steps: $0) }
        }
        guard let match = matches.min(by: { $0.steps.count < $1.steps.count }) else { return nil }
        let root = match.root.url
        var path = NavigationPath()
        let placement = match.root.location.map(store.placement(of:)) ?? .appFolder
        if placement == .appFolder { path.append(FolderRoute(url: root, title: store.shownName(of: root), root: root)) }
        var url = root
        for step in match.steps {
            url.appendPathComponent(RemotePath.name(step), isDirectory: true)
            path.append(FolderRoute(url: url, title: url.lastPathComponent, root: root))
        }
        let title = match.steps.isEmpty ? store.shownName(of: root) : url.lastPathComponent
        let last = FolderRoute(url: url, title: title, root: root)
        if placement == .list, let location = match.root.location { return Place(item: .location(location.id), path: path, folder: last) }
        return Place(item: .onMyDevice, path: path, folder: last)
    }

    /// Every folder on the way from `start` (left out) to `end`, or nil if `end` isn't inside it.
    static func steps(from start: String, to end: String) -> [String]? {
        let from = start.split(separator: "/"), to = end.split(separator: "/")
        guard to.starts(with: from) else { return nil }
        return (from.count..<to.count).map { "/" + to[...$0].joined(separator: "/") }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            Section {
                NavigationLink(value: SidebarItem.onMyDevice) {
                    LocationLabel(title: DeviceStorage.name, subtitle: onMyDeviceSubtitle, symbol: StorageKind.onDevice.symbol)
                }
                .accessibilityIdentifier("onMyIPhone")
                .moveDisabled(true)
                .deleteDisabled(true)

                let listed = store.listedLocations
                ForEach(listed) { location in
                    locationRow(location)
                }
                .onDelete { offsets in
                    offsets.map { listed[$0] }.forEach(store.remove)
                }
                .onMove(perform: store.moveListed)

                Button {
                    picker.isPresented = true
                } label: {
                    Label("Add Folder…", systemImage: "plus.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .accessibilityIdentifier("addLocation")
            } header: {
                Text("Locations")
            } footer: {
                Text("Pick any folder in iCloud Drive, \(DeviceStorage.name), or a USB drive. BetterFiles keeps access until you remove it. App folders you add appear inside \(DeviceStorage.name).")
            }

            if !store.favorites.isEmpty || !servers.favorites.isEmpty {
                Section("Favorites") {
                    ForEach(store.favorites) { favorite in
                        let place = store.folder(of: favorite)
                        NavigationLink(value: SidebarItem.folderFavorite(favorite.id)) {
                            LocationLabel(title: place.map { store.shownName(of: $0.folder) } ?? RemotePath.name(favorite.path),
                                          subtitle: place.map { subtitle(of: $0.folder, in: $0.root) } ?? "Unavailable", symbol: "star.fill")
                        }
                        .contextMenu {
                            Button("Remove from Favorites", systemImage: "star.slash", role: .destructive) { removeFavorite(favorite) }
                        }
                    }
                    .onDelete { offsets in
                        offsets.map { store.favorites[$0] }.forEach(removeFavorite)
                    }
                    .onMove { store.favorites.move(fromOffsets: $0, toOffset: $1) }
                    ForEach(servers.favorites) { favorite in
                        NavigationLink(value: SidebarItem.favorite(favorite.id)) {
                            LocationLabel(title: favorite.name, subtitle: servers.server(favorite.serverID)?.title ?? "", symbol: "star.fill")
                        }
                        .contextMenu {
                            Button("Remove from Favorites", systemImage: "star.slash", role: .destructive) { removeFavorite(favorite) }
                        }
                    }
                    .onDelete { offsets in
                        offsets.map { servers.favorites[$0] }.forEach(removeFavorite)
                    }
                    .onMove(perform: servers.moveFavorites)
                }
            }

            Section {
                ForEach(servers.servers) { server in
                    serverRow(server)
                }
                .onDelete { offsets in
                    offsets.map { servers.servers[$0] }.forEach(removeServer)
                }
                .onMove(perform: servers.move)

                Button {
                    serverForm = .add
                } label: {
                    Label("Add Server…", systemImage: "plus.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .accessibilityIdentifier("addServer")
            } header: {
                Text("Servers")
            }

            Section {
                NavigationLink(value: SidebarItem.recentlyDeleted) {
                    LocationLabel(title: "Recently Deleted", subtitle: "Restore or delete forever", symbol: "trash")
                }
                .accessibilityIdentifier("recentlyDeleted")
                NavigationLink(value: SidebarItem.activity) {
                    LocationLabel(title: "Activity", subtitle: "Receipts for copies and moves", symbol: "checkmark.seal")
                }
                .accessibilityIdentifier("activity")
                NavigationLink(value: SidebarItem.settings) {
                    LocationLabel(title: "Settings", subtitle: "Copying between servers, logs", symbol: "gearshape")
                }
                .accessibilityIdentifier("settings")
            }
        }
        .navigationTitle("BetterFiles")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if !store.listedLocations.isEmpty || !servers.servers.isEmpty || !store.favorites.isEmpty { EditButton() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Add", systemImage: "plus") {
                    Button("Add Folder…", systemImage: "folder.badge.plus") { picker.isPresented = true }
                    Button("Add Server…", systemImage: "server.rack") { serverForm = .add }
                }
            }
        }
    }

    private func serverRow(_ server: RemoteServer) -> some View {
        NavigationLink(value: SidebarItem.server(server.id)) {
            LocationLabel(title: server.title, subtitle: server.subtitle, symbol: "server.rack")
        }
        .contextMenu {
            Button("Edit", systemImage: "pencil") { serverForm = .edit(server) }
            Button("Remove", systemImage: "minus.circle", role: .destructive) { removeServer(server) }
        }
    }

    /// Which location a favorite is in.
    private func subtitle(of folder: URL, in root: URL) -> String {
        folder.path == root.path ? StorageKind(url: root).label : store.shownName(of: root)
    }

    private func removeFavorite(_ favorite: FolderFavorite) {
        if selection == .folderFavorite(favorite.id) { selection = nil }
        store.removeFavorite(favorite)
    }

    private func removeFavorite(_ favorite: RemoteFavorite) {
        if selection == .favorite(favorite.id) { selection = nil }
        servers.removeFavorite(favorite)
    }

    private func removeServer(_ server: RemoteServer) {
        if selection == .server(server.id) { selection = nil }
        if case .favorite(let id) = selection, servers.favorites.contains(where: { $0.id == id && $0.serverID == server.id }) { selection = nil }
        servers.remove(server)
    }

    private var onMyDeviceSubtitle: String {
        let apps = store.locations.filter { store.placement(of: $0) == .appFolder }.count + 1
        let folders = apps == 1 ? "1 app folder" : "\(apps) app folders"
        return store.onMyIPhoneRoot == nil ? "\(folders) · add more inside" : "Device storage and \(folders)"
    }

    @ViewBuilder
    private func locationRow(_ location: Location) -> some View {
        if let url = store.url(for: location) {
            let kind = StorageKind(url: url)
            NavigationLink(value: SidebarItem.location(location.id)) {
                LocationLabel(title: location.name, subtitle: kind.label, symbol: kind.symbol)
            }
            .contextMenu {
                Button("Get Info", systemImage: "info.circle") {
                    if var item = FileItem(listingURL: url) {
                        item.name = location.name
                        infoItem = item
                    }
                }
                Button("Rename", systemImage: "pencil") {
                    renameText = location.name
                    renaming = location
                }
                Button("Remove from BetterFiles", systemImage: "minus.circle", role: .destructive) {
                    if selection == .location(location.id) { selection = nil }
                    store.remove(location)
                }
            }
        } else {
            LocationLabel(title: location.name, subtitle: "Unavailable. Remove it and add the folder again.", symbol: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .selectionDisabled()
                .swipeActions {
                    Button("Remove", role: .destructive) { store.remove(location) }
                }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailRoot: some View {
        switch selection {
        case .onMyDevice:
            OnMyIPhoneView()
        case .location(let id):
            if let location = store.locations.first(where: { $0.id == id }), let url = store.url(for: location) {
                FolderView(route: FolderRoute(url: url, title: location.name, root: url))
            } else {
                ContentUnavailableView("Location Unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text("Remove it and add the folder again."))
            }
        case .server(let id):
            if let server = servers.server(id) {
                RemoteFolderView(route: RemoteRoute(server: server, path: server.startPath, title: server.title),
                                 onEdit: { serverForm = .edit(server) })
                    .id(server)
            }
        case .favorite(let id):
            if let favorite = servers.favorites.first(where: { $0.id == id }), let server = servers.server(favorite.serverID) {
                RemoteFolderView(route: RemoteRoute(server: server, path: favorite.path, title: favorite.name),
                                 onEdit: { serverForm = .edit(server) })
                    .id(server)
            } else {
                ContentUnavailableView("No Longer a Favorite", systemImage: "star.slash")
            }
        case .folderFavorite(let id):
            if let favorite = store.favorites.first(where: { $0.id == id }) {
                if let (folder, root) = store.folder(of: favorite) {
                    FolderView(route: FolderRoute(url: folder, title: store.shownName(of: folder), root: root))
                        .id(folder)
                } else {
                    ContentUnavailableView("Folder Unavailable", systemImage: "exclamationmark.triangle",
                                           description: Text("Its location can't be opened right now."))
                }
            } else {
                ContentUnavailableView("No Longer a Favorite", systemImage: "star.slash")
            }
        case .recentlyDeleted:
            RecentlyDeletedView()
        case .activity:
            ActivityView()
        case .settings:
            SettingsView()
        case nil:
            ContentUnavailableView("Pick a Location", systemImage: "sidebar.left",
                                   description: Text("Choose a location in the sidebar."))
        }
    }
}

struct LocationLabel: View {
    let title: String
    let subtitle: String
    let symbol: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Turns an optional into a Bool binding for alerts and dialogs.
func isPresented<T>(_ value: Binding<T?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}
