import SwiftUI

/// A folder on a saved server. An empty path means wherever the server starts.
struct RemoteRoute: Hashable {
    let server: RemoteServer
    let path: String
    let title: String
}

/// Adds or edits a saved server, and checks it works before saving.
struct ServerForm: View {
    enum Target: Identifiable {
        case add
        case edit(RemoteServer)
        var id: String {
            if case .edit(let server) = self { return server.id.uuidString }
            return "add"
        }
    }

    let target: Target
    let onSaved: (RemoteServer) -> Void

    @Environment(RemoteServerStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var kind = RemoteServer.Kind.ftp
    @State private var name = ""
    @State private var address = ""
    @State private var port = "21"
    @State private var user = ""
    @State private var password = ""
    @State private var startPath = ""
    @State private var isChecking = false
    @State private var problem: String?
    @State private var canSaveAnyway = false
    @State private var check: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: $kind) {
                        ForEach(RemoteServer.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("serverKind")
                } footer: {
                    Text(kind == .smb ? "SMB is what Macs, Windows PCs and most NAS boxes use to share folders."
                                      : "FTP is common on consoles, routers and older servers.")
                }
                Section {
                    field("Address", text: $address, prompt: kind == .smb ? "192.168.1.20 or nas.local" : "192.168.1.20 or ftp.example.com",
                          id: "serverAddress")
                        .keyboardType(.URL)
                    field("Port", text: $port, prompt: String(kind.defaultPort), id: "serverPort")
                        .keyboardType(.numberPad)
                    field("Name", text: $name, prompt: "Optional", id: "serverName", isPlainText: true)
                } footer: {
                    Text("For a device on Tailscale, use its Tailscale name or 100.x address and keep Tailscale connected here.")
                }
                Section {
                    field("User", text: $user, prompt: "Guest", id: "serverUser")
                    LabeledContent("Password") {
                        SecureField("Password", text: $password, prompt: Text("Optional"))
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("serverPassword")
                    }
                } footer: {
                    Text("Leave both empty to connect as a guest. The password is kept in the Keychain on this device.")
                }
                Section {
                    field("Start Folder", text: $startPath, prompt: kind == .smb ? "Optional, e.g. /Media" : "Optional, e.g. /games", id: "serverPath")
                } footer: {
                    Text(kind == .smb ? "Starts with the shared folder's name. Leave it empty to see every folder the server shares."
                                      : "FTP isn't encrypted: anyone on the same network could see the password and files. Best kept to your own network.")
                }
                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("serverProblem")
                        if canSaveAnyway {
                            Button("Save Anyway") { save() }
                        }
                    }
                }
            }
            .disabled(isChecking)
            .navigationTitle(isEditing ? "Edit Server" : "Add Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        check?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isChecking {
                        ProgressView()
                    } else {
                        Button(isEditing ? "Save" : "Connect") { connect() }
                            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                            .accessibilityIdentifier("connectServer")
                    }
                }
            }
        }
        .interactiveDismissDisabled(isChecking)
        .onAppear(perform: fill)
        .onChange(of: kind) { old, new in
            if port.isEmpty || port == String(old.defaultPort) { port = String(new.defaultPort) }
        }
    }

    private var isEditing: Bool {
        if case .edit = target { return true }
        return false
    }

    private func field(_ title: String, text: Binding<String>, prompt: String, id: String, isPlainText: Bool = false) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(isPlainText ? .words : .never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(id)
        }
    }

    private func fill() {
        guard case .edit(let server) = target, address.isEmpty else { return }
        kind = server.kind
        name = server.name
        address = server.host
        port = String(server.port)
        user = server.user
        password = RemoteServerStore.Passwords.get(server.id)
        startPath = server.startPath
    }

    /// The form as a server, or nil with `problem` set.
    private func entered() -> RemoteServer? {
        guard let parsed = RemoteServer.parse(address) else {
            problem = "That address doesn't look right. Use something like 192.168.1.20 or \(kind == .smb ? "nas.local" : "ftp.example.com")."
            return nil
        }
        // A pasted link can carry the other details too.
        if let value = parsed.kind, value != kind {
            kind = value
            if parsed.port == nil { port = String(value.defaultPort) }
        }
        if let value = parsed.port { port = String(value) }
        if let value = parsed.user { user = value }
        if let value = parsed.password { password = value }
        if let value = parsed.path { startPath = value }
        address = parsed.host
        guard let number = UInt16(port.trimmingCharacters(in: .whitespaces)), number > 0 else {
            problem = "The port must be a number from 1 to 65535. Most \(kind.title) servers use \(kind.defaultPort)."
            return nil
        }
        var server = RemoteServer(kind: kind, name: name.trimmingCharacters(in: .whitespaces), host: parsed.host, port: number,
                               user: user.trimmingCharacters(in: .whitespaces),
                               startPath: startPath.trimmingCharacters(in: .whitespaces))
        if !server.startPath.isEmpty, !server.startPath.hasPrefix("/") { server.startPath = "/" + server.startPath }
        while server.startPath.count > 1, server.startPath.hasSuffix("/") { server.startPath.removeLast() }
        if case .edit(let old) = target { server.id = old.id }
        return server
    }

    private func connect() {
        problem = nil
        canSaveAnyway = false
        guard let server = entered() else { return }
        isChecking = true
        let client = server.client(password: password)
        let session = RemoteSession(client)
        check = Task {
            do {
                try await withTaskCancellationHandler {
                    try await session.run { client in
                        _ = try client.list(server.startPath.isEmpty ? client.homePath : server.startPath)
                    }
                } onCancel: {
                    session.close()
                }
                session.close()
                if !Task.isCancelled { save() }
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                canSaveAnyway = true
            }
            isChecking = false
        }
    }

    private func save() {
        guard let server = entered() else { return }
        do {
            try store.save(server, password: password)
            dismiss()
            onSaved(server)
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Browses a folder on a server.
struct RemoteFolderView: View {
    let route: RemoteRoute
    var onEdit: (() -> Void)?

    @Environment(RemoteServerStore.self) private var servers
    @Environment(LocationStore.self) private var locations
    @Environment(TransferCenter.self) private var transfers
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("remote.sortKey") private var sortKey = SortKey.name
    @AppStorage("remote.sortAscending") private var ascending = true
    @AppStorage("remote.showHidden") private var showHidden = false

    /// The folder's real path, once the server has told us where it starts.
    @State private var path: String?
    @State private var items: [FileItem]?
    @State private var loadError: String?
    /// The connection dropped while this folder was open.
    @State private var dropped: String?
    @State private var isWorking = false
    @State private var query = ""
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<URL>()
    @State private var pendingCopy: PendingCopy?
    @State private var isPickingUploads = false
    @State private var sharing: TemporaryDownload?
    @State private var previewing: FileItem?
    /// Chosen in the preview, done once it has closed.
    @State private var afterPreview: (() -> Void)?
    @State private var renameTarget: FileItem?
    @State private var isNamingFolder = false
    @State private var nameText = ""
    @State private var deleteTargets: [FileItem]?
    @State private var errorMessage: String?

    private struct PendingCopy: Identifiable {
        let id = UUID()
        let items: [FileItem]
        var isMove = false
    }

    private var shown: [FileItem] {
        let visible = (items ?? []).filter {
            (showHidden || !$0.isHidden) && (query.isEmpty || $0.name.localizedStandardContains(query))
        }
        return FileSorter.sorted(visible, by: sortKey, ascending: ascending, foldersFirst: true)
    }

    /// What "Show" is pointing out in this folder.
    private var revealed: [URL] {
        guard let reveal = transfers.revealing, reveal.serverID == route.server.id, reveal.folder == path else { return [] }
        return shown.filter { reveal.names.contains($0.name) }.map(\.url)
    }

    private var isListOfShares: Bool { route.server.isListOfShares(path ?? route.path) }

    private var chosen: [FileItem] { shown.filter { selection.contains($0.url) } }

    var body: some View {
        list
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Filter this folder")
            .environment(\.editMode, $editMode)
            .toolbar { toolbar }
            .task(id: transfers.revision) { await load() }
            .task(id: scenePhase) { await watchConnection() }
            .sheet(item: $pendingCopy) { pending in
                let paths = pending.items.map(remotePath)
                DestinationPicker(title: "\(pending.isMove ? "Move" : "Copy") \(countLabel(paths.count))",
                                  actionTitle: pending.isMove ? "Move Here" : "Copy Here", excluded: [],
                                  onPick: { folder, root in
                                      transfers.download(paths, from: route.server, to: folder, destinationRoot: root,
                                                         destinationName: locations.shownName(of: folder), isMove: pending.isMove)
                                      endSelection()
                                  },
                                  onPickServer: { server, folder in
                                      transfers.relay(paths, from: route.server, to: server, folder: folder, isMove: pending.isMove)
                                      endSelection()
                                  },
                                  isRemoteBlocked: { server, folder in
                                      server.id == route.server.id
                                          && (paths.contains { RemotePath.isSame(folder, orInside: $0) }
                                              || pending.isMove && RemotePath.isSame(folder, as: path ?? "/"))
                                  })
            }
            .sheet(isPresented: $isPickingUploads) {
                UploadPicker { urls, root in
                    if let path { transfers.upload(urls, sourceRoot: root, to: route.server, folder: path) }
                }
            }
            .sheet(item: $sharing) { RemoteShareView(share: $0) }
            .sheet(item: $previewing, onDismiss: {
                afterPreview?()
                afterPreview = nil
            }) { item in
                RemotePreviewView(item: item, path: remotePath(item), server: route.server,
                                  onShare: { afterPreview = { share([item]) } },
                                  onCopy: { afterPreview = { pendingCopy = PendingCopy(items: [item]) } })
            }
            .alert("Rename", isPresented: isPresented($renameTarget)) {
                nameField
                Button("Cancel", role: .cancel) {}
                Button("Rename") { rename() }
            }
            .alert("New Folder", isPresented: $isNamingFolder) {
                nameField
                Button("Cancel", role: .cancel) {}
                Button("Create") { createFolder() }
            }
            .alert("Delete \(countLabel(deleteTargets?.count ?? 0))?", isPresented: isPresented($deleteTargets), presenting: deleteTargets) { targets in
                Button("Delete", role: .destructive) { delete(targets) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This deletes from the server right away and can't be undone.")
            }
            .alert("Something Went Wrong", isPresented: isPresented($errorMessage)) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
    }

    private var nameField: some View {
        TextField("Name", text: $nameText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private var list: some View {
        let revealed = revealed
        return List(selection: $selection) {
            if dropped != nil {
                HStack {
                    Label("Disconnected", systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
                    Spacer()
                    Button("Reconnect") { Task { await load() } }
                }
                .selectionDisabled()
            }
            ForEach(shown) { item in
                row(item).tag(item.url)
                    .listRowBackground(revealed.contains(item.url) ? Color.accentColor.opacity(0.18) : nil)
            }
        }
        .modifier(RevealItems(urls: revealed))
        .onAppear { transfers.openFolder = (path ?? route.path, route.server.id) }
        .onChange(of: path) { transfers.openFolder = (path ?? route.path, route.server.id) }
        .listStyle(.plain)
        .refreshable { await load() }
        .overlay {
            if let loadError, items == nil {
                ContentUnavailableView {
                    Label("Couldn't Connect", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Try Again") { Task { await load() } }.buttonStyle(.borderedProminent)
                    if let onEdit { Button("Edit Server", action: onEdit) }
                }
            } else if items == nil {
                ProgressView("Connecting to \(route.server.title)…")
            } else if shown.isEmpty, !query.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if shown.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            } else if isWorking {
                ProgressView().controlSize(.large)
            }
        }
    }

    @ViewBuilder
    private func row(_ item: FileItem) -> some View {
        Group {
            if item.isDirectory {
                NavigationLink(value: RemoteRoute(server: route.server, path: remotePath(item), title: item.name)) {
                    RemoteRow(item: item)
                }
            } else if editMode.isEditing {
                RemoteRow(item: item)
            } else {
                Button { previewing = item } label: { RemoteRow(item: item) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows a preview")
            }
        }
        .contextMenu {
            if item.isDirectory {
                favoriteButton(remotePath(item))
            } else {
                Button("Preview", systemImage: "eye") { previewing = item }
                Button("Share…", systemImage: "square.and.arrow.up") { share([item]) }
            }
            Button("Copy To…", systemImage: "doc.on.doc") { pendingCopy = PendingCopy(items: [item]) }
            if !isListOfShares {
                Button("Move…", systemImage: "folder") { pendingCopy = PendingCopy(items: [item], isMove: true) }
                Button("Rename", systemImage: "pencil") {
                    nameText = item.name
                    renameTarget = item
                }
                Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = [item] }
            }
        }
        .swipeActions {
            if !isListOfShares {
                Button("Delete", systemImage: "trash") { deleteTargets = [item] }.tint(.red)
            }
            Button("Copy", systemImage: "doc.on.doc") { pendingCopy = PendingCopy(items: [item]) }.tint(.blue)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if editMode.isEditing {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { endSelection() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Select All") { selection = Set(shown.map(\.url)) }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Move", systemImage: "folder") { pendingCopy = PendingCopy(items: chosen, isMove: true) }
                    .disabled(chosen.isEmpty || isListOfShares)
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") { pendingCopy = PendingCopy(items: chosen) }
                    .disabled(chosen.isEmpty)
                Spacer()
                // Most apps can't receive folders.
                Button("Share", systemImage: "square.and.arrow.up") { share(chosen) }
                    .disabled(chosen.isEmpty || chosen.contains(where: \.isDirectory))
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { deleteTargets = chosen }
                    .disabled(chosen.isEmpty || isListOfShares)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Upload", systemImage: "arrow.up.doc") { isPickingUploads = true }
                    .disabled(items == nil || isListOfShares)
                    .accessibilityIdentifier("uploadFiles")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Select", systemImage: "checkmark.circle") { editMode = .active }
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        nameText = ""
                        isNamingFolder = true
                    }
                    .disabled(isListOfShares)
                    if let path { favoriteButton(path) }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                    Divider()
                    Picker("Sort By", selection: $sortKey) {
                        ForEach(SortKey.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Ascending", isOn: $ascending)
                    Toggle("Show Hidden Files", isOn: $showHidden)
                    if let onEdit {
                        Divider()
                        Button("Edit Server", systemImage: "pencil", action: onEdit)
                    }
                }
                .disabled(items == nil)
                .accessibilityIdentifier("remoteMenu")
            }
        }
    }

    private func favoriteButton(_ path: String) -> some View {
        let isFavorite = servers.favorite(path, on: route.server) != nil
        return Button(isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: isFavorite ? "star.slash" : "star") {
            servers.toggleFavorite(path, on: route.server)
        }
    }

    // MARK: - Work

    private func share(_ items: [FileItem]) {
        sharing = TemporaryDownload(paths: items.map(remotePath), server: route.server)
        endSelection()
    }

    private func remotePath(_ item: FileItem) -> String { RemotePath.join(path ?? "/", item.name) }

    private func countLabel(_ count: Int) -> String { count == 1 ? "1 item" : "\(count) items" }

    private func endSelection() {
        editMode = .inactive
        selection = []
    }

    private func load() async {
        loadError = nil
        let wanted = route.path
        do {
            let (folder, entries) = try await servers.session(for: route.server).run { client in
                let folder = wanted.isEmpty ? client.homePath : wanted
                return (folder, try client.list(folder))
            }
            path = folder
            if wanted.isEmpty { servers.homeFolders[route.server.id] = folder }
            items = entries.map { FileItem(remote: $0, in: folder) }
            dropped = nil
            await fillInSizes()
        } catch {
            guard !Task.isCancelled else { return }
            handle(error)
        }
    }

    /// In small batches, so opening something else doesn't have to wait.
    private func fillInSizes() async {
        guard let folder = path else { return }
        var names = (items ?? []).filter { !$0.isDirectory && $0.size == nil }.prefix(400).map(\.name)
        while !names.isEmpty, !Task.isCancelled {
            let batch = Array(names.prefix(20))
            names.removeFirst(batch.count)
            guard let sizes = try? await servers.session(for: route.server).run({ try $0.sizes(of: batch, in: folder) }) else { return }
            items = items?.map { item in
                var item = item
                if item.size == nil { item.size = sizes[item.name] }
                return item
            }
        }
    }

    /// Checks the connection now and then while this folder is on screen, so a
    /// drop shows up before the next tap. Also keeps the server from hanging up.
    private func watchConnection() async {
        // Straight after coming back the old connection is probably dead: check first.
        var isFirst = true
        while scenePhase == .active, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(isFirst ? 2 : 20))
            isFirst = false
            guard !Task.isCancelled else { return }
            guard items != nil, dropped == nil, !isWorking else { continue }
            do {
                try await servers.session(for: route.server).run { _ in }
            } catch {
                guard !Task.isCancelled else { return }
                handle(error)
            }
        }
    }

    private func handle(_ error: Error) {
        let isLoss = (error as? RemoteError)?.isConnectionLoss == true
        // Connections always drop while the app is off screen. It's checked
        // again, and reconnected, when the app comes back.
        if isLoss, items != nil, UIApplication.shared.applicationState != .active { return }
        if items == nil {
            loadError = error.localizedDescription
        } else if isLoss {
            dropped = error.localizedDescription
            transfers.serverDropped(route.server, reason: error.localizedDescription)
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private func perform(_ body: @escaping @Sendable (RemoteClient) throws -> Void) {
        isWorking = true
        Task {
            do {
                try await servers.session(for: route.server).run(body)
                await load()
            } catch {
                handle(error)
                // Part of it may have worked, so show what's really there.
                if (error as? RemoteError)?.isConnectionLoss != true { await load() }
            }
            isWorking = false
        }
    }

    /// The typed name, or nil (with a message) if it can't be used.
    private func validName() -> String? {
        do {
            let name = try FileService.validated(nameText)
            if (items ?? []).contains(where: { $0.name == name }) {
                errorMessage = "“\(name)” already exists in this folder."
                return nil
            }
            return name
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func rename() {
        guard let item = renameTarget, nameText != item.name, let name = validName() else { return }
        let old = remotePath(item)
        let new = RemotePath.join(path ?? "/", name)
        let server = route.server
        let store = servers
        perform {
            try $0.rename(old, to: new)
            Task { @MainActor in store.folderRenamed(old, to: new, on: server) }
        }
    }

    private func createFolder() {
        guard let name = validName() else { return }
        let target = RemotePath.join(path ?? "/", name)
        perform { try $0.makeFolder(target) }
    }

    private func delete(_ targets: [FileItem]) {
        let folder = path ?? "/"
        let paths = targets.map(remotePath)
        endSelection()
        let server = route.server
        let store = servers
        perform { client in
            // Ask again what each one is: a link must be removed, not emptied.
            let entries = try client.list(folder, findLinks: true)
            for path in paths {
                guard let entry = entries.first(where: { $0.name == RemotePath.name(path) }) else { continue }
                try client.deleteTree(path, entry: entry)
                Task { @MainActor in store.foldersDeleted([path], on: server) }
            }
        }
    }
}

private struct RemoteRow: View {
    let item: FileItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.symbol)
                .font(.title2)
                .foregroundStyle(item.tint)
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(2).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var detail: String {
        var parts: [String] = []
        if !item.isDirectory, let size = item.sizeLabel { parts.append(size) }
        if item.modified != nil { parts.append(Format.relative(item.modified)) }
        return parts.isEmpty ? item.kindDescription : parts.joined(separator: " · ")
    }
}

/// Picks a folder on a server to copy into.
struct RemoteDestinationView: View {
    let route: RemoteRoute
    let actionTitle: String
    let isBlocked: (String) -> Bool
    /// Opens a folder that was just made.
    let onCreate: (RemoteRoute) -> Void
    let onPick: (String) -> Void

    @Environment(RemoteServerStore.self) private var servers
    @State private var path: String?
    @State private var folders: [String] = []
    @State private var problem: String?

    var body: some View {
        List(folders, id: \.self) { name in
            NavigationLink(value: RemoteRoute(server: route.server, path: RemotePath.join(path ?? "/", name), title: name)) {
                Label(name, systemImage: "folder.fill")
            }
        }
        .overlay {
            if let problem {
                ContentUnavailableView {
                    Label("Couldn't Connect", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else if path == nil {
                ProgressView("Connecting to \(route.server.title)…")
            } else if folders.isEmpty {
                ContentUnavailableView("No Subfolders", systemImage: "folder")
            }
        }
        .navigationTitle(route.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button(actionTitle) { if let path { onPick(path) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(path == nil || route.server.isListOfShares(path ?? "/") || isBlocked(path ?? "/"))
            }
        }
        .newFolderButton(isEnabled: path != nil && !route.server.isListOfShares(path ?? "/"), taken: folders) { name in
            let target = RemotePath.join(path ?? "/", name)
            try await servers.session(for: route.server).run { try $0.makeFolder(target) }
            onCreate(RemoteRoute(server: route.server, path: target, title: name))
        }
        .task { await load() }
    }

    private func load() async {
        problem = nil
        let wanted = route.path
        do {
            let (folder, names) = try await servers.session(for: route.server).run { client in
                let folder = wanted.isEmpty ? client.homePath : wanted
                return (folder, try client.list(folder).filter { $0.isDirectory && !$0.name.hasPrefix(".") }.map(\.name))
            }
            if wanted.isEmpty { servers.homeFolders[route.server.id] = folder }
            folders = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            path = folder
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}

/// Picks files and folders from the saved locations to send to a server.
struct UploadPicker: View {
    let onPick: ([URL], URL) -> Void

    @Environment(LocationStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.locations) { location in
                    if let url = store.url(for: location) {
                        NavigationLink(value: FolderRoute(url: url, title: location.name, root: url)) {
                            Label(location.name, systemImage: StorageKind(url: url).symbol)
                        }
                    }
                }
                NavigationLink(value: FolderRoute(url: store.appFolder, title: "BetterFiles", root: store.appFolder)) {
                    Label("BetterFiles", systemImage: StorageKind.appFolder.symbol)
                }
            }
            .navigationTitle("Upload")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: FolderRoute.self) { route in
                UploadFolderView(route: route) { urls in
                    dismiss()
                    onPick(urls, route.root)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

private struct UploadFolderView: View {
    let route: FolderRoute
    let onPick: ([URL]) -> Void

    @State private var items: [FileItem]?
    @State private var chosen = Set<URL>()

    var body: some View {
        List(items ?? []) { item in
            HStack {
                Button { toggle(item.url) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: chosen.contains(item.url) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen.contains(item.url) ? Color.accentColor : .secondary)
                            .font(.title3)
                        RemoteRow(item: item)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen.contains(item.url) ? .isSelected : [])
                if item.isDirectory {
                    NavigationLink(value: FolderRoute(url: item.url, title: item.name, root: route.root)) { EmptyView() }
                        .frame(width: 44)
                        .accessibilityLabel("Open \(item.name)")
                }
            }
        }
        .overlay {
            if items == nil {
                ProgressView()
            } else if items?.isEmpty == true {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            }
        }
        .navigationTitle(route.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button(chosen.isEmpty ? "Upload" : "Upload \(chosen.count)") {
                    onPick((items ?? []).map(\.url).filter(chosen.contains))
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen.isEmpty)
                .accessibilityIdentifier("confirmUpload")
            }
        }
        .task {
            let folder = route.url
            let found = await Task.detached(priority: .userInitiated) { (try? FileService.list(folder)) ?? [] }.value
            items = FileSorter.sorted(found.filter { !$0.isHidden }, by: .name, ascending: true, foldersFirst: true)
        }
    }

    private func toggle(_ url: URL) {
        if chosen.remove(url) == nil { chosen.insert(url) }
    }
}
