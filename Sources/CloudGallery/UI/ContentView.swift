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
        let hideGalleryToolbar = store.viewerItem != nil || store.editingItem != nil

        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            if store.selection == .places {
                PlacesMapView()
            } else if store.selection == .backup {
                BackupView()
            } else {
                GalleryGridView()
            }
        }
        .seamlessWindowToolbar()
        .windowToolbarVisible(!hideGalleryToolbar)
        .searchable(text: $store.searchText, placement: .toolbar, prompt: "Search — try type:video, camera:iphone, or place:tokyo")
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
            if !hideGalleryToolbar {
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

                if store.selection != .backup {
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
                }

                DriveBackupToolbarMenu()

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
        .onChange(of: store.searchText) {
            if !store.searchText.isEmpty && store.selection == .backup {
                store.selection = .all
            }
            store.searchChanged()
        }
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
    @State private var processesExpanded = false
    @State private var processesTracker = ProcessesHitAreaTracker()
    @State private var updater = AppUpdater.shared
    @State private var cacheStatus = CacheStatus.shared

    private var activeProcesses: [ActivityProgress] {
        var list = store.sidebarProcesses
        switch updater.state {
        case .downloading(let release, let fraction):
            list.append(ActivityProgress(
                id: "update",
                label: "Update \(Int((fraction * 100).rounded()))%",
                detail: "Downloading \(release.assetName)…",
                symbol: "arrow.down.circle",
                fraction: fraction
            ))
        case .checking:
            list.append(ActivityProgress(
                id: "update",
                label: "Updates…",
                detail: "Checking for updates…",
                symbol: "arrow.down.circle",
                fraction: nil
            ))
        case .verifying:
            list.append(ActivityProgress(
                id: "update",
                label: "Verifying…",
                detail: "Verifying update package…",
                symbol: "checkmark.shield",
                fraction: nil
            ))
        case .installing:
            list.append(ActivityProgress(
                id: "update",
                label: "Installing…",
                detail: "Installing Cloud Gallery update…",
                symbol: "arrow.down.circle",
                fraction: nil
            ))
        default:
            break
        }
        return list
    }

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

            Section("My Albums") {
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
                Button {
                    store.promptNewAlbum()
                } label: {
                    Label("New Album…", systemImage: "plus.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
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

            Section("Drive Backup") {
                DriveBackupSidebarRow()
                    .tag(SidebarSelection.backup)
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

            if !store.placeGroups.isEmpty || store.placesScanProgress != nil {
                Section {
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
                } header: {
                    HStack(spacing: 6) {
                        Text("Places")
                        Spacer()
                        if let places = store.placesScanProgress {
                            Text(places.label).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                            MinimalLoader(size: 10, lineWidth: 1.3)
                        }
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
        .softTopScrollEdge()
        .onAppear {
            store.openSettingsWindow = { openSettings() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            let processes = activeProcesses
            let hasActivity = !processes.isEmpty
            VStack(spacing: 0) {
                if let alert = cacheStatus.limitAlert {
                    CacheLimitBanner(
                        alert: alert,
                        onAddExtra: { Task { await CacheManager.grantExtraLimitMB(alert.recommendedExtraMB) } },
                        onOpenSettings: { openSettings() },
                        onDismiss: { Task { await CacheManager.dismissLimitAlert() } }
                    )
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if processesExpanded && processes.count >= 2 {
                    ExpandedProcessesCard(processes: processes) {
                        withAnimation(.fluid) { processesExpanded = false }
                    }
                    .background(ProcessesHitAreaAnchor(tracker: processesTracker, role: .card))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Divider().opacity(0.5)
                HStack(spacing: 6) {
                    Button {
                        openSettings()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "gearshape")
                                .font(.body)
                            Text("Settings")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            if !hasActivity {
                                Spacer(minLength: 4)
                                Text("⌘,")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .foregroundStyle(hoveringSettings ? .primary : .secondary)
                        .padding(.horizontal, hasActivity ? 10 : 14)
                        .padding(.vertical, 9)
                        .frame(maxWidth: hasActivity ? nil : .infinity, alignment: .leading)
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

                    if processes.count == 1, let progress = processes.first {
                        Spacer(minLength: 2)
                        HStack(spacing: 5) {
                            SidebarProgressView(progress: progress)
                            if progress.id == "backup" {
                                BackupQuickControlButton(backup: store.backup)
                            } else if progress.id == "backupOfflineCache" {
                                OfflineCacheQuickControlButton(backup: store.backup)
                            }
                        }
                        .padding(.trailing, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    } else if processes.count >= 2 {
                        Spacer(minLength: 2)
                        ExpandableCircularProcessesButton(
                            processes: processes,
                            isExpanded: $processesExpanded
                        )
                        .background(ProcessesHitAreaAnchor(tracker: processesTracker, role: .button))
                        .padding(.trailing, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .animation(.fluid, value: processes)
            }
            .animation(.fluid, value: cacheStatus.limitAlert)
            .animation(.fluid, value: processesExpanded)
            .background(
                ProcessesOutsideClickMonitor(
                    isActive: processesExpanded && processes.count >= 2,
                    tracker: processesTracker
                ) {
                    withAnimation(.fluid) { processesExpanded = false }
                }
            )
            .onChange(of: processes.count) { _, count in
                if count < 2 && processesExpanded {
                    processesExpanded = false
                }
            }
        }
    }
}

private struct CacheLimitBanner: View {
    let alert: CacheLimitAlert
    let onAddExtra: () -> Void
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Cache limit reached")
                        .font(.caption.weight(.semibold))
                    Text("Using \(ByteCountFormatter.string(fromByteCount: alert.currentBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: alert.limitBytes, countStyle: .file)). Allow extra cache space?")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 2)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .help("Dismiss for now")
            }

            HStack(spacing: 6) {
                Button("+\(alert.recommendedExtraMB) MB") {
                    onAddExtra()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)

                Button("Settings") {
                    onOpenSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Spacer()
            }
        }
        .padding(9)
        .glassSurface(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}

private struct SidebarProgressView: View {
    let progress: ActivityProgress
    @State private var accent = SystemAccent.shared

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 5) {
                if progress.fraction == nil {
                    MinimalLoader(size: 10, lineWidth: 1.4)
                }
                Text(progress.label)
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let fraction = progress.fraction {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 72, height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            let clamped = min(max(fraction, fraction > 0 ? 0.06 : 0.0), 1.0)
                            Capsule()
                                .fill(accent.color)
                                .frame(width: geo.size.width * clamped)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: fraction)
            }
        }
        .help(progress.detail)
    }
}

private struct ExpandableCircularProcessesButton: View {
    let processes: [ActivityProgress]
    @Binding var isExpanded: Bool
    @State private var accent = SystemAccent.shared
    @State private var hovering = false

    private var averageFraction: Double? {
        let fractions = processes.compactMap(\.fraction)
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0, +) / Double(fractions.count)
    }

    var body: some View {
        Button {
            withAnimation(.fluid) { isExpanded.toggle() }
        } label: {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(isExpanded ? 0.14 : (hovering ? 0.08 : 0.04)))

                Circle()
                    .stroke(Color.primary.opacity(0.16), lineWidth: 2.2)
                    .padding(2)

                if let avg = averageFraction {
                    let clamped = min(max(avg, avg > 0 ? 0.08 : 0.04), 1.0)
                    Circle()
                        .trim(from: 0, to: clamped)
                        .stroke(accent.color, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(2)
                        .animation(.easeOut(duration: 0.2), value: avg)
                } else {
                    TimelineView(.animation) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let sweep = 0.22 + 0.42 * (0.5 + 0.5 * sin(t * 2.4))
                        Circle()
                            .trim(from: 0, to: sweep)
                            .stroke(accent.color, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(t * 240))
                            .padding(2)
                    }
                }

                Text("\(processes.count)")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(isExpanded ? accent.color : .primary)
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(processes.count) active processes — click to \(isExpanded ? "hide" : "show")")
        .accessibilityLabel("\(processes.count) active processes")
    }
}

private struct BackupQuickControlButton: View {
    let backup: BackupManager

    var body: some View {
        if backup.state == .backingUp {
            Button {
                backup.pauseBackup()
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Pause Backup")
        } else if backup.state.isPaused && backup.isDriveConnected {
            Button {
                backup.startOrResumeBackup()
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
            .help("Resume Backup")
        }
    }
}

private struct OfflineCacheQuickControlButton: View {
    let backup: BackupManager

    var body: some View {
        if backup.offlineCacheState == .caching {
            Button {
                backup.pauseOfflineCaching()
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Pause Offline Pre-Caching")
        }
    }
}

private struct ExpandedProcessesCard: View {
    @Environment(LibraryStore.self) private var store
    let processes: [ActivityProgress]
    let onCollapse: () -> Void
    @State private var accent = SystemAccent.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Active Processes (\(processes.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button(action: onCollapse) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Collapse")
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(processes) { process in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: process.symbol)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(width: 13)
                            Text(process.label)
                                .font(.caption2.weight(.medium))
                                .monospacedDigit()
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if process.id == "backup" {
                                BackupQuickControlButton(backup: store.backup)
                            } else if process.id == "backupOfflineCache" {
                                OfflineCacheQuickControlButton(backup: store.backup)
                            }
                            if let fraction = process.fraction {
                                Text("\(Int((fraction * 100).rounded()))%")
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            } else {
                                MinimalLoader(size: 10, lineWidth: 1.3)
                            }
                        }
                        if let fraction = process.fraction {
                            Capsule()
                                .fill(Color.primary.opacity(0.14))
                                .frame(height: 3)
                                .overlay(alignment: .leading) {
                                    GeometryReader { geo in
                                        let clamped = min(max(fraction, fraction > 0 ? 0.05 : 0.0), 1.0)
                                        Capsule()
                                            .fill(accent.color)
                                            .frame(width: geo.size.width * clamped)
                                    }
                                }
                                .animation(.easeOut(duration: 0.2), value: fraction)
                        }
                    }
                    .help(process.detail)
                }
            }
        }
        .padding(9)
        .glassSurface(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }
}

@MainActor
private final class ProcessesHitAreaTracker {
    weak var cardView: NSView?
    weak var buttonView: NSView?
    weak var hostWindow: NSWindow?

    func contains(windowPoint: NSPoint, in window: NSWindow?) -> Bool {
        guard let window else { return false }
        for view in [cardView, buttonView].compactMap({ $0 }) where view.window === window {
            let local = view.convert(windowPoint, from: nil)
            if view.bounds.contains(local) {
                return true
            }
        }
        return false
    }
}

private struct ProcessesHitAreaAnchor: NSViewRepresentable {
    enum Role { case card, button }
    let tracker: ProcessesHitAreaTracker
    let role: Role

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        assign(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        assign(nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {}

    private func assign(_ view: NSView) {
        switch role {
        case .card: tracker.cardView = view
        case .button: tracker.buttonView = view
        }
        if let w = view.window {
            tracker.hostWindow = w
        }
    }
}

private struct ProcessesOutsideClickMonitor: NSViewRepresentable {
    let isActive: Bool
    let tracker: ProcessesHitAreaTracker
    let onDismiss: () -> Void

    final class Coordinator {
        var monitor: Any?
        var isActive = false
        var tracker: ProcessesHitAreaTracker?
        var onDismiss: (() -> Void)?
        weak var hostView: NSView?

        func sync() {
            guard isActive else {
                removeMonitor()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, self.isActive else { return event }
                let shouldDismiss = MainActor.assumeIsolated {
                    let targetWindow = self.hostView?.window ?? self.tracker?.hostWindow
                    guard let targetWindow, event.window === targetWindow else {
                        return false
                    }
                    if let tracker = self.tracker, tracker.contains(windowPoint: event.locationInWindow, in: event.window) {
                        return false
                    }
                    return true
                }
                if shouldDismiss {
                    let dismiss = self.onDismiss
                    Task { @MainActor in
                        dismiss?()
                    }
                }
                return event
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.hostView = view
        updateCoordinator(context.coordinator, view: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        updateCoordinator(context.coordinator, view: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.isActive = false
        coordinator.removeMonitor()
    }

    private func updateCoordinator(_ coordinator: Coordinator, view: NSView) {
        coordinator.isActive = isActive
        coordinator.tracker = tracker
        coordinator.onDismiss = onDismiss
        if let w = view.window {
            tracker.hostWindow = w
        }
        coordinator.sync()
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
private struct DriveBackupToolbarMenu: View {
    @Environment(LibraryStore.self) private var store
    @State private var backup = BackupManager.shared

    private var pending: Int {
        backup.diff.pendingActionCount(mirrorDeletions: backup.config.mirrorDeletions)
    }

    var body: some View {
        Menu {
            Button(driveBackupMenuStatusSummary(backup)) {}
                .disabled(true)

            Divider()

            if backup.state == .backingUp {
                Button("Pause Backup", systemImage: "pause.fill") {
                    backup.pauseBackup()
                }
            } else if case .paused(let reason) = backup.state {
                Button("Resume Backup", systemImage: "play.fill") {
                    backup.startOrResumeBackup()
                }
                .disabled(reason == .driveDisconnected && !backup.isDriveConnected)
            } else if backup.hasDestination {
                Button(pending > 0 ? "Back Up Changes Now" : "Up to Date",
                       systemImage: pending > 0 ? "externaldrive.badge.timemachine" : "checkmark") {
                    backup.startOrResumeBackup()
                }
                .disabled(!backup.isDriveConnected || backup.state == .scanning || pending == 0 || backup.driveInfo?.isWritable == false)
            } else {
                Button("Choose Backup Drive…", systemImage: "externaldrive.badge.plus") {
                    backup.chooseDestination()
                }
            }

            if backup.hasDestination {
                Button("Scan for Changes", systemImage: "arrow.clockwise") {
                    backup.scanForChanges(force: true)
                }
                .disabled(!backup.isDriveConnected || backup.state.isBusy)

                Divider()

                Button("Change Backup Drive…", systemImage: "externaldrive.badge.plus") {
                    backup.chooseDestination()
                }
                Button("Reveal Backup in Finder", systemImage: "folder") {
                    backup.revealInFinder()
                }
                .disabled(!backup.isDriveConnected)
            }

            Divider()

            Button("Open Drive Backup", systemImage: "externaldrive.badge.timemachine") {
                store.openDriveBackup()
            }
            Button("Backup Settings…", systemImage: "gearshape") {
                store.openBackupSettings()
            }
        } label: {
            if backup.state == .backingUp || backup.state == .scanning {
                MinimalLoader(size: 14, lineWidth: 1.6)
            } else if backup.hasDestination && !backup.isDriveConnected {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .foregroundStyle(.orange)
            } else if backup.state.isPaused {
                Image(systemName: "externaldrive.badge.timemachine")
                    .foregroundStyle(.orange)
            } else if backup.hasDestination && pending > 0 {
                Image(systemName: "externaldrive.badge.timemachine")
                    .foregroundStyle(.tint)
            } else {
                Image(systemName: "externaldrive.badge.timemachine")
            }
        }
        .help("Drive Backup — \(driveBackupMenuStatusSummary(backup))")
    }
}

private struct DriveBackupSidebarRow: View {
    @Environment(LibraryStore.self) private var store
    @State private var backup = BackupManager.shared

    private var pending: Int {
        backup.diff.pendingActionCount(mirrorDeletions: backup.config.mirrorDeletions)
    }

    private var rowTitle: String {
        backup.driveInfo?.displayName ?? "External Drive"
    }

    private var rowSymbol: String {
        if backup.hasDestination && !backup.isDriveConnected {
            return "externaldrive.badge.exclamationmark"
        }
        return "externaldrive.badge.timemachine"
    }

    var body: some View {
        HStack(spacing: 6) {
            Label(rowTitle, systemImage: rowSymbol)
                .lineLimit(1)
            Spacer(minLength: 4)
            statusBadge
        }
        .help(driveBackupMenuStatusSummary(backup))
        .contextMenu {
            if backup.state == .backingUp {
                Button("Pause Backup", systemImage: "pause.fill") {
                    backup.pauseBackup()
                }
            } else if case .paused(let reason) = backup.state {
                Button("Resume Backup", systemImage: "play.fill") {
                    backup.startOrResumeBackup()
                }
                .disabled(reason == .driveDisconnected && !backup.isDriveConnected)
            } else if backup.hasDestination {
                Button(pending > 0 ? "Back Up Changes Now" : "Up to Date",
                       systemImage: "play.fill") {
                    backup.startOrResumeBackup()
                }
                .disabled(!backup.isDriveConnected || backup.state == .scanning || pending == 0 || backup.driveInfo?.isWritable == false)
            } else {
                Button("Choose Backup Drive…", systemImage: "externaldrive.badge.plus") {
                    backup.chooseDestination()
                }
            }

            if backup.hasDestination {
                Button("Scan for Changes", systemImage: "arrow.clockwise") {
                    backup.scanForChanges(force: true)
                }
                .disabled(!backup.isDriveConnected || backup.state.isBusy)

                Divider()

                Button("Change Backup Drive…", systemImage: "externaldrive.badge.plus") {
                    backup.chooseDestination()
                }
                Button("Reveal Backup in Finder", systemImage: "folder") {
                    backup.revealInFinder()
                }
                .disabled(!backup.isDriveConnected)
            }

            Divider()

            Button("Backup Settings…", systemImage: "gearshape") {
                store.openBackupSettings()
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if backup.state == .backingUp || backup.state == .scanning {
            MinimalLoader(size: 11, lineWidth: 1.4)
        } else if backup.hasDestination {
            if !backup.isDriveConnected {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if backup.state.isPaused {
                Image(systemName: "pause.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if pending > 0 {
                Text("\(pending)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
    }
}


