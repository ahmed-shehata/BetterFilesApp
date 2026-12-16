import SwiftUI
import UniformTypeIdentifiers

struct FolderRoute: Hashable {
    let url: URL
    let title: String
}

struct RootView: View {
    @Environment(LocationStore.self) private var store
    @State private var showFolderPicker = false
    @State private var renaming: Location?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.locations) { location in
                        locationRow(location)
                    }
                    .onDelete { offsets in
                        offsets.map { store.locations[$0] }.forEach(store.remove)
                    }
                    .onMove(perform: store.move)

                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("Add Folder…", systemImage: "plus.circle.fill")
                    }
                    .accessibilityIdentifier("addLocation")
                } header: {
                    Text("Locations")
                } footer: {
                    Text("Pick any folder in iCloud Drive, On My iPhone, a USB drive or a server. BetterFiles keeps access until you remove it.")
                }

                Section("On This iPhone") {
                    NavigationLink(value: FolderRoute(url: store.appFolder, title: "BetterFiles")) {
                        LocationLabel(title: "BetterFiles", subtitle: "This app's own folder", symbol: StorageKind.appFolder.symbol)
                    }
                    .accessibilityIdentifier("appFolder")
                }
            }
            .navigationTitle("BetterFiles")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.locations.isEmpty { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add Folder", systemImage: "plus") { showFolderPicker = true }
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderView(route: route)
            }
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): urls.forEach(store.add(pickedURL:))
                case .failure(let error): store.lastError = error.localizedDescription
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
    }

    @ViewBuilder
    private func locationRow(_ location: Location) -> some View {
        if let url = store.url(for: location) {
            let kind = StorageKind(url: url)
            NavigationLink(value: FolderRoute(url: url, title: location.name)) {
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
