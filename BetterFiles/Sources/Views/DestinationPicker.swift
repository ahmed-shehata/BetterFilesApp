import SwiftUI

/// Lets the user browse saved locations and pick a destination folder.
struct DestinationPicker: View {
    let title: String
    let actionTitle: String
    let excluded: Set<URL>
    let onPick: (URL) -> Void

    @Environment(LocationStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !store.locations.isEmpty {
                    Section("Locations") {
                        ForEach(store.locations) { location in
                            if let url = store.url(for: location) {
                                NavigationLink(value: FolderRoute(url: url, title: location.name)) {
                                    Label(location.name, systemImage: StorageKind(url: url).symbol)
                                }
                            }
                        }
                    }
                }
                Section("On This iPhone") {
                    NavigationLink(value: FolderRoute(url: store.appFolder, title: "BetterFiles")) {
                        Label("BetterFiles", systemImage: StorageKind.appFolder.symbol)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: FolderRoute.self) { route in
                DestinationFolderView(route: route, actionTitle: actionTitle, excluded: excluded, onPick: pick)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func pick(_ url: URL) {
        dismiss()
        onPick(url)
    }
}

private struct DestinationFolderView: View {
    let route: FolderRoute
    let actionTitle: String
    let excluded: Set<URL>
    let onPick: (URL) -> Void

    @State private var folders: [FileItem] = []

    var body: some View {
        List(folders) { folder in
            NavigationLink(value: FolderRoute(url: folder.url, title: folder.name)) {
                Label(folder.name, systemImage: "folder.fill")
            }
            .disabled(excluded.contains(folder.url))
        }
        .overlay {
            if folders.isEmpty {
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
            let items = (try? FileService.list(route.url)) ?? []
            folders = items
                .filter { $0.isDirectory && !$0.isHidden }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}
