import QuickLook
import SwiftUI

/// A compress waiting for the user to set a password.
struct PendingCompress: Identifiable {
    let id = UUID()
    let urls: [URL]
    let folder: URL
    let format: ArchiveFormat
    let done: () -> Void
}

/// A move or copy waiting for the user to pick a destination.
struct PendingTransfer: Identifiable {
    let id = UUID()
    let urls: [URL]
    let isMove: Bool
}

struct FolderView: View {
    let route: FolderRoute
    /// On My iPhone: app folders merged into the listing, like Files does.
    var appFolders: [LocationStore.AppFolder] = []
    /// On My iPhone: shows the "add app folders" tip and menu item.
    var onAddAppFolders: (() -> Void)?

    @Environment(TransferCenter.self) private var transfers
    @Environment(LocationStore.self) private var store
    @State private var model: FolderModel

    @AppStorage("sortKey") private var sortKey: SortKey = .name
    @AppStorage("sortAscending") private var ascending = true
    @AppStorage("foldersFirst") private var foldersFirst = true
    @AppStorage("showHidden") private var showHidden = false
    @AppStorage("viewMode") private var viewMode: ViewMode = .list

    @State private var query = ""
    @State private var selection = Set<URL>()
    @State private var editMode: EditMode = .inactive
    @State private var previewURL: URL?
    @State private var gallery: GalleryLaunch?
    @State private var infoItem: FileItem?
    @State private var renameTarget: FileItem?
    @State private var renameText = ""
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var pendingTransfer: PendingTransfer?
    @State private var deleteTargets: [URL]?
    @State private var errorMessage: String?
    @State private var renamingAppFolder: Location?
    @State private var pendingCompress: PendingCompress?
    @State private var pendingExtract: URL?
    @State private var passwordText = ""
    @State private var passwordRepeat = ""

    init(route: FolderRoute, appFolders: [LocationStore.AppFolder] = [], onAddAppFolders: (() -> Void)? = nil) {
        self.route = route
        self.appFolders = appFolders
        self.onAddAppFolders = onAddAppFolders
        _model = State(initialValue: FolderModel(url: route.url))
    }

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var isEditing: Bool { editMode.isEditing }

    private var visibleItems: [FileItem] {
        var base = isSearching ? model.searchResults : model.items
        if !isSearching {
            let present = Set(base.map(\.url))
            base += appFolders.map(\.item).filter { !present.contains($0.url) }
        }
        let filtered = showHidden ? base : base.filter { !$0.isHidden }
        return FileSorter.sorted(filtered, by: sortKey, ascending: ascending, foldersFirst: foldersFirst && !isSearching)
    }

    /// What "Show" is pointing out in this folder.
    private var revealed: [URL] {
        guard let reveal = transfers.revealing, reveal.isIn(route.url) else { return [] }
        return visibleItems.filter { reveal.names.contains($0.name) }.map(\.url)
    }

    /// Documents swipe through each other in Quick Look; photos and videos use the gallery.
    private var previewURLs: [URL] {
        visibleItems.filter { !$0.isDirectory && !$0.isMedia && $0.isAvailableLocally }.map(\.url)
    }

    var body: some View {
        content
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search \(route.title) and subfolders")
            .onChange(of: query) { model.search(query, in: route.root, includeHidden: showHidden) }
            .onChange(of: transfers.revision) { refresh() }
            .toolbar { toolbar }
            .environment(\.editMode, $editMode)
            .task {
                model.onReadyToPreview = { previewURL = $0 }
                await model.reload()
                // Carries on after coming back from a result.
                if isSearching { model.search(query, in: route.root, includeHidden: showHidden) }
            }
            .onAppear { transfers.openFolder = (route.url.path, nil) }
            .onDisappear { model.stop() }
            .quickLookPreview($previewURL, in: previewURLs)
            .fullScreenCover(item: $gallery, onDismiss: refresh) { launch in
                MediaGalleryView(items: launch.items, start: launch.start)
            }
            .sheet(item: $infoItem) { InfoView(item: $0) }
            .sheet(item: $pendingTransfer, onDismiss: refresh) { pending in
                DestinationPicker(
                    title: "\(pending.isMove ? "Move" : "Copy") \(countLabel(pending.urls.count))",
                    actionTitle: pending.isMove ? "Move Here" : "Copy Here",
                    excluded: Set(pending.urls),
                    onPick: { destination, destinationRoot in
                        transfers.start(pending.isMove ? .move : .copy, sources: pending.urls, to: destination,
                                        sourceRoot: route.root, destinationRoot: destinationRoot,
                                        destinationName: store.shownName(of: destination))
                        endSelection()
                    },
                    onPickServer: { server, folder in
                        transfers.upload(pending.urls, sourceRoot: route.root, to: server, folder: folder, isMove: pending.isMove)
                        endSelection()
                    }
                )
            }
            .alert("Rename", isPresented: isPresented($renameTarget)) {
                TextField("Name", text: $renameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    if let target = renameTarget?.url {
                        let name = renameText
                        let store = store
                        perform {
                            let renamed = try FileService.rename(target, to: name)
                            Task { @MainActor in store.folderMoved(target, to: renamed) }
                        }
                    }
                }
            }
            .alert("Rename in BetterFiles", isPresented: isPresented($renamingAppFolder)) {
                TextField("Name", text: $renameText)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let renamingAppFolder { store.rename(renamingAppFolder, to: renameText) }
                }
            } message: {
                Text("Only changes how this app's folder is shown here.")
            }
            .alert("Set a Password", isPresented: isPresented($pendingCompress)) {
                SecureField("Password", text: $passwordText)
                SecureField("Repeat Password", text: $passwordRepeat)
                Button("Cancel", role: .cancel) {}
                Button("Compress") {
                    guard let pending = pendingCompress else { return }
                    if passwordText.isEmpty {
                        errorMessage = "Enter a password to protect the archive."
                    } else if passwordText != passwordRepeat {
                        errorMessage = "The passwords don't match, so nothing was compressed."
                    } else {
                        transfers.compress(pending.urls, format: pending.format, in: pending.folder,
                                           root: route.root, password: passwordText)
                        pending.done()
                    }
                    passwordText = ""
                    passwordRepeat = ""
                }
            } message: {
                Text(pendingCompress?.format == .sevenZip
                     ? "Contents and file names are encrypted with AES-256. A forgotten password can't be recovered."
                     : "Contents are encrypted with AES-256; file names stay visible. A forgotten password can't be recovered.")
            }
            .alert("Password Needed", isPresented: isPresented($pendingExtract)) {
                SecureField("Password", text: $passwordText)
                Button("Cancel", role: .cancel) { passwordText = "" }
                Button("Uncompress") {
                    if let url = pendingExtract {
                        transfers.uncompress(url, root: route.root, password: passwordText)
                    }
                    passwordText = ""
                }
            } message: {
                Text("“\(pendingExtract?.lastPathComponent ?? "")” is password-protected.")
            }
            .alert("New Folder", isPresented: $showNewFolder) {
                TextField("Name", text: $newFolderName)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    let name = newFolderName
                    let folder = route.url
                    perform { _ = try FileService.createFolder(named: name, in: folder) }
                }
            }
            .confirmationDialog(
                "Delete \(countLabel(deleteTargets?.count ?? 0))?",
                isPresented: isPresented($deleteTargets),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let targets = deleteTargets {
                        let root = route.root
                        let store = store
                        perform {
                            for target in targets {
                                try RecentlyDeleted.trash(target, root: root)
                                Task { @MainActor in store.foldersDeleted([target]) }
                            }
                        }
                        endSelection()
                    }
                }
            } message: {
                Text("Items go to Recently Deleted in BetterFiles and stay there until you restore them or delete them forever.")
            }
            .alert("Something Went Wrong", isPresented: isPresented($errorMessage)) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let error = model.loadError {
            ContentUnavailableView("Can't Open Folder", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if !model.hasLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visibleItems.isEmpty, !model.isSearching {
            if isSearching {
                ContentUnavailableView.search(text: query)
            } else {
                ContentUnavailableView("Empty Folder", systemImage: "folder", description: Text("Nothing here yet."))
            }
        } else {
            let revealed = revealed
            Group {
                if viewMode == .grid, !isEditing { grid(Set(revealed)) } else { list(Set(revealed)) }
            }
            .modifier(RevealItems(urls: revealed))
        }
    }

    private func list(_ revealed: Set<URL>) -> some View {
        List(selection: $selection) {
            if let progress = model.searchProgress { SearchStatus(progress: progress).selectionDisabled() }
            if let onAddAppFolders, !isSearching, !isEditing {
                AppFoldersHint(onAdd: onAddAppFolders)
                    .listRowSeparator(.hidden)
                    .selectionDisabled()
            }
            ForEach(visibleItems) { item in
                listRow(item)
                    .tag(item.url)
                    .selectionDisabled(isEditing && item.isAppFolder)
                    .listRowBackground(revealed.contains(item.url) ? Color.accentColor.opacity(0.18) : nil)
                    .contextMenu { menu(for: item) }
                    .swipeActions(edge: .trailing) {
                        if item.isAppFolder {
                            if let location = appFolders.first(where: { $0.item.url == item.url })?.location {
                                Button("Remove", systemImage: "minus.circle", role: .destructive) { store.remove(location) }
                            }
                        } else {
                            Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = [item.url] }
                        }
                        Button("Info", systemImage: "info.circle") { infoItem = item }
                            .tint(.gray)
                    }
            }
            if !visibleItems.isEmpty {
                Text(countLabel(visibleItems.count))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .selectionDisabled()
            }
        }
        .listStyle(.plain)
        .refreshable { await model.reload() }
    }

    @ViewBuilder
    private func listRow(_ item: FileItem) -> some View {
        let row = FileRow(item: item, searchRoot: isSearching ? route.url : nil)
        if isEditing {
            row
        } else if item.isDirectory {
            NavigationLink(value: route(for: item)) { row }
        } else {
            Button { open(item) } label: { row }
                .foregroundStyle(.primary)
        }
    }

    private func grid(_ revealed: Set<URL>) -> some View {
        ScrollView {
            if let progress = model.searchProgress { SearchStatus(progress: progress).padding([.horizontal, .top]) }
            if let onAddAppFolders, !isSearching {
                AppFoldersHint(onAdd: onAddAppFolders)
                    .padding([.horizontal, .top])
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 20) {
                ForEach(visibleItems) { item in
                    Group {
                        if item.isDirectory {
                            NavigationLink(value: route(for: item)) {
                                FileGridCell(item: item)
                            }
                        } else {
                            Button { open(item) } label: { FileGridCell(item: item) }
                        }
                    }
                    .buttonStyle(.plain)
                    .background(revealed.contains(item.url) ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 12))
                    .contextMenu { menu(for: item) }
                }
            }
            .padding()
        }
        .refreshable { await model.reload() }
    }

    // MARK: - Menus and toolbar

    /// Folders inside an app folder belong to that app's location.
    private func route(for item: FileItem) -> FolderRoute {
        FolderRoute(url: item.url, title: item.name, root: item.isAppFolder ? item.url : route.root)
    }

    @ViewBuilder
    private func menu(for item: FileItem) -> some View {
        if item.isAppFolder {
            appFolderMenu(for: item)
        } else {
            itemMenu(for: item)
        }
    }

    /// An app's own folder can't be moved, renamed or deleted, only shown or hidden.
    @ViewBuilder
    private func appFolderMenu(for item: FileItem) -> some View {
        Button("Get Info", systemImage: "info.circle") { infoItem = item }
        FavoriteButton(folder: item.url, root: item.url)
        if let location = appFolders.first(where: { $0.item.url == item.url })?.location {
            Button("Rename in BetterFiles", systemImage: "pencil") {
                renameText = item.name
                renamingAppFolder = location
            }
            Divider()
            Button("Remove from BetterFiles", systemImage: "minus.circle", role: .destructive) {
                store.remove(location)
            }
        }
    }

    @ViewBuilder
    private func itemMenu(for item: FileItem) -> some View {
        if !item.isDirectory {
            Button("Open", systemImage: "eye") { open(item) }
        } else if !item.isPackage {
            FavoriteButton(folder: item.url, root: route.root)
        }
        Button("Get Info", systemImage: "info.circle") { infoItem = item }
        Button("Rename", systemImage: "pencil") {
            renameText = item.name
            renameTarget = item
        }
        Button("Duplicate", systemImage: "plus.square.on.square") {
            transfers.start(.duplicate, sources: [item.url], to: item.url.deletingLastPathComponent(),
                            sourceRoot: route.root, destinationRoot: route.root)
        }
        Button("Move…", systemImage: "folder") { pendingTransfer = PendingTransfer(urls: [item.url], isMove: true) }
        Button("Copy To…", systemImage: "doc.on.doc") { pendingTransfer = PendingTransfer(urls: [item.url], isMove: false) }
        compressMenu([item.url], in: item.url.deletingLastPathComponent())
        if !item.isDirectory, ArchiveFormat(url: item.url) != nil {
            Button("Uncompress", systemImage: "arrow.up.bin") { requestUncompress(item.url) }
        }
        if item.isAvailableLocally {
            ShareLink(item: item.url) { Label("Share", systemImage: "square.and.arrow.up") }
        }
        if item.cloud == .notDownloaded {
            Button("Download", systemImage: "icloud.and.arrow.down") { download(item, thenPreview: false) }
        }
        if item.cloud == .downloaded {
            Button("Remove Download", systemImage: "icloud.slash") {
                let target = item.url
                perform { try FileService.removeDownload(target) }
            }
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = [item.url] }
    }

    /// "Compress" with a choice of format. The archive goes into `folder`.
    private func compressMenu(_ urls: [URL], in folder: URL, then done: @escaping () -> Void = {}) -> some View {
        Menu {
            ForEach(ArchiveFormat.creatable) { format in
                Button(format.title) {
                    transfers.compress(urls, format: format, in: folder, root: route.root)
                    done()
                }
            }
            Divider()
            ForEach(ArchiveFormat.creatable) { format in
                Button("\(format.title) with Password…", systemImage: "lock") {
                    passwordText = ""
                    passwordRepeat = ""
                    pendingCompress = PendingCompress(urls: urls, folder: folder, format: format, done: done)
                }
            }
        } label: {
            Label("Compress", systemImage: "archivebox")
        }
    }

    /// Asks for a password first if the archive needs one.
    private func requestUncompress(_ url: URL) {
        let root = route.root
        Task {
            let needsPassword = await Task.detached { ArchiveInspector.needsPassword(url) }.value
            if needsPassword {
                passwordText = ""
                pendingExtract = url
            } else {
                transfers.uncompress(url, root: root)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isEditing {
            ToolbarItem(placement: .topBarLeading) {
                let selectable = visibleItems.filter { !$0.isAppFolder }.map(\.url)
                Button(selection.count == selectable.count ? "Deselect All" : "Select All") {
                    selection = selection.count == selectable.count ? [] : Set(selectable)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { endSelection() }.bold()
            }
            ToolbarItemGroup(placement: .bottomBar) {
                let selected = Array(selection)
                ShareLink(items: selected) { Label("Share", systemImage: "square.and.arrow.up") }
                    .disabled(selected.isEmpty)
                Spacer()
                Button("Move", systemImage: "folder") { pendingTransfer = PendingTransfer(urls: selected, isMove: true) }
                    .disabled(selected.isEmpty)
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") { pendingTransfer = PendingTransfer(urls: selected, isMove: false) }
                    .disabled(selected.isEmpty)
                Spacer()
                compressMenu(selected.sorted { $0.lastPathComponent < $1.lastPathComponent }, in: route.url) { endSelection() }
                    .disabled(selected.isEmpty)
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = selected }
                    .disabled(selected.isEmpty)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("View", selection: $viewMode) {
                        Label("List", systemImage: "list.bullet").tag(ViewMode.list)
                        Label("Grid", systemImage: "square.grid.2x2").tag(ViewMode.grid)
                    }
                    .pickerStyle(.inline)
                    Picker("Sort By", selection: $sortKey) {
                        ForEach(SortKey.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Toggle("Ascending", systemImage: "arrow.up", isOn: $ascending)
                    Toggle("Folders First", systemImage: "folder", isOn: $foldersFirst)
                    Toggle("Show Hidden Files", systemImage: "eye", isOn: $showHidden)
                    Divider()
                    if let onAddAppFolders {
                        Button("Add App Folders…", systemImage: "folder.badge.gearshape") { onAddAppFolders() }
                    }
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        newFolderName = "New Folder"
                        showNewFolder = true
                    }
                    Button("Select", systemImage: "checkmark.circle") {
                        withAnimation { editMode = .active }
                    }
                    Divider()
                    // On My iPhone is always at the top of the list already.
                    if onAddAppFolders == nil { FavoriteButton(folder: route.url, root: route.root) }
                    Button("Get Info", systemImage: "info.circle") {
                        if var current = FileItem(listingURL: route.url) {
                            current.name = route.title
                            infoItem = current
                        }
                    }
                    .accessibilityIdentifier("folderInfo")
                } label: {
                    Label("Options", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("folderOptions")
            }
        }
    }

    // MARK: - Actions

    private func open(_ item: FileItem) {
        if !item.isDirectory, ArchiveFormat(url: item.url) != nil {
            // Like Files: tapping an archive extracts it next to itself.
            requestUncompress(item.url)
        } else if item.isMedia {
            // Every photo and video in this folder (or search), in on-screen order.
            gallery = GalleryLaunch(items: visibleItems.filter(\.isMedia), start: item.url)
        } else if item.isAvailableLocally {
            previewURL = item.url
        } else {
            download(item, thenPreview: true)
        }
    }

    private func download(_ item: FileItem, thenPreview: Bool) {
        Task {
            do {
                try await model.download(item, thenPreview: thenPreview)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Runs a file operation off the main thread, then refreshes.
    private func perform(_ action: @escaping @Sendable () throws -> Void) {
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try action() }.value
            } catch {
                errorMessage = error.localizedDescription
            }
            refresh()
        }
    }

    private func refresh() {
        Task {
            await model.reload()
            if isSearching { model.search(query, in: route.root, includeHidden: showHidden, rescan: true) }
        }
    }

    private func endSelection() {
        selection = []
        withAnimation { editMode = .inactive }
    }

    private func countLabel(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }
}

/// Adds a folder to Favorites, or takes it out.
struct FavoriteButton: View {
    let folder: URL
    let root: URL
    @Environment(LocationStore.self) private var store

    var body: some View {
        let isFavorite = store.favorite(folder) != nil
        Button(isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: isFavorite ? "star.slash" : "star") {
            store.toggleFavorite(folder, root: root)
        }
    }
}

/// Shows that a search is still going, and how far it got.
private struct SearchStatus: View {
    let progress: FolderSearch.Update

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
            VStack(alignment: .leading, spacing: 2) {
                Text(progress.isWaitingForCloud ? "Checking folders that are only in iCloud…"
                     : progress.startedFromSaved ? "Checking for changes…" : "Searching…")
                if progress.foldersChecked > 0 {
                    Text("\(progress.foldersChecked.formatted()) \(progress.foldersChecked == 1 ? "folder" : "folders") checked")
                        .font(.caption.monospacedDigit())
                }
            }
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}
