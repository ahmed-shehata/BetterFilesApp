import QuickLook
import SwiftUI

/// A pending move or copy of one or more items.
struct Transfer: Identifiable {
    let id = UUID()
    let urls: [URL]
    let isMove: Bool
}

struct FolderView: View {
    let route: FolderRoute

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
    @State private var infoItem: FileItem?
    @State private var renameTarget: FileItem?
    @State private var renameText = ""
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var transfer: Transfer?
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

    private var previewURLs: [URL] {
        visibleItems.filter { !$0.isDirectory && $0.isAvailableLocally }.map(\.url)
    }

    var body: some View {
        content
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search \(route.title) and subfolders")
            .onChange(of: query) { model.search(query, includeHidden: showHidden) }
            .toolbar { toolbar }
            .environment(\.editMode, $editMode)
            .task {
                model.onReadyToPreview = { previewURL = $0 }
                model.reload()
            }
            .onDisappear { model.stop() }
            .quickLookPreview($previewURL, in: previewURLs)
            .sheet(item: $infoItem) { InfoView(item: $0) }
            .sheet(item: $transfer) { transfer in
                DestinationPicker(
                    title: "\(transfer.isMove ? "Move" : "Copy") \(countLabel(transfer.urls.count))",
                    actionTitle: transfer.isMove ? "Move Here" : "Copy Here",
                    excluded: Set(transfer.urls)
                ) { destination in
                    perform {
                        if transfer.isMove {
                            try FileService.move(transfer.urls, to: destination)
                        } else {
                            try FileService.copy(transfer.urls, to: destination)
                        }
                    }
                    endSelection()
                }
            }
            .alert("Rename", isPresented: isPresented($renameTarget)) {
                TextField("Name", text: $renameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    if let target = renameTarget {
                        perform { _ = try FileService.rename(target.url, to: renameText) }
                    }
                }
            }
            .alert("New Folder", isPresented: $showNewFolder) {
                TextField("Name", text: $newFolderName)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    perform { _ = try FileService.createFolder(named: newFolderName, in: route.url) }
                }
            }
            .confirmationDialog(
                "Delete \(countLabel(deleteTargets?.count ?? 0))?",
                isPresented: isPresented($deleteTargets),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let targets = deleteTargets {
                        perform { try FileService.delete(targets) }
                        endSelection()
                    }
                }
            } message: {
                Text("Where the location supports it, items go to Recently Deleted. Otherwise they are deleted permanently.")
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
        } else if model.hasLoaded, visibleItems.isEmpty, !model.isSearching {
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
        .refreshable { model.reload() }
    }

    @ViewBuilder
    private func listRow(_ item: FileItem) -> some View {
        let row = FileRow(item: item, searchRoot: isSearching ? route.url : nil)
        if isEditing {
            row
        } else if item.isDirectory {
            NavigationLink(value: FolderRoute(url: item.url, title: item.name)) { row }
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
                            NavigationLink(value: FolderRoute(url: item.url, title: item.name)) { FileGridCell(item: item) }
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
        .refreshable { model.reload() }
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
            perform { _ = try FileService.duplicate(item.url) }
        }
        Button("Move…", systemImage: "folder") { transfer = Transfer(urls: [item.url], isMove: true) }
        Button("Copy To…", systemImage: "doc.on.doc") { transfer = Transfer(urls: [item.url], isMove: false) }
        if item.isAvailableLocally {
            ShareLink(item: item.url) { Label("Share", systemImage: "square.and.arrow.up") }
        }
        if item.cloud == .notDownloaded {
            Button("Download", systemImage: "icloud.and.arrow.down") {
                perform { try model.download(item, thenPreview: false) }
            }
        }
        if item.cloud == .downloaded {
            Button("Remove Download", systemImage: "icloud.slash") {
                perform { try FileService.removeDownload(item.url) }
            }
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = [item.url] }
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
                Button("Move", systemImage: "folder") { transfer = Transfer(urls: selected, isMove: true) }
                    .disabled(selected.isEmpty)
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") { transfer = Transfer(urls: selected, isMove: false) }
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
        if item.isAvailableLocally {
            previewURL = item.url
        } else {
            perform { try model.download(item, thenPreview: true) }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            errorMessage = error.localizedDescription
        }
        model.reload()
        if isSearching { model.search(query, includeHidden: showHidden) }
    }

    private func endSelection() {
        selection = []
        withAnimation { editMode = .inactive }
    }

    private func countLabel(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }
}
