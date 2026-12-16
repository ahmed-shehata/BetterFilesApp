import SwiftUI

/// "On My iPhone" as Files shows it: the device's own storage with every app
/// folder merged in. iOS only gives BetterFiles the folders the user picks, so
/// app folders have to be added once each.
struct OnMyIPhoneView: View {
    @Environment(LocationStore.self) private var store
    @Environment(TransferCenter.self) private var transfers
    @State private var showPicker = false
    @State private var naming: Location?
    @State private var nameText = ""
    /// Folders the user chose to name later; asked again next launch.
    @State private var skipped: Set<UUID> = []

    var body: some View {
        let appFolders = store.appFolders
        Group {
            if let root = store.onMyIPhoneRoot {
                FolderView(route: FolderRoute(url: root.url, title: "On My iPhone", root: root.url),
                           appFolders: appFolders,
                           onAddAppFolders: { showPicker = true })
            } else {
                appFoldersOnly(appFolders)
            }
        }
        .onAppear(perform: askForNextName)
        .onChange(of: store.locations) { askForNextName() }
        .alert("Which app is this?", isPresented: Binding(
            get: { naming != nil },
            set: { if !$0 { naming = nil; askForNextNameSoon() } }
        )) {
            TextField("App name", text: $nameText)
            Button("Later", role: .cancel) {
                if let naming { skipped.insert(naming.id) }
            }
            Button("Save") {
                if let naming { store.rename(naming, to: nameText) }
            }
        } message: {
            Text(namingMessage)
        }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): urls.forEach(store.add(pickedURL:))
            case .failure(let error): store.lastError = error.localizedDescription
            }
        }
    }

    // MARK: - Naming app folders

    /// iOS names every app's folder "Documents" and doesn't let other apps see
    /// which app it belongs to, so ask the user once per folder.
    private func askForNextName() {
        guard naming == nil, let next = store.unnamedAppFolders.first(where: { !skipped.contains($0.id) }) else { return }
        nameText = ""
        naming = next
    }

    /// Lets the previous alert finish dismissing before showing the next one.
    private func askForNextNameSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            askForNextName()
        }
    }

    private var namingMessage: String {
        var text = "iOS calls every app's folder “Documents”. Name it so you can tell them apart."
        if let naming, let url = store.url(for: naming) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted()
            if !names.isEmpty {
                text += "\n\nIt contains: " + names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : "")
            } else {
                text += "\n\nIt's empty."
            }
        }
        return text
    }

    /// Before the On My iPhone root itself has been added.
    private func appFoldersOnly(_ appFolders: [LocationStore.AppFolder]) -> some View {
        List {
            AppFoldersHint(onAdd: { showPicker = true }, dismissible: false)
                .listRowSeparator(.hidden)
            Section {
                ForEach(appFolders, id: \.item.url) { folder in
                    NavigationLink(value: FolderRoute(url: folder.item.url, title: folder.item.name, root: folder.item.url)) {
                        FileRow(item: folder.item)
                    }
                    .contextMenu {
                        if let location = folder.location {
                            Button("Remove from BetterFiles", systemImage: "minus.circle", role: .destructive) {
                                store.remove(location)
                            }
                        }
                    }
                }
            } footer: {
                Text("Add On My iPhone itself too, to see its other folders here. In the picker, go to Browse and pick On My iPhone.")
            }
        }
        .listStyle(.plain)
        .navigationTitle("On My iPhone")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The small tip explaining that app folders have to be added by hand.
struct AppFoldersHint: View {
    let onAdd: () -> Void
    var dismissible = true
    @AppStorage("hint.appFolders.hidden") private var hidden = false

    var body: some View {
        if !hidden || !dismissible {
            HStack(spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(.tint)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Missing an app's folder?")
                        .font(.subheadline.weight(.semibold))
                    Text("iOS only shows the ones you add.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Add") { onAdd() }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityIdentifier("addAppFolders")
                if dismissible {
                    Button {
                        withAnimation { hidden = true }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide tip")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}
