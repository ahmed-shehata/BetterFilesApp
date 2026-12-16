import QuickLook
import SwiftUI

/// A move or copy waiting for the user to pick a destination.
struct PendingTransfer: Identifiable {
    let id = UUID()
    let urls: [URL]
    let isMove: Bool
}

struct FolderView: View {
    let route: FolderRoute

    @Environment(TransferCenter.self) private var transfers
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

    init(route: FolderRoute) {
        self.route = route
        _model = State(initialValue: FolderModel(url: route.url))
    }

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var isEditing: Bool { editMode.isEditing }

    private var visibleItems: [FileItem] {
        let base = isSearching ? model.searchResults : model.items
        let filtered = showHidden ? base : base.filter { !$0.isHidden }
        return FileSorter.sorted(filtered, by: sortKey, ascending: ascending, foldersFirst: foldersFirst && !isSearching)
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
            .onChange(of: query) { model.search(query, includeHidden: showHidden) }
            .onChange(of: transfers.revision) { refresh() }
            .toolbar { toolbar }
            .environment(\.editMode, $editMode)
            .task {
                model.onReadyToPreview = { previewURL = $0 }
                await model.reload()
            }
            .onDisappear { model.stop() }
            .quickLookPreview($previewURL, in: previewURLs)
            .fullScreenCover(item: $gallery, onDismiss: refresh) { launch in
                MediaGalleryView(items: launch.items, start: launch.start)
            }
            .sheet(item: $infoItem) { InfoView(item: $0) }
            .sheet(item: $pendingTransfer) { pending in
                DestinationPicker(
                    title: "\(pending.isMove ? "Move" : "Copy") \(countLabel(pending.urls.count))",
                    actionTitle: pending.isMove ? "Move Here" : "Copy Here",
                    excluded: Set(pending.urls)
                ) { destination, destinationRoot in
                    transfers.start(pending.isMove ? .move : .copy, sources: pending.urls, to: destination,
                                    sourceRoot: route.root, destinationRoot: destinationRoot)
                    endSelection()
                }
            }
            .alert("Rename", isPresented: isPresented($renameTarget)) {
                TextField("Name", text: $renameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    if let target = renameTarget?.url {
                        let name = renameText
                        perform { _ = try FileService.rename(target, to: name) }
                    }
                }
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
                        perform { try targets.forEach { try RecentlyDeleted.trash($0, root: root) } }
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
        } else if viewMode == .grid, !isEditing {
            grid
        } else {
            list
        }
    }

    private var list: some View {
        List(selection: $selection) {
            if model.isSearching {
                HStack {
                    ProgressView()
                    Text("Searching…").foregroundStyle(.secondary)
                }
            }
            ForEach(visibleItems) { item in
                listRow(item)
                    .tag(item.url)
                    .contextMenu { menu(for: item) }
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = [item.url] }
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
            NavigationLink(value: FolderRoute(url: item.url, title: item.name, root: route.root)) { row }
        } else {
            Button { open(item) } label: { row }
                .foregroundStyle(.primary)
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 20) {
                ForEach(visibleItems) { item in
                    Group {
                        if item.isDirectory {
                            NavigationLink(value: FolderRoute(url: item.url, title: item.name, root: route.root)) {
                                FileGridCell(item: item)
                            }
                        } else {
                            Button { open(item) } label: { FileGridCell(item: item) }
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu { menu(for: item) }
                }
            }
            .padding()
        }
        .refreshable { await model.reload() }
    }

    // MARK: - Menus and toolbar

    @ViewBuilder
    private func menu(for item: FileItem) -> some View {
        if !item.isDirectory {
            Button("Open", systemImage: "eye") { open(item) }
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
            Button("Uncompress", systemImage: "arrow.up.bin") { transfers.uncompress(item.url, root: route.root) }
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
            ForEach(ArchiveFormat.allCases) { format in
                Button(format.title) {
                    transfers.compress(urls, format: format, in: folder, root: route.root)
                    done()
                }
            }
        } label: {
            Label("Compress", systemImage: "archivebox")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isEditing {
            ToolbarItem(placement: .topBarLeading) {
                Button(selection.count == visibleItems.count ? "Deselect All" : "Select All") {
                    selection = selection.count == visibleItems.count ? [] : Set(visibleItems.map(\.url))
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
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        newFolderName = "New Folder"
                        showNewFolder = true
                    }
                    Button("Select", systemImage: "checkmark.circle") {
                        withAnimation { editMode = .active }
                    }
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
            transfers.uncompress(item.url, root: route.root)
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
            if isSearching { model.search(query, includeHidden: showHidden) }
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
