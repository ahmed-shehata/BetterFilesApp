import SwiftUI

/// Lets the user browse saved locations and pick a destination folder.
/// Calls `onPick` with the folder and the root of its location.
struct DestinationPicker: View {
    let title: String
    let actionTitle: String
    let excluded: Set<URL>
    let onPick: (URL, URL) -> Void

    @Environment(LocationStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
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
                Section("On This iPhone") {
                    NavigationLink(value: FolderRoute(url: store.appFolder, title: "BetterFiles", root: store.appFolder)) {
                        Label("BetterFiles", systemImage: StorageKind.appFolder.symbol)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: FolderRoute.self) { route in
                DestinationFolderView(route: route, actionTitle: actionTitle, excluded: excluded) { url in
                    dismiss()
                    onPick(url, route.root)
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
