import AppKit
import SwiftUI

/// Tracks the hovered cell ID without triggering SwiftUI state invalidations on pointer movement.
@MainActor
private final class HoverTracker {
    var hoveredID: String?
}

struct GalleryGridView: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("gridSpacing") private var gridSpacing = 2.0
    @AppStorage("gridCornerRadius") private var cornerRadius = 0.0
    @FocusState private var focused: Bool

    @State private var hoverTracker = HoverTracker()
    @State private var contentWidth: CGFloat = 800
    @State private var pressureMonitor: Any?
    @State private var lastStage = 0

    private var showSelectionBar: Bool {
        guard store.viewerItemID == nil else { return false }
        if case .person? = store.selection { return !store.selectedIDs.isEmpty }
        return store.selectedIDs.count >= (store.selectMode ? 1 : 2)
    }

    /// Columns the adaptive grid will lay out, so up/down arrows move by one row.
    private var columns: Int {
        let available = max(contentWidth - 20, store.thumbSize)
        return max(1, Int((available + gridSpacing) / (store.thumbSize + gridSpacing)))
    }

    var body: some View {
        Group {
            if store.accounts.isEmpty && store.isLoaded {
                EmptyLibraryView()
            } else if store.sections.isEmpty {
                VStack(spacing: 0) {
                    if case .person(let pid)? = store.selection, let person = store.person(withID: pid) {
                        PersonHeaderBanner(person: person)
                    }
                    if store.isSyncing {
                        LoadingState(caption: "Reading your libraries…")
                            .transition(.opacity)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(
                            store.searchText.isEmpty ? "Nothing here yet" : "No results",
                            systemImage: store.searchText.isEmpty ? "photo.on.rectangle" : "magnifyingglass",
                            description: Text(store.searchText.isEmpty
                                              ? "Photos and videos from your sources will appear here."
                                              : "Try a different search."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                grid
            }
        }
        .overlay(alignment: .bottom) {
            if showSelectionBar {
                SelectionBar()
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.fluid, value: showSelectionBar)
        .navigationTitle(store.title)
        .navigationSubtitle("\(store.flat.count.formatted()) items")
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18, pinnedViews: [.sectionHeaders]) {
                    if case .person(let pid)? = store.selection,
                       let person = store.person(withID: pid) {
                        PersonHeaderBanner(person: person)
                    }
                    ForEach(store.sections) { section in
                        Section {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: store.thumbSize,
                                                              maximum: store.thumbSize * 1.6),
                                                   spacing: gridSpacing)],
                                spacing: gridSpacing
                            ) {
                                ForEach(section.items) { item in
                                    GridCell(item: item,
                                             isSelected: store.selectedIDs.contains(item.id),
                                             isFavorite: store.favorites.contains(item.id),
                                             isLive: store.liveMap[item.id] != nil,
                                             selectMode: store.selectMode,
                                             cornerRadius: cornerRadius,
                                             onHoverChange: { inside in
                                                 if inside {
                                                     hoverTracker.hoveredID = item.id
                                                 } else if hoverTracker.hoveredID == item.id {
                                                     hoverTracker.hoveredID = nil
                                                 }
                                             })
                                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                                }
                            }
                        } header: {
                            SectionHeader(title: section.title, count: section.items.count)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 24)
                .background(GeometryReader { geo in
                    Color.clear.onAppear { contentWidth = geo.size.width }
                        .onChange(of: geo.size.width) { contentWidth = geo.size.width }
                })
                .simultaneousGesture(TapGesture().onEnded { focused = true })
            }
            .softTopScrollEdge()
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onAppear { focused = true; installPressureMonitor() }
            .onDisappear { removePressureMonitor() }
            .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
            .onChange(of: store.cursorID) { _, id in
                guard let id else { return }
                withAnimation(.fluid) { proxy.scrollTo(id) }
            }
        }
    }

    // MARK: Keyboard

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard store.viewerItemID == nil, store.editingItemID == nil else { return .ignored }
        let extend = press.modifiers.contains(.shift)
        let peeking = store.peekItemID != nil

        switch press.key {
        case .space:
            store.togglePeek()
        case .leftArrow:
            if peeking { store.movePeek(by: -1) } else { store.moveCursor(by: -1, extend: extend) }
        case .rightArrow:
            if peeking { store.movePeek(by: 1) } else { store.moveCursor(by: 1, extend: extend) }
        case .upArrow:
            if peeking { store.movePeekVertically(direction: -1, columns: columns) } else { store.moveCursorVertically(direction: -1, columns: columns, extend: extend) }
        case .downArrow:
            if peeking { store.movePeekVertically(direction: 1, columns: columns) } else { store.moveCursorVertically(direction: 1, columns: columns, extend: extend) }
        case .return:
            store.openCursor()
        case .escape:
            if peeking { store.endPeek() } else if store.selectMode { store.toggleSelectMode() } else { store.clearSelection() }
        default:
            return .ignored
        }
        return .handled
    }

    // MARK: Force Touch

    /// A firm press (the trackpad's second click stage) on a photo peeks at it.
    private func installPressureMonitor() {
        guard pressureMonitor == nil else { return }
        pressureMonitor = NSEvent.addLocalMonitorForEvents(matching: .pressure) { event in
            let stage = event.stage
            defer { lastStage = stage }
            guard stage == 2, lastStage < 2,
                  store.viewerItemID == nil, store.editingItemID == nil,
                  let id = hoverTracker.hoveredID,
                  let item = store.item(withID: id) else { return event }
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            store.peek(item)
            return event
        }
    }

    private func removePressureMonitor() {
        if let m = pressureMonitor { NSEvent.removeMonitor(m); pressureMonitor = nil }
    }
}

/// Plain, quiet section title; a soft fade behind it keeps it legible while pinned.
struct SectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.title3.weight(.semibold))
            Text("\(count)").font(.callout).foregroundStyle(.tertiary)
                .contentTransition(.numericText())
                .animation(.fluid, value: count)
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(
            LinearGradient(
                stops: [
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.55), location: 0.0),
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.22), location: 0.55),
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.0), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}

struct GridCell: View {
    let item: MediaItem
    // Plain values (not read from the store) so a cell only redraws when its own state changes.
    let isSelected: Bool
    let isFavorite: Bool
    let isLive: Bool
    var selectMode = false
    var cornerRadius: Double = 0
    var onHoverChange: ((Bool) -> Void)? = nil
    @Environment(LibraryStore.self) private var store
    @State private var accent = SystemAccent.shared
    @State private var image: NSImage?
    @State private var hovering = false

    private var radius: Double { isSelected ? max(cornerRadius, 6) : cornerRadius }
    private var resolvedImage: NSImage? { image ?? ThumbnailService.shared.cachedImage(for: item) }

    var body: some View {
        tileBody
            .onHover { inside in
                hovering = inside
                onHoverChange?(inside)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { store.openViewer(item) }
            .onTapGesture {
                let flags = NSEvent.modifierFlags
                store.select(item, extend: flags.contains(.command) || store.selectMode,
                             range: flags.contains(.shift))
            }
            .onDrag {
                // Inside the app the payload adds photos to a sidebar album; other apps and Finder get the
                // file itself (only available for folders on this Mac).
                let ids = store.selectedIDs.contains(item.id) ? Array(store.selectedIDs) : [item.id]
                let provider: NSItemProvider
                if let account = store.account(for: item), account.kind == .local, let root = account.rootPath {
                    let url = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
                    provider = NSItemProvider(contentsOf: url) ?? NSItemProvider()
                } else {
                    provider = NSItemProvider()
                }
                provider.registerObject(ids.joined(separator: "\n") as NSString, visibility: .ownProcess)
                return provider
            }
            .contextMenu { cellContextMenu }
            .help(item.name)
            .task(id: item.id) { await loadThumbnail() }
    }

    @ViewBuilder
    private var tileBody: some View {
        let displayImage = resolvedImage
        Color.primary.opacity(0.05)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let displayImage {
                    Image(nsImage: displayImage).resizable().scaledToFill().transition(.opacity)
                }
            }
            .overlay { badges }
            .overlay(alignment: .topLeading) {
                if selectMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(isSelected ? .palette : .monochrome)
                        .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.9),
                                         isSelected ? accent.color : Color.white.opacity(0.9))
                        .shadow(color: .black.opacity(0.45), radius: 2)
                        .padding(7)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                Rectangle().fill(.white.opacity(hovering && !isSelected ? 0.07 : 0)).allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            // Selected photos sit slightly inset inside an accent ring.
            .scaleEffect(isSelected ? 0.93 : 1)
            .overlay {
                RoundedRectangle(cornerRadius: radius + 2, style: .continuous)
                    .strokeBorder(accent.color, lineWidth: 2.5)
                    .opacity(isSelected ? 1 : 0)
            }
            .animation(.press, value: isSelected)
            .animation(.easeOut(duration: 0.2), value: displayImage != nil)
            .animation(.easeOut(duration: 0.12), value: hovering)
    }

    @ViewBuilder
    private var cellContextMenu: some View {
                let targets = store.targets(for: item)
                Button("Open") { store.openViewer(item) }
                Button("Peek") { store.peek(item) }
                Button("Get Info") { store.openViewer(item, showInfo: true) }
                Button("Edit…") { store.beginEditing(item) }
                Divider()
                AddToAlbumMenu(items: targets)
                if case .userAlbum(let albumID)? = store.selection {
                    Button("Remove from Album") { store.remove(targets, from: albumID) }
                }
                if case .person(let pid)? = store.selection, let person = store.person(withID: pid) {
                    Divider()
                    let name = store.displayName(person)
                    let unconfirmedTargets = targets.filter { target in
                        person.members.first(where: { $0.itemID == target.id })?.isConfirmed != true
                    }
                    if !unconfirmedTargets.isEmpty {
                        Button(targets.count > 1 ? "Confirm \(unconfirmedTargets.count) Are \(name)" : "Confirm This Is \(name)") {
                            Task { await store.confirmItems(unconfirmedTargets, for: pid) }
                        }
                    }
                    Button(targets.count > 1 ? "Not \(name) (\(targets.count) Items)" : "Not \(name)") {
                        Task { await store.rejectItems(targets, from: pid) }
                    }
                    let others = store.people.filter { $0.id != pid }
                    if !others.isEmpty {
                        Menu("Reassign Face To") {
                            ForEach(others.prefix(15)) { other in
                                Button(store.displayName(other)) {
                                    Task { await store.reassignItems(targets, from: pid, to: other.id) }
                                }
                            }
                        }
                    }
                }
                ShareExportButtons(items: targets)
                Divider()
                Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                    store.toggleFavorite(item)
                }
                Button("Ignore Folder “\(store.folderDisplayName(for: item))”", systemImage: "folder.badge.minus") {
                    store.ignoreFolder(for: item)
                }
                Divider()
                Button(targets.count > 1 ? "Move \(targets.count) Items to Trash" : "Move to Trash",
                       role: .destructive) { store.requestDelete(targets) }
    }

    /// Small, borderless glyphs: just enough to tell a Live Photo, video or favorite apart.
    private var badges: some View {
        ZStack {
            if isLive {
                Image(systemName: "livephoto").font(.caption2.weight(.semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if item.kind == .video {
                Image(systemName: "play.fill").font(.caption2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            if isFavorite {
                Image(systemName: "heart.fill").font(.caption2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .padding(7)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.55), radius: 2, y: 0.5)
        .allowsHitTesting(false)
    }

    @MainActor
    private func loadThumbnail() async {
        if let hit = ThumbnailService.shared.cachedImage(for: item) {
            if image !== hit { image = hit }
            return
        }
        image = await ThumbnailService.shared.image(for: item, account: store.account(for: item))
    }
}

struct EmptyLibraryView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .symbolEffect(.pulse, options: .repeating.speed(0.4))
                .appearRise()
            Text("Bring your photos together").font(.title2.weight(.semibold))
                .appearRise(delay: 0.08)
            Text("Connect OneDrive, Google Drive, Dropbox or a folder on this Mac.\nYour files stay where they are — Cloud Gallery only reads them.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .appearRise(delay: 0.16)
            HStack(spacing: 12) {
                Button("Add a Source…") { store.showAddSource = true }
                    .prominentGlassButton()
                    .controlSize(.large)
                Button("Take a Quick Tour") {
                    withAnimation(.fluid) { store.showOnboarding = true }
                }
                .controlSize(.large)
            }
            .appearRise(delay: 0.24)
        }
        .padding(40)
    }
}

/// Floating glass bar with actions for a multi-selection.
struct SelectionBar: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        let items = store.selectedItems
        GlassGroup(spacing: 12) {
            HStack(spacing: 16) {
                Text("\(items.count) selected")
                    .font(.callout.weight(.medium)).monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.fluid, value: items.count)
                Button("Select All") { store.selectAll() }
                    .buttonStyle(.plain).font(.callout)
                if case .person(let pid)? = store.selection,
                   let person = store.person(withID: pid) {
                    let name = store.displayName(person)
                    Divider().frame(height: 18)
                    Button {
                        Task { await store.rejectItems(items, from: pid) }
                    } label: {
                        Label("Not \(name)", systemImage: "person.slash")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    .disabled(items.isEmpty)
                    .help("Remove selected as not \(name)")
                }
                Divider().frame(height: 18)
                Menu {
                    AddToAlbumMenu(items: items)
                } label: { Image(systemName: "rectangle.stack.badge.plus") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Add to Album")
                Button { Task { await ShareExport.share(items, store: store) } } label: {
                    Image(systemName: "square.and.arrow.up")
                }.help("Share")
                Button { Task { await ShareExport.export(items, store: store) } } label: {
                    Image(systemName: "square.and.arrow.down.on.square")
                }.help("Export")
                Button { store.requestDelete(items) } label: {
                    Image(systemName: "trash")
                }
                .disabled(items.isEmpty || store.isDeleting)
                .help("Move to Trash")
                Divider().frame(height: 18)
                Button { withAnimation(.fluid) { store.clearSelection() } } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.help("Clear Selection")
            }
            .buttonStyle(.pressable)
            .font(.title3)
            .padding(.horizontal, 20)
            .frame(height: 46)
            .glassSurface(in: Capsule(), interactive: true)
        }
    }
}
