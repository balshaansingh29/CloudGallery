import AppKit
import SwiftUI

struct ContentView: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var updater = AppUpdater.shared
    @State private var accent = SystemAccent.shared
    @State private var albumName = ""

    private var albumPromptTitle: String {
        switch store.albumPrompt?.mode {
        case .rename?: return "Rename Album"
        case .person?: return "Name This Person"
        default: return "New Album"
        }
    }

    var body: some View {
        @Bindable var store = store

        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            if store.selection == .places {
                PlacesMapView()
            } else {
                GalleryGridView()
            }
        }
        .searchable(text: $store.searchText, placement: .toolbar, prompt: "Search — try type:video or year:2024")
        .searchSuggestions {
            if store.searchText.isEmpty || !store.searchText.contains(" ") {
                ForEach(SearchQuery.suggestions.filter {
                    store.searchText.isEmpty || $0.token.contains(store.searchText.lowercased())
                }, id: \.token) { s in
                    Label { Text(s.token) + Text("  \(s.hint)").foregroundStyle(.secondary) } icon: {
                        Image(systemName: "line.3.horizontal.decrease")
                    }
                    .searchCompletion(s.token + " ")
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if updater.availableRelease != nil || updater.state.isBusy {
                    Button {
                        updater.showUpdateSheet = true
                    } label: {
                        if case .downloading(_, let progress) = updater.state {
                            Label("\(Int((progress * 100).rounded()))%", systemImage: "arrow.down.circle")
                                .monospacedDigit()
                        } else if updater.state.isBusy {
                            MinimalLoader(size: 14, lineWidth: 1.6)
                        } else {
                            Label("Update", systemImage: "arrow.down.circle.fill")
                                .foregroundStyle(.tint)
                        }
                    }
                    .help(updater.availableRelease.map { "Install \($0.title)" } ?? "Software Update")
                }

                Button { store.toggleSelectMode() } label: {
                    Label(store.selectMode ? "Done" : "Select",
                          systemImage: store.selectMode ? "checkmark.circle.fill" : "checkmark.circle")
                        .contentTransition(.symbolEffect(.replace))
                }
                .help(store.selectMode ? "Finish selecting" : "Select photos")
                .disabled(store.sections.isEmpty)

                Picker("Group by", selection: $store.grouping) {
                    Text("Months").tag(Grouping.month)
                    Text("Days").tag(Grouping.day)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)

                Slider(value: $store.thumbSize, in: 90...320)
                    .frame(width: 110)
                    .help("Thumbnail size")

                Button {
                    store.syncAll()
                } label: {
                    ZStack {
                        if store.isSyncing {
                            MinimalLoader(size: 14, lineWidth: 1.6).transition(.opacity.combined(with: .scale(scale: 0.6)))
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .transition(.opacity.combined(with: .scale(scale: 0.6)))
                        }
                    }
                    .animation(.fluid, value: store.isSyncing)
                }
                .help("Sync all sources")
                .disabled(store.accounts.isEmpty || store.isSyncing)
            }
        }
        .sheet(isPresented: $store.showDuplicates) {
            DuplicatesView().environment(store).tint(accent.color)
        }
        .sheet(isPresented: Binding(
            get: { store.calibratingPersonID != nil },
            set: { if !$0 { store.calibratingPersonID = nil } }
        )) {
            if let pid = store.calibratingPersonID {
                PersonCalibrationSheet(personID: pid)
                    .environment(store)
                    .tint(accent.color)
            }
        }
        .onChange(of: store.calibratingPersonID) { oldValue, newValue in
            if oldValue != nil && newValue == nil {
                store.reconcileAfterCalibration()
            }
        }
        .alert(albumPromptTitle, isPresented: Binding(
            get: { store.albumPrompt != nil },
            set: { if !$0 { store.albumPrompt = nil } })
        ) {
            TextField("Album name", text: $albumName)
            Button("Cancel", role: .cancel) { store.albumPrompt = nil }
            Button("Save") {
                if let prompt = store.albumPrompt { store.commit(prompt, name: albumName) }
                store.albumPrompt = nil
            }
        }
        .onChange(of: store.albumPrompt?.id) { albumName = store.albumPrompt?.initialName ?? "" }
        .sheet(isPresented: $store.showAddSource) {
            SourcesView(showsDone: true)
                .environment(store)
                .tint(accent.color)
                .frame(width: 560, height: 560)
        }
        .overlay {
            if let item = store.viewerItem {
                ViewerView(item: item)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .overlay {
            if let item = store.peekItem, store.viewerItemID == nil {
                PeekView(item: item)
            }
        }
        .overlay {
            if let item = store.editingItem {
                EditorHost(item: item)
                    .id(item.id)
                    .transition(.opacity)
            }
        }
        .overlay {
            if store.showOnboarding {
                OnboardingView()
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let message = store.busyMessage {
                BusyBanner(message: message, progress: store.busyProgress)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.fluid, value: store.showOnboarding)
        .animation(.fluid, value: store.busyMessage == nil)
        .animation(.fluid, value: store.viewerItem == nil)
        .animation(.easeInOut(duration: 0.15), value: store.editingItemID)
        .animation(.fluid, value: store.peekItemID)
        .onChange(of: store.isLoaded, initial: true) { _, loaded in
            if loaded && !hasCompletedOnboarding && store.accounts.isEmpty && !store.showOnboarding {
                store.showOnboarding = true
            }
        }
        .confirmationDialog(
            store.pendingDeletion.count == 1
                ? "Move “\(store.pendingDeletion.first?.name ?? "item")” to the Trash?"
                : "Move \(store.pendingDeletion.count) items to the Trash?",
            isPresented: $store.showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) { store.confirmPendingDeletion() }
            Button("Cancel", role: .cancel) { store.cancelPendingDeletion() }
        } message: {
            Text("You can put them back from the Trash. If the folder is synced by OneDrive, Google Drive, Dropbox or iCloud, they are removed from the cloud too.")
        }
        .alert("Couldn't finish", isPresented: Binding(
            get: { store.operationError != nil },
            set: { if !$0 { store.operationError = nil } })
        ) {
            Button("OK", role: .cancel) { store.operationError = nil }
        } message: {
            Text(store.operationError ?? "")
        }
        .onChange(of: store.selection) { store.refilter() }
        .onChange(of: store.searchText) { store.searchChanged() }
        .onChange(of: store.grouping) { store.refilter() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.syncIfStale()
        }
    }
}

// MARK: - Busy Banner

struct BusyBanner: View {
    let message: String
    let progress: Double?
    @State private var accent = SystemAccent.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                MinimalLoader(size: 14, lineWidth: 1.8)
                Text(message)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
            if let progress {
                GeometryReader { geo in
                    let clamped = min(max(progress, 0.04), 1.0)
                    Capsule()
                        .fill(Color.primary.opacity(0.16))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(accent.color)
                                .frame(width: geo.size.width * clamped)
                        }
                }
                .frame(height: 4)
                .animation(.easeOut(duration: 0.16), value: progress)
            }
        }
        .frame(minWidth: progress == nil ? nil : 230, maxWidth: 360, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassSurface(in: RoundedRectangle(cornerRadius: progress == nil ? 22 : 16, style: .continuous))
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    @State private var hoveringSettings = false

    var body: some View {
        @Bindable var store = store

        List(selection: $store.selection) {
            Section("Library") {
                Label("All Items", systemImage: "photo.on.rectangle")
                    .badge(store.counts.total)
                    .tag(SidebarSelection.all)
                Label("Favorites", systemImage: "heart")
                    .badge(store.favorites.count)
                    .tag(SidebarSelection.favorites)
                Label("Photos", systemImage: "photo")
                    .badge(store.counts.photos)
                    .tag(SidebarSelection.photos)
                Label("Videos", systemImage: "video")
                    .badge(store.counts.videos)
                    .tag(SidebarSelection.videos)
                if store.counts.located > 0 {
                    Label("Places", systemImage: "map")
                        .badge(store.counts.located)
                        .tag(SidebarSelection.places)
                }
                Button {
                    store.showDuplicates = true
                } label: {
                    Label("Find Duplicates…", systemImage: "square.on.square")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(store.counts.total < 2)
            }

            Section {
                ForEach(store.userAlbums) { album in
                    Label(album.name, systemImage: "rectangle.stack")
                        .badge(album.itemIDs.count)
                        .tag(SidebarSelection.userAlbum(album.id))
                        .dropDestination(for: String.self) { payloads, _ in
                            let ids = payloads.flatMap { $0.split(separator: "\n").map(String.init) }
                            store.add(ids: ids, to: album.id)
                            return !ids.isEmpty
                        }
                        .contextMenu {
                            Button("Rename…") { store.promptRename(album) }
                            Button("Delete Album", role: .destructive) { store.deleteAlbum(album) }
                        }
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            } header: {
                HStack {
                    Text("My Albums")
                    Spacer()
                    Button { store.promptNewAlbum() } label: { Image(systemName: "plus") }
                        .buttonStyle(.pressable)
                        .help("New Album")
                }
            }

            Section("Sources") {
                ForEach(store.accounts) { account in
                    SourceRow(account: account)
                        .tag(SidebarSelection.account(account.id))
                }
                Button {
                    store.showAddSource = true
                } label: {
                    Label("Add Source…", systemImage: "plus.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            if !store.people.isEmpty || store.insightsStatus != nil {
                Section {
                    ForEach(store.people.prefix(store.showAllPeople ? 200 : 8)) { person in
                        PersonRow(person: person).tag(SidebarSelection.person(person.id))
                    }
                    if store.people.count > 8 {
                        Button(store.showAllPeople ? "Show fewer" : "Show \(store.people.count - 8) more…") {
                            withAnimation(.fluid) { store.showAllPeople.toggle() }
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text("People")
                        Spacer()
                        if let status = store.insightsStatus {
                            Text(status).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                            MinimalLoader(size: 10, lineWidth: 1.3)
                        }
                    }
                }
            }

            if !store.placeGroups.isEmpty {
                Section("Places") {
                    ForEach(store.placeGroups.prefix(store.showAllPlaces ? 200 : 6)) { place in
                        Label(place.name, systemImage: "mappin.and.ellipse")
                            .lineLimit(1)
                            .badge(place.count)
                            .tag(SidebarSelection.place(place.name))
                            .transition(.opacity.combined(with: .move(edge: .leading)))
                    }
                    if store.placeGroups.count > 6 {
                        Button(store.showAllPlaces ? "Show fewer" : "Show \(store.placeGroups.count - 6) more…") {
                            withAnimation(.fluid) { store.showAllPlaces.toggle() }
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
            }

            let smartAlbums = SmartAlbum.allCases.filter { store.smartCounts.count($0) > 0 }
            if !smartAlbums.isEmpty {
                Section("Smart Albums") {
                    ForEach(smartAlbums) { album in
                        Label(album.title, systemImage: album.symbol)
                            .badge(store.smartCounts.count(album))
                            .tag(SidebarSelection.smart(album))
                    }
                }
            }

            if !store.albums.isEmpty {
                // Folders are shown as a collapsible tree: most recently active first, tiny folders
                // folded into their parent, and only the top few until the user asks for more.
                let limit = 8
                let shown = store.showAllAlbums ? store.albums : Array(store.albums.prefix(limit))
                Section("Albums") {
                    OutlineGroup(shown, children: \.children) { node in
                        Label {
                            Text(node.name).lineLimit(1).truncationMode(.middle)
                        } icon: {
                            Image(systemName: node.path.isEmpty ? "externaldrive" : "folder")
                        }
                        .badge(node.count)
                        .help(node.path.isEmpty ? node.name : node.path)
                        .tag(node.selection)
                        .contextMenu {
                            if !node.path.isEmpty {
                                Button("Ignore Folder “\(node.name)”", systemImage: "folder.badge.minus") {
                                    store.ignoreFolder(accountID: node.accountID, path: node.path)
                                }
                            }
                        }
                    }
                    if store.albums.count > limit {
                        Button {
                            store.showAllAlbums.toggle()
                        } label: {
                            Text(store.showAllAlbums ? "Show fewer" : "Show \(store.albums.count - limit) more…")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider().opacity(0.5)
                Button {
                    openSettings()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "gearshape")
                            .font(.body)
                        Text("Settings")
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text("⌘,")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(hoveringSettings ? .primary : .secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(hoveringSettings ? 0.08 : 0))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveringSettings = $0 }
                .help("Open Settings (⌘,)")
            }
        }
    }
}

struct SourceRow: View {
    let account: Account
    @Environment(LibraryStore.self) private var store

    var body: some View {
        HStack {
            Label(account.displayName, systemImage: account.kind.symbol)
                .lineLimit(1)
            Spacer()
            status
        }
        .contextMenu {
            Button("Sync Now") { store.sync(account) }
            Divider()
            Button("Remove Source", role: .destructive) {
                Task { await store.removeSource(account) }
            }
        }
        .help(account.detail ?? account.kind.title)
    }

    @ViewBuilder
    private var status: some View {
        switch store.syncStates[account.id] ?? .idle {
        case .syncing(let n):
            HStack(spacing: 4) {
                if n > 0 { Text("\(n)").font(.caption2).foregroundStyle(.secondary).monospacedDigit() }
                MinimalLoader(size: 11, lineWidth: 1.4)
            }
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .help(message)
        default:
            EmptyView()
        }
    }
}
