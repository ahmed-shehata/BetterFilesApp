import SwiftUI

struct RecentlyDeletedView: View {
    private struct Group: Identifiable {
        let id: URL
        let name: String
        let root: URL
        var entries: [(entry: TrashEntry, item: URL)]
    }

    @Environment(LocationStore.self) private var store
    @State private var groups: [Group]?
    @State private var confirmDelete: (TrashEntry, URL)?
    @State private var confirmEmpty = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            ForEach(groups ?? []) { group in
                Section(group.name) {
                    ForEach(group.entries, id: \.entry.id) { entry, item in
                        row(entry, item: item)
                            .swipeActions(edge: .leading) {
                                Button("Restore", systemImage: "arrow.uturn.backward") { restore(entry, root: group.root) }
                                    .tint(.blue)
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Delete Forever", systemImage: "trash", role: .destructive) {
                                    confirmDelete = (entry, group.root)
                                }
                            }
                            .contextMenu {
                                Button("Restore", systemImage: "arrow.uturn.backward") { restore(entry, root: group.root) }
                                Button("Delete Forever", systemImage: "trash", role: .destructive) {
                                    confirmDelete = (entry, group.root)
                                }
                            }
                    }
                }
            }
        }
        .overlay {
            if groups == nil {
                ProgressView()
            } else if groups?.isEmpty == true {
                ContentUnavailableView("Nothing Deleted", systemImage: "trash",
                                       description: Text("Deleted items stay here until you restore them or delete them forever."))
            }
        }
        .navigationTitle("Recently Deleted")
        .toolbar {
            if groups?.isEmpty == false {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Empty", role: .destructive) { confirmEmpty = true }
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("Delete forever?", isPresented: Binding(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Forever", role: .destructive) {
                if let (entry, root) = confirmDelete {
                    run { try RecentlyDeleted.deleteForever(entry, root: root) }
                }
            }
        } message: {
            Text("This can't be undone.")
        }
        .confirmationDialog("Empty Recently Deleted?", isPresented: $confirmEmpty, titleVisibility: .visible) {
            Button("Delete \(totalCount) Items Forever", role: .destructive) {
                let all = (groups ?? []).flatMap { group in group.entries.map { ($0.entry, group.root) } }
                run { try all.forEach { try RecentlyDeleted.deleteForever($0.0, root: $0.1) } }
            }
        } message: {
            Text("This can't be undone.")
        }
        .alert("Something Went Wrong", isPresented: isPresented($errorMessage)) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var totalCount: Int { (groups ?? []).reduce(0) { $0 + $1.entries.count } }

    private func row(_ entry: TrashEntry, item: URL) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                .font(.title3)
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).lineLimit(1).truncationMode(.middle)
                Text("From \(entry.originalFolder.isEmpty ? "top level" : entry.originalFolder) · \(entry.deletedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
    }

    private func load() async {
        var roots: [(String, URL)] = store.locations.compactMap { location in
            store.url(for: location).map { (location.name, $0) }
        }
        roots.append(("BetterFiles (On This iPhone)", store.appFolder))
        let snapshot = roots
        groups = await Task.detached(priority: .userInitiated) {
            snapshot.compactMap { name, root in
                let entries = RecentlyDeleted.entries(in: root)
                return entries.isEmpty ? nil : Group(id: root, name: name, root: root, entries: entries)
            }
        }.value
    }

    private func restore(_ entry: TrashEntry, root: URL) {
        run { try RecentlyDeleted.restore(entry, root: root) }
    }

    private func run(_ action: @escaping @Sendable () throws -> Void) {
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try action() }.value
            } catch {
                errorMessage = error.localizedDescription
            }
            await load()
        }
    }
}
