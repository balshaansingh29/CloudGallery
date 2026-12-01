import SwiftUI

/// Lists groups of duplicates / similar media; lets the user pick which copy to keep,
/// switch between Exact Match / Similar / Same Moment modes, tune similarity & auto-keep rules, and trash extras.
struct DuplicatesView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var keep: [String: String] = [:]          // group id → manual item id to keep
    @State private var pending: [MediaItem] = []
    @State private var showConfirm = false
    @State private var compareContext: CompareContext?
    @State private var accent = SystemAccent.shared

    private struct CompareContext: Identifiable {
        let id = UUID()
        let group: DuplicateGroup
        let rightItem: MediaItem
    }

    private func keeper(_ group: DuplicateGroup) -> String { keep[group.id] ?? group.items[0].id }
    private func extras(_ group: DuplicateGroup) -> [MediaItem] { group.items.filter { $0.id != keeper(group) } }
    private var allExtras: [MediaItem] { store.duplicateGroups.flatMap(extras) }
    private var reclaimable: Int64 { allExtras.reduce(0) { $0 + $1.size } }

    var body: some View {
        @Bindable var store = store

        ZStack {
            VStack(spacing: 0) {
                header
                Divider()
                optionsBar(store: store)
                Divider()

                if store.duplicateGroups.isEmpty && !store.isScanningDuplicates {
                    emptyView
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
            .blur(radius: compareContext != nil ? 2 : 0)

            if let ctx = compareContext {
                let leftItem = ctx.group.items.first(where: { $0.id == keeper(ctx.group) }) ?? ctx.group.items[0]
                DuplicateCompareOverlay(
                    group: ctx.group,
                    leftItem: leftItem,
                    rightItem: ctx.rightItem,
                    onKeepLeft: {
                        withAnimation(.fluid) {
                            keep[ctx.group.id] = leftItem.id
                            compareContext = nil
                        }
                    },
                    onKeepRight: {
                        withAnimation(.fluid) {
                            keep[ctx.group.id] = ctx.rightItem.id
                            compareContext = nil
                        }
                    },
                    onClose: {
                        withAnimation(.easeOut(duration: 0.16)) { compareContext = nil }
                    }
                )
                .environment(store)
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(20)
            }
        }
        .frame(minWidth: 780, minHeight: 580)
        .overlay(alignment: .top) {
            if let message = store.busyMessage {
                BusyBanner(message: message, progress: store.busyProgress)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.fluid, value: store.busyMessage == nil)
        .task { store.scanDuplicates() }
        .onChange(of: store.duplicateOptions.mode) {
            keep.removeAll()
            compareContext = nil
            store.scanDuplicates()
        }
        .onChange(of: store.duplicateOptions.similarity) {
            keep.removeAll()
            compareContext = nil
            if store.duplicateOptions.mode == .all || store.duplicateOptions.mode == .similar {
                store.scanDuplicates()
            }
        }
        .onChange(of: store.duplicateOptions.mediaFilter) {
            keep.removeAll()
            compareContext = nil
            store.scanDuplicates()
        }
        .onChange(of: store.duplicateOptions.crossFolderOnly) {
            keep.removeAll()
            compareContext = nil
            store.scanDuplicates()
        }
        .confirmationDialog(
            "Move \(pending.count) \(pending.count == 1 ? "item" : "items") to the Trash?",
            isPresented: $showConfirm,
            titleVisibility: .visible
        ) {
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

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Duplicates")
                    .font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    if store.isScanningDuplicates {
                        Text(store.duplicateProgress ?? "Scanning for duplicates…")
                    } else if store.duplicateGroups.isEmpty {
                        Text("No \(store.duplicateOptions.mode.title.lowercased()) found")
                    } else {
                        Text("\(store.duplicateGroups.count) groups · \(ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file)) to reclaim")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
            }

            Spacer()

            if store.isScanningDuplicates {
                MinimalLoader(size: 16, lineWidth: 1.8)
            }

            Button("Trash All Extras…") {
                pending = allExtras
                showConfirm = true
            }
            .disabled(allExtras.isEmpty || store.isDeleting)

            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func optionsBar(store: LibraryStore) -> some View {
        @Bindable var store = store
        return HStack(spacing: 10) {
            Picker("Mode", selection: $store.duplicateOptions.mode) {
                ForEach(DuplicateMatchMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 380)
            .help(store.duplicateOptions.mode.subtitle)

            if store.duplicateOptions.mode == .all || store.duplicateOptions.mode == .similar {
                Menu {
                    ForEach(DuplicateSimilarityLevel.allCases) { level in
                        Button {
                            store.duplicateOptions.similarity = level
                        } label: {
                            HStack {
                                Text(level.title)
                                if store.duplicateOptions.similarity == level {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("Match: \(store.duplicateOptions.similarity.shortTitle)", systemImage: "slider.horizontal.3")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .help("Adjust how closely similar photos must match")
            }

            Spacer()

            Menu {
                ForEach(DuplicateKeepRule.allCases) { rule in
                    Button {
                        keep.removeAll()
                        store.applyDuplicateKeepRule(rule)
                    } label: {
                        HStack {
                            Text(rule.title)
                            if store.duplicateOptions.keepRule == rule {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Keep: \(store.duplicateOptions.keepRule.title)", systemImage: "checkmark.shield")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .help("Choose which copy is automatically marked Keep")

            Menu {
                Section("Media Type") {
                    ForEach(DuplicateMediaFilter.allCases) { filter in
                        Button {
                            store.duplicateOptions.mediaFilter = filter
                        } label: {
                            HStack {
                                Text(filter.title)
                                if store.duplicateOptions.mediaFilter == filter {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Toggle("Cross-Folder Only", isOn: $store.duplicateOptions.crossFolderOnly)
            } label: {
                Label("Filter", systemImage: store.duplicateOptions.crossFolderOnly || store.duplicateOptions.mediaFilter != .all
                      ? "line.3.horizontal.decrease.circle.fill"
                      : "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .help("Filter by media type or cross-folder copies")

            Button {
                keep.removeAll()
                store.scanDuplicates()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Rescan duplicates")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var emptyView: some View {
        ContentUnavailableView {
            Label("No \(store.duplicateOptions.mode.title) Found", systemImage: "checkmark.circle")
        } description: {
            Text(store.duplicateOptions.mode.subtitle)
        } actions: {
            if store.duplicateOptions.mode == .exact {
                Button("Try Visually Similar Photos") {
                    store.duplicateOptions.mode = .similar
                }
                .prominentGlassButton()
            } else if store.duplicateOptions.mode == .similar && store.duplicateOptions.similarity != .broad {
                Button("Widen Similarity to Broad") {
                    store.duplicateOptions.similarity = .broad
                }
                .prominentGlassButton()
            } else if store.duplicateOptions.crossFolderOnly {
                Button("Include Same-Folder Copies") {
                    store.duplicateOptions.crossFolderOnly = false
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func groupCard(_ group: DuplicateGroup) -> some View {
        let badgeColor: Color = {
            switch group.kind {
            case .exactByte, .exactMetadata: .green
            case .similarVisual: accent.color
            case .sameMoment: .orange
            case .similarName: .purple
            }
        }()
        let badgeTitle: String = {
            if group.kind == .similarVisual, let sim = group.similarity {
                return "\(Int((sim * 100).rounded()))% Similar"
            }
            return group.kind.badge
        }()
        let keeperID = keeper(group)
        let extraItems = extras(group)
        let groupReclaim = extraItems.reduce(Int64(0)) { $0 + $1.size }
        let compareTarget = extraItems.first ?? group.items.last

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(badgeTitle)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(badgeColor)

                Text(group.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                Text("Reclaim \(ByteCountFormatter.string(fromByteCount: groupReclaim, countStyle: .file))")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(group.items) { item in
                        DuplicateTile(
                            item: item,
                            isKeeper: item.id == keeperID,
                            canCompare: item.id != keeperID,
                            onCompare: {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    compareContext = CompareContext(group: group, rightItem: item)
                                }
                            }
                        )
                        .onTapGesture {
                            withAnimation(.fluid) { keep[group.id] = item.id }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Text("Click a copy to mark Keep")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()

                if let target = compareTarget, target.id != keeperID {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            compareContext = CompareContext(group: group, rightItem: target)
                        }
                    } label: {
                        Label("Compare", systemImage: "arrow.left.and.right.square")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("Not Duplicates") {
                    store.dismissDuplicateGroup(group)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Trash \(extraItems.count) Extra\(extraItems.count == 1 ? "" : "s")…", role: .destructive) {
                    pending = extraItems
                    showConfirm = true
                }
                .disabled(store.isDeleting)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }
}

private struct DuplicateTile: View {
    let item: MediaItem
    let isKeeper: Bool
    let canCompare: Bool
    let onCompare: () -> Void

    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?
    @State private var hovering = false

    private var metaLine: String {
        let sizeStr = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
        if let w = item.width, let h = item.height, w > 0, h > 0 {
            return "\(w)×\(h) · \(sizeStr)"
        }
        return sizeStr
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                }
                VStack {
                    HStack {
                        Text(isKeeper ? "Keep" : "Extra")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(isKeeper ? Color.green : Color.black.opacity(0.62), in: Capsule())
                            .foregroundStyle(.white)
                        Spacer()
                        if hovering && canCompare {
                            Button(action: onCompare) {
                                Image(systemName: "arrow.left.and.right")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(.black.opacity(0.65), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Compare side-by-side with Keep copy")
                        }
                    }
                    Spacer()
                }
                .padding(6)
            }
            .frame(width: 148, height: 148)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.green, lineWidth: isKeeper ? 3 : 0)
            }
            .onHover { hovering = $0 }

            Text(item.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Text(metaLine)
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(item.folder.isEmpty ? "Top level" : item.folder)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(width: 148)
        .contentShape(Rectangle())
        .task(id: item.id) {
            image = await ThumbnailService.shared.image(for: item, account: store.account(for: item))
        }
    }
}

private struct DuplicateCompareOverlay: View {
    let group: DuplicateGroup
    let leftItem: MediaItem
    let rightItem: MediaItem
    let onKeepLeft: () -> Void
    let onKeepRight: () -> Void
    let onClose: () -> Void

    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Side-by-Side Comparison")
                        .font(.headline)
                    Text(group.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 14) {
                ComparePane(item: leftItem, label: "Current Keep", badgeColor: .green, actionTitle: "Keep This One", action: onKeepLeft)
                ComparePane(item: rightItem, label: "Candidate Extra", badgeColor: .orange, actionTitle: "Switch Keep to This", action: onKeepRight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 22, y: 10)
        .padding(22)
    }
}

private struct ComparePane: View {
    let item: MediaItem
    let label: String
    let badgeColor: Color
    let actionTitle: String
    let action: () -> Void

    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(badgeColor)
                Spacer()
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.25))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else {
                    MinimalLoader(size: 18, lineWidth: 2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let w = item.width, let h = item.height, w > 0, h > 0 {
                        Text("\(w)×\(h)")
                        Text("·")
                    }
                    Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    Text("·")
                    Text(item.date.formatted(date: .abbreviated, time: .shortened))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                Text(item.folder.isEmpty ? "Top level" : item.folder)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task(id: item.id) {
            let acct = store.account(for: item)
            if let thumb = await ThumbnailService.shared.image(for: item, account: acct, maxPixel: 600) {
                image = thumb
            }
            if item.kind == .photo, let acct,
               let full = try? await MediaLoader.shared.image(for: item, account: acct, maxPixel: 1600) {
                image = full
            }
        }
    }
}
