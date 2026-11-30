import SwiftUI

/// Lists groups of likely duplicates; the user picks which copy to keep and trashes the rest.
struct DuplicatesView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var keep: [String: String] = [:]          // group id → item id to keep
    @State private var pending: [MediaItem] = []
    @State private var showConfirm = false

    private func keeper(_ group: DuplicateGroup) -> String { keep[group.id] ?? group.items[0].id }
    private func extras(_ group: DuplicateGroup) -> [MediaItem] { group.items.filter { $0.id != keeper(group) } }
    private var allExtras: [MediaItem] { store.duplicateGroups.flatMap(extras) }
    private var reclaimable: Int64 { allExtras.reduce(0) { $0 + $1.size } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Duplicates").font(.title2.weight(.semibold))
                    Text(store.isScanningDuplicates ? "Looking for copies…"
                         : store.duplicateGroups.isEmpty ? "No duplicates found"
                         : "\(store.duplicateGroups.count) groups · \(ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file)) to reclaim")
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                }
                Spacer()
                if store.isScanningDuplicates { MinimalLoader(size: 16, lineWidth: 1.8) }
                Button("Trash All Extras…") {
                    pending = allExtras
                    showConfirm = true
                }
                .disabled(allExtras.isEmpty || store.isDeleting)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(18)
            Divider()

            if store.duplicateGroups.isEmpty && !store.isScanningDuplicates {
                ContentUnavailableView("No duplicates", systemImage: "checkmark.circle",
                    description: Text("Matches share a size, dimensions and capture time or name."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(store.duplicateGroups) { group in
                            groupCard(group)
                        }
                    }
                    .padding(18)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 520)
        .overlay(alignment: .top) {
            if let message = store.busyMessage {
                BusyBanner(message: message, progress: store.busyProgress)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.fluid, value: store.busyMessage == nil)
        .task { store.scanDuplicates() }
        .confirmationDialog("Move \(pending.count) \(pending.count == 1 ? "item" : "items") to the Trash?",
                            isPresented: $showConfirm,
                            titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) {
                let items = pending
                pending = []
                showConfirm = false
                Task {
                    await store.deletePending(items)
                    store.scanDuplicates()
                }
            }
            Button("Cancel", role: .cancel) {
                pending = []
                showConfirm = false
            }
        } message: {
            Text("The copy marked Keep stays. Trashed files can be restored from the Trash.")
        }
    }

    private func groupCard(_ group: DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(group.items) { item in
                        DuplicateTile(item: item, isKeeper: item.id == keeper(group))
                            .onTapGesture { withAnimation(.fluid) { keep[group.id] = item.id } }
                    }
                }
            }
            HStack {
                Text("Tap a copy to keep it").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Trash \(extras(group).count) Extra\(extras(group).count == 1 ? "" : "s")…") {
                    pending = extras(group)
                    showConfirm = true
                }
                .disabled(store.isDeleting)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }
}

private struct DuplicateTile: View {
    let item: MediaItem
    let isKeeper: Bool
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.quaternary)
                if let image { Image(nsImage: image).resizable().scaledToFill() }
                Text(isKeeper ? "Keep" : "Extra")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(isKeeper ? Color.green : Color.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(6)
            }
            .frame(width: 140, height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.green, lineWidth: isKeeper ? 3 : 0)
            }
            Text(item.name).font(.caption).lineLimit(1)
            Text("\(item.folder.isEmpty ? "Top level" : item.folder) · \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 140)
        .contentShape(Rectangle())
        .task(id: item.id) {
            image = await ThumbnailService.shared.image(for: item, account: store.account(for: item))
        }
    }
}
