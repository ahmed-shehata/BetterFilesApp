import SwiftUI
import UniformTypeIdentifiers

struct FolderRoute: Hashable {
    let url: URL
    let title: String
    /// The location this folder belongs to; Recently Deleted lives at its root.
    let root: URL
}

/// The merged On My iPhone view.
struct OnMyIPhoneRoute: Hashable {}

struct RootView: View {
    @Environment(LocationStore.self) private var store
    @Environment(TransferCenter.self) private var transfers
    @State private var showFolderPicker = false
    @State private var renaming: Location?
    @State private var renameText = ""
    @State private var naming: Location?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink(value: OnMyIPhoneRoute()) {
                        LocationLabel(title: "On My iPhone", subtitle: onMyIPhoneSubtitle, symbol: StorageKind.onDevice.symbol)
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
                        showFolderPicker = true
                    } label: {
                        Label("Add Folder…", systemImage: "plus.circle.fill")
                    }
                    .accessibilityIdentifier("addLocation")
                } header: {
                    Text("Locations")
                } footer: {
                    Text("Pick any folder in iCloud Drive, On My iPhone, a USB drive or a server. BetterFiles keeps access until you remove it. App folders you add appear inside On My iPhone.")
                }

                Section {
                    NavigationLink {
                        RecentlyDeletedView()
                    } label: {
                        LocationLabel(title: "Recently Deleted", subtitle: "Restore or delete forever", symbol: "trash")
                    }
                    .accessibilityIdentifier("recentlyDeleted")
                    NavigationLink {
                        ActivityView()
                    } label: {
                        LocationLabel(title: "Activity", subtitle: "Verified copy and move receipts", symbol: "checkmark.seal")
                    }
                    .accessibilityIdentifier("activity")
                }
            }
            .navigationTitle("BetterFiles")
            .task {
                // Reopen every saved location so interrupted transfers can resume.
                store.locations.forEach { _ = store.url(for: $0) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.listedLocations.isEmpty { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add Folder", systemImage: "plus") { showFolderPicker = true }
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderView(route: route)
            }
            .navigationDestination(for: OnMyIPhoneRoute.self) { _ in
                OnMyIPhoneView()
            }
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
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
        }
        .safeAreaInset(edge: .bottom) {
            TransferBanner()
        }
    }

    private var onMyIPhoneSubtitle: String {
        let apps = store.locations.filter { store.placement(of: $0) == .appFolder }.count + 1
        let folders = apps == 1 ? "1 app folder" : "\(apps) app folders"
        return store.onMyIPhoneRoot == nil ? "\(folders) · add more inside" : "Device storage and \(folders)"
    }

    @ViewBuilder
    private func locationRow(_ location: Location) -> some View {
        if let url = store.url(for: location) {
            let kind = StorageKind(url: url)
            NavigationLink(value: FolderRoute(url: url, title: location.name, root: url)) {
                LocationLabel(title: location.name, subtitle: kind.label, symbol: kind.symbol)
            }
            .contextMenu {
                Button("Rename", systemImage: "pencil") {
                    renameText = location.name
                    renaming = location
                }
                Button("Remove from BetterFiles", systemImage: "minus.circle", role: .destructive) {
                    store.remove(location)
                }
            }
        } else {
            LocationLabel(title: location.name, subtitle: "Unavailable. Remove it and add the folder again.", symbol: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .swipeActions {
                    Button("Remove", role: .destructive) { store.remove(location) }
                }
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
