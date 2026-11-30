import SwiftUI

/// "Add to Album ▸" submenu used by the grid, viewer and menu bar.
struct AddToAlbumMenu: View {
    let items: [MediaItem]
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Menu {
            ForEach(store.userAlbums) { album in
                Button(album.name) { store.add(items, to: album) }
            }
            if !store.userAlbums.isEmpty { Divider() }
            Button("New Album…") { store.promptNewAlbum(adding: items) }
        } label: {
            Label("Add to Album", systemImage: "rectangle.stack.badge.plus")
        }
    }
}

/// Share / Export entries shared by menus.
struct ShareExportButtons: View {
    let items: [MediaItem]
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Button { Task { await ShareExport.share(items, store: store) } } label: {
            Label("Share…", systemImage: "square.and.arrow.up")
        }
        Button { Task { await ShareExport.export(items, store: store) } } label: {
            Label(items.count > 1 ? "Export \(items.count) Items…" : "Export…", systemImage: "square.and.arrow.down.on.square")
        }
    }
}
