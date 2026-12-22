import AppKit
import Foundation
import IOKit.ps
import Observation
import SwiftUI

// MARK: - View-facing types

enum SmartAlbum: String, CaseIterable, Hashable, Identifiable, Sendable {
    case recents, live, screenshots
    var id: String { rawValue }
    var title: String {
        switch self {
        case .recents: "Recents"
        case .live: "Live Photos"
        case .screenshots: "Screenshots"
        }
    }
    var symbol: String {
        switch self {
        case .recents: "clock"
        case .live: "livephoto"
        case .screenshots: "camera.viewfinder"
        }
    }
}

enum SidebarSelection: Hashable {
    case all, favorites, photos, videos, places, backup
    case userAlbum(String)
    case person(String)
    case place(String)
    case smart(SmartAlbum)
    case account(String)
    case folder(accountID: String, path: String)
}

enum Grouping: String, CaseIterable, Identifiable {
    case month, day
    var id: String { rawValue }
}

enum SettingsTab: String, CaseIterable, Hashable {
    case general, appearance, sources, backup, faces, hidden, about
}

enum SyncState: Equatable {
    case idle
    case syncing(Int)
    case failed(String)
    case done(Date)
}

enum OnlineVideoScanPauseReason: Equatable, Sendable {
    case videoPlayback
    case waitingForCharger
    case pausedAll
}

struct OnlineVideoScanProgress: Equatable, Sendable {
    var completed: Int
    var total: Int
    var isPaused: Bool = false
    var pauseReason: OnlineVideoScanPauseReason? = nil
    var isFinished: Bool = false

    var fraction: Double {
        guard total > 0 else { return isFinished ? 1 : 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

@MainActor
final class PowerSourceMonitor {
    nonisolated(unsafe) private var runLoopSource: CFRunLoopSource?
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let box = Unmanaged<PowerSourceMonitor>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor [weak box] in
                box?.onChange()
            }
        }, context)?.takeRetainedValue() {
            self.runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    deinit {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    nonisolated static func isOnExternalPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return true }
        if let type = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String? {
            if type == kIOPSACPowerValue { return true }
            if type == kIOPSBatteryPowerValue { return false }
        }
        guard let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef], !list.isEmpty else {
            return true
        }
        for ps in list {
            if let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
               let state = desc[kIOPSPowerSourceStateKey] as? String,
               state == kIOPSACPowerValue {
                return true
            }
        }
        return false
    }
}

struct ActivityProgress: Identifiable, Equatable, Sendable {
    let id: String
    var label: String
    var detail: String
    var symbol: String
    var fraction: Double?
}

struct MediaSection: Identifiable, Sendable {
    let id: String
    let title: String
    let items: [MediaItem]
}

/// One row of the sidebar's album tree. `count` includes everything beneath it.
struct FolderNode: Identifiable, Hashable, Sendable {
    let id: String
    let accountID: String
    let path: String              // "" = an account wrapper (shown only when several sources exist)
    var name: String
    let count: Int
    let newest: Date
    var children: [FolderNode]?   // nil = leaf, so no disclosure arrow

    var selection: SidebarSelection {
        path.isEmpty ? .account(accountID) : .folder(accountID: accountID, path: path)
    }
}

struct SmartCounts: Sendable {
    var recents = 0
    var live = 0
    var screenshots = 0

    func count(_ album: SmartAlbum) -> Int {
        switch album {
        case .recents: recents
        case .live: live
        case .screenshots: screenshots
        }
    }
}

struct LibraryCounts: Sendable {
    var total = 0
    var photos = 0
    var videos = 0
    var located = 0
}

/// Library-wide data that only changes when items change (not when the user searches or switches views).
struct LibraryIndex: Sendable {
    var items: [MediaItem] = []              // visible items (Live Photo clips folded away), newest first
    var liveMap: [String: MediaItem] = [:]   // still-photo ID → motion clip
    var albums: [FolderNode] = []
    var counts = LibraryCounts()
    var smart = SmartCounts()
}

/// What the grid shows right now: the index filtered by selection/search, grouped by date.
struct ViewSnapshot: Sendable {
    var sections: [MediaSection] = []
    var flat: [MediaItem] = []
}

// MARK: - Snapshot building (runs off the main thread)

enum SnapshotBuilder {
    private struct Stat {
        var direct = 0
        var newest = Date.distantPast
        mutating func bump(_ d: Date) {
            direct += 1
            if d > newest { newest = d }
        }
    }

    /// Stage 1 — runs when items change: pair Live Photos, sort once, count, build the album tree.
    static func buildIndex(items: [MediaItem], accountNames: [String: String]) -> LibraryIndex {
        var index = LibraryIndex()
        var stats: [String: [String: Stat]] = [:]      // account → folder path → stats

        let live = LivePhotoPairing.pair(items)
        index.liveMap = live.map
        let recentCutoff = Date().addingTimeInterval(-30 * 86_400)

        var visible: [MediaItem] = []
        visible.reserveCapacity(items.count)
        for item in items {
            if live.hidden.contains(item.id) { continue }
            index.counts.total += 1
            if item.kind == .photo { index.counts.photos += 1 } else { index.counts.videos += 1 }
            if PlaceKey.isValid(item.latitude, item.longitude) { index.counts.located += 1 }
            stats[item.accountID, default: [:]][item.folder, default: Stat()].bump(item.date)
            if item.date >= recentCutoff { index.smart.recents += 1 }
            if live.map[item.id] != nil { index.smart.live += 1 }
            if item.kind == .photo && isScreenshot(item.name) { index.smart.screenshots += 1 }
            visible.append(item)
        }
        visible.sort { a, b in a.date != b.date ? a.date > b.date : a.id < b.id }
        index.items = visible
        index.albums = makeAlbums(stats: stats, accountNames: accountNames)
        return index
    }

    /// Stage 2 — runs on every selection / search / grouping change. Cheap: no sorting, no re-pairing.
    static func buildView(
        index: LibraryIndex, selection: SidebarSelection, query: SearchQuery,
        favorites: Set<String>, albumMembers: Set<String>, grouping: Grouping,
        placeCells: [String: String] = [:]
    ) -> ViewSnapshot {
        var view = ViewSnapshot()
        if case .backup = selection {
            return view
        }
        let recentCutoff: Date? = {
            if case .smart(.recents) = selection { return Date().addingTimeInterval(-30 * 86_400) }
            return nil
        }()
        let hasQuery = !query.isEmpty

        let filtered: [MediaItem]
        if case .all = selection, !hasQuery {
            filtered = index.items
        } else {
            filtered = index.items.filter { item in
                let inSelection: Bool
                switch selection {
                case .all: inSelection = true
                case .favorites: inSelection = favorites.contains(item.id)
                case .photos: inSelection = item.kind == .photo
                case .videos: inSelection = item.kind == .video
                case .places: inSelection = PlaceKey.isValid(item.latitude, item.longitude)
                case .backup: inSelection = false
                case .userAlbum, .person, .place: inSelection = albumMembers.contains(item.id)
                case .account(let id): inSelection = item.accountID == id
                case .folder(let id, let path):
                    inSelection = item.accountID == id
                        && (item.folder == path || item.folder.hasPrefix(path + "/"))
                case .smart(let album):
                    switch album {
                    case .recents: inSelection = item.date >= (recentCutoff ?? .distantFuture)
                    case .live: inSelection = index.liveMap[item.id] != nil
                    case .screenshots: inSelection = item.kind == .photo && isScreenshot(item.name)
                    }
                }
                guard inSelection else { return false }
                if !hasQuery { return true }
                let placeName = LibraryStore.resolvedPlaceName(for: item, cells: placeCells)
                return query.matches(item, isLive: index.liveMap[item.id] != nil,
                                     isFavorite: favorites.contains(item.id),
                                     placeName: placeName)
            }
        }

        // Group sequentially (already sorted newest-first) using an integer date key
        // so we only allocate section ID/title strings once per section boundary.
        let cal = Calendar.current
        let isDay = grouping == .day
        let components: Set<Calendar.Component> = isDay ? [.year, .month, .day] : [.year, .month]
        var sections: [MediaSection] = []
        var currentKey = Int.min
        var currentID = ""
        var currentTitle = ""
        var bucket: [MediaItem] = []

        func flush() {
            if !bucket.isEmpty {
                sections.append(MediaSection(id: currentID, title: currentTitle, items: bucket))
                bucket = []
            }
        }

        for item in filtered {
            let c = cal.dateComponents(components, from: item.date)
            let y = c.year ?? 0
            let m = c.month ?? 0
            let d = isDay ? (c.day ?? 0) : 0
            let key = (y &* 512) &+ (m &* 32) &+ d
            if key != currentKey {
                flush()
                currentKey = key
                currentID = isDay ? "\(y)-\(m)-\(d)" : "\(y)-\(m)"
                currentTitle = isDay
                    ? item.date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
                    : item.date.formatted(.dateTime.month(.wide).year())
            }
            bucket.append(item)
        }
        flush()

        view.sections = sections
        view.flat = filtered
        return view
    }

    private static func isScreenshot(_ name: String) -> Bool {
        name.range(of: "screenshot", options: [.anchored, .caseInsensitive]) != nil
            || name.range(of: "screen shot", options: [.anchored, .caseInsensitive]) != nil
            || name.range(of: "simulator screenshot", options: [.anchored, .caseInsensitive]) != nil
    }

    // MARK: Smart album tree

    /// Builds the sidebar tree. With one source its folders are shown directly; with several,
    /// each source becomes a parent row so identical folder names don't get confused.
    private static func makeAlbums(
        stats: [String: [String: Stat]], accountNames: [String: String]
    ) -> [FolderNode] {
        var perAccount: [(id: String, nodes: [FolderNode], total: Int)] = []
        for id in stats.keys.sorted() {
            let folderStats = stats[id] ?? [:]
            // Prefer hiding tiny folders; if that hides everything (small library), show them all.
            var nodes = makeTree(stats: folderStats, accountID: id, minCount: 5)
            if nodes.isEmpty { nodes = makeTree(stats: folderStats, accountID: id, minCount: 1) }
            if nodes.isEmpty { continue }
            perAccount.append((id, nodes, folderStats.values.reduce(0) { $0 + $1.direct }))
        }
        if perAccount.count == 1 { return perAccount[0].nodes }
        return perAccount.map { entry in
            FolderNode(id: "acct|" + entry.id, accountID: entry.id, path: "",
                       name: accountNames[entry.id] ?? "Source", count: entry.total,
                       newest: entry.nodes.map(\.newest).max() ?? .distantPast,
                       children: entry.nodes)
        }.sorted { $0.newest > $1.newest }
    }

    private static func makeTree(stats: [String: Stat], accountID: String, minCount: Int) -> [FolderNode] {
        // parent path → child paths, including every intermediate ancestor
        var children: [String: [String]] = [:]
        var known = Set<String>()
        for path in stats.keys where !path.isEmpty {
            var p = path
            while !p.isEmpty, !known.contains(p) {
                known.insert(p)
                let parent = (p as NSString).deletingLastPathComponent
                children[parent, default: []].append(p)
                p = parent
            }
        }

        func build(_ path: String) -> FolderNode {
            let kids = (children[path] ?? []).map(build)
            let own = stats[path] ?? Stat()
            let total = own.direct + kids.reduce(0) { $0 + $1.count }
            let newest = kids.reduce(own.newest) { max($0, $1.newest) }
            let visible = kids.filter { $0.count >= minCount }.sorted { $0.newest > $1.newest }
            let name = (path as NSString).lastPathComponent

            // A folder holding nothing but one sub-folder is merged: "Pictures / Camera Roll".
            if own.direct == 0, visible.count == 1, kids.count == 1 {
                var only = visible[0]
                only.name = name + " / " + only.name
                return only
            }
            return FolderNode(id: accountID + "|" + path, accountID: accountID, path: path,
                              name: name, count: total, newest: newest,
                              children: visible.isEmpty ? nil : visible)
        }

        return (children[""] ?? []).map(build)
            .filter { $0.count >= minCount }
            .sorted { $0.newest > $1.newest }
    }
}

// MARK: - Persistence

struct PersistedCatalog: Codable {
    var accounts: [Account]
    var items: [MediaItem]
    var cursors: [String: String]
    var favorites: [String]
    var userAlbums: [UserAlbum]?
    var ignoredFolders: [IgnoredFolder]?
}

// MARK: - Store

@MainActor
@Observable
final class LibraryStore {
    // UI state
    var accounts: [Account] = [] {
        didSet {
            accountsByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }
    @ObservationIgnored private var accountsByID: [String: Account] = [:]
    var selection: SidebarSelection? = .all
    var searchText = ""
    var grouping: Grouping = Grouping(rawValue: UserDefaults.standard.string(forKey: "defaultGrouping") ?? "") ?? .month
    var thumbSize: Double = {
        let saved = UserDefaults.standard.double(forKey: "defaultThumbSize")
        return saved >= 90 ? saved : 160
    }()
    var selectedID: String?                 // selection anchor
    private(set) var cursorID: String?     // item the keyboard cursor is on
    var viewerItemID: String?
    var selectedIDs: Set<String> = []
    /// +1 when the viewer moved forward, -1 backward; drives the slide direction.
    private(set) var stepDirection = 1
    var pendingDeletion: [MediaItem] = []
    var showDeleteConfirmation = false
    private(set) var peekItemID: String?
    /// While on, clicking a photo toggles it in the selection (shown with check circles).
    private(set) var selectMode = false
    var editingItemID: String?
    var operationError: String?
    var showAddSource = false
    var showOnboarding = false
    var showDuplicates = false
    var busyMessage: String?
    var busyProgress: Double?
    private(set) var isDeleting = false
    var albumPrompt: AlbumPrompt?
    private(set) var userAlbums: [UserAlbum] = []
    private(set) var duplicateGroups: [DuplicateGroup] = []
    private(set) var isScanningDuplicates = false
    private(set) var duplicateProgress: String? = nil
    var duplicateOptions = DuplicateScanOptions()
    private(set) var dismissedDuplicateGroupIDs: Set<String> = []
    @ObservationIgnored private var duplicateGeneration = 0
    @ObservationIgnored private var duplicateScanTask: Task<Void, Never>?
    private(set) var people: [Person] = []
    private(set) var hiddenPeople: [Person] = []
    private(set) var ignoredFolders: [IgnoredFolder] = []
    private(set) var placeGroups: [PlaceGroup] = []
    private(set) var placeNamesByCell: [String: String] = [:]
    private(set) var insightsStatus: String?
    private(set) var faceScanProgress: ActivityProgress?
    private(set) var placesScanProgress: ActivityProgress?
    private(set) var onlineVideoScanProgress: OnlineVideoScanProgress?
    private(set) var isOptimizingFaceData = false
    private(set) var faceOptimizationProgress: Double = 0
    private(set) var faceOptimizationStage: String?
    private(set) var lastFaceOptimizationSummary: FaceDataOptimizationSummary?
    private(set) var allProcessesPaused = false
    @ObservationIgnored private var resumeDuplicateScanAfterPause = false
    @ObservationIgnored private var resumeBackupAfterPause = false
    @ObservationIgnored private var resumeOfflineCacheAfterPause = false
    @ObservationIgnored private var peopleMembers: [String: Set<String>] = [:]
    @ObservationIgnored private var placeMembers: [String: Set<String>] = [:]
    @ObservationIgnored private var insightsTask: Task<Void, Never>?
    @ObservationIgnored private var insightsGeneration = 0
    @ObservationIgnored private var isExtractingOnlineVideoFrame = false
    @ObservationIgnored private var powerMonitor: PowerSourceMonitor?
    @ObservationIgnored private var networkObserverID: UUID?
    @ObservationIgnored private var wasNetworkConnected = NetworkMonitor.shared.isConnected
    var showAllAlbums = false
    var showAllPeople = false
    var showAllPlaces = false
    var calibratingPersonID: String?
    var selectedSettingsTab: SettingsTab = .general
    @ObservationIgnored var openSettingsWindow: (@MainActor () -> Void)?
    var backup: BackupManager { BackupManager.shared }

    func openBackupSettings() {
        selectedSettingsTab = .backup
        openSettingsWindow?()
    }

    func openDriveBackup() {
        closeViewer()
        endPeek()
        editingItemID = nil
        selection = .backup
        if let mainWin = AppUpdater.shared.mainWindow {
            mainWin.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    @ObservationIgnored var calibrationStartAtDoubts = false
    @ObservationIgnored var openViewerWithInfo = false
    @ObservationIgnored var pendingViewerSeekTime: (itemID: String, seconds: Double)?

    // Derived (rebuilt off-main)
    private(set) var sections: [MediaSection] = []
    private(set) var flat: [MediaItem] = [] {
        didSet {
            flatIndex = Dictionary(flat.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }
    /// True while the pointer is over the viewer's filmstrip, so swipe handling leaves its scrolling alone.
    @ObservationIgnored var pointerOverFilmstrip = false
    @ObservationIgnored private var flatIndex: [String: Int] = [:]   // O(1) position lookups
    private(set) var albums: [FolderNode] = []
    private(set) var smartCounts = SmartCounts()
    private(set) var counts = LibraryCounts()
    private(set) var liveMap: [String: MediaItem] = [:]
    private(set) var favorites: Set<String> = []
    private(set) var syncStates: [String: SyncState] = [:]
    private(set) var isLoaded = false

    @ObservationIgnored private var itemsByID: [String: MediaItem] = [:]
    @ObservationIgnored private var cursors: [String: String] = [:]
    @ObservationIgnored private var syncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var index = LibraryIndex()
    @ObservationIgnored private var indexGeneration = 0
    @ObservationIgnored private var viewGeneration = 0
    @ObservationIgnored private var peopleGeneration = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var autoSyncTask: Task<Void, Never>?
    @ObservationIgnored private var applyPeopleTask: Task<Void, Never>?
    @ObservationIgnored private var lastCloudSync = Date.distantPast
    @ObservationIgnored private var recentlyDeletedIDs: Set<String> = []
    @ObservationIgnored private var dirtyCatalogIDs: Set<String> = []
    @ObservationIgnored private var deletedCatalogIDs: Set<String> = []
    @ObservationIgnored private var catalogNeedsFullRewrite = false

    // MARK: Derived helpers

    /// Derived from `syncStates` (observed) rather than `syncTasks` so the UI refreshes.
    var isSyncing: Bool {
        syncStates.values.contains { state in
            if case .syncing = state { return true }
            return false
        }
    }

    var sidebarProcesses: [ActivityProgress] {
        var list: [ActivityProgress] = []
        if let busy = busyMessage {
            let pct = busyProgress.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
            list.append(ActivityProgress(
                id: "busy",
                label: busy,
                detail: "\(busy)\(pct)",
                symbol: "arrow.up.doc",
                fraction: busyProgress
            ))
        }
        if isSyncing {
            let imported = syncStates.values.reduce(0) { total, state in
                if case .syncing(let n) = state { return total + n }
                return total
            }
            list.append(ActivityProgress(
                id: "import",
                label: imported > 0 ? "Importing \(imported)" : "Syncing…",
                detail: imported > 0 ? "Importing from sources (\(imported) items found)" : "Syncing sources…",
                symbol: "arrow.triangle.2.circlepath",
                fraction: nil
            ))
        }
        if let faceScanProgress {
            list.append(faceScanProgress)
        }
        if let placesScanProgress {
            list.append(placesScanProgress)
        }
        if let video = onlineVideoScanProgress, !video.isFinished {
            let label: String
            let detail: String
            let symbol: String
            if video.isPaused {
                label = "Paused \(video.completed)/\(video.total)"
                switch video.pauseReason {
                case .waitingForCharger:
                    detail = "Online video face scan paused until Mac is charging (\(video.completed)/\(video.total))"
                    symbol = "bolt.slash"
                case .pausedAll:
                    detail = "Online video face scan paused (\(video.completed)/\(video.total))"
                    symbol = "pause.circle"
                case .videoPlayback, nil:
                    detail = "Online video face scan paused while playing video (\(video.completed)/\(video.total))"
                    symbol = "video"
                }
            } else {
                label = "Videos \(video.completed)/\(video.total)"
                detail = "Scanning online videos for faces (\(video.completed) of \(video.total))"
                symbol = "video"
            }
            list.append(ActivityProgress(
                id: "onlineVideos",
                label: label,
                detail: detail,
                symbol: symbol,
                fraction: video.fraction
            ))
        }
        if isOptimizingFaceData {
            list.append(ActivityProgress(
                id: "faceOptimization",
                label: "Optimising faces \(Int((faceOptimizationProgress * 100).rounded()))%",
                detail: faceOptimizationStage ?? "Optimising face database…",
                symbol: "sparkles",
                fraction: faceOptimizationProgress
            ))
        }
        if isScanningDuplicates {
            list.append(ActivityProgress(
                id: "duplicates",
                label: "Duplicates…",
                detail: duplicateProgress ?? "Scanning library for duplicates…",
                symbol: "square.on.square",
                fraction: nil
            ))
        }
        if let backupProgress = backup.sidebarProgress {
            list.append(backupProgress)
        }
        if let offlineCacheProgress = backup.offlineCacheSidebarProgress {
            list.append(offlineCacheProgress)
        }
        return list
    }

    var sidebarProgress: ActivityProgress? {
        sidebarProcesses.first
    }

    var viewerItem: MediaItem? { viewerItemID.flatMap { itemsByID[$0] } }

    /// The motion clip paired with a still photo, if it is a Live Photo.
    func liveVideo(for item: MediaItem) -> MediaItem? { liveMap[item.id] }

    func item(withID id: String) -> MediaItem? { itemsByID[id] }

    func account(for item: MediaItem) -> Account? {
        accountsByID[item.accountID]
    }

    nonisolated static func resolvedPlaceName(for item: MediaItem, cells: [String: String]) -> String? {
        if PlaceKey.isValid(item.latitude, item.longitude),
           let lat = item.latitude, let lon = item.longitude {
            let cellName = cells[PlaceKey.cell(lat, lon)]
            if let cellName, !cellName.isEmpty {
                return cellName
            }
        }
        if let localName = item.locationName, !localName.isEmpty {
            return localName
        }
        return nil
    }

    func placeName(for item: MediaItem) -> String? {
        Self.resolvedPlaceName(for: item, cells: placeNamesByCell)
    }

    var title: String {
        switch selection ?? .all {
        case .all: "All Items"
        case .favorites: "Favorites"
        case .photos: "Photos"
        case .videos: "Videos"
        case .places: "Places"
        case .backup: "Drive Backup"
        case .userAlbum(let id): userAlbums.first { $0.id == id }?.name ?? "Album"
        case .person(let id): people.first { $0.id == id }.map(displayName) ?? "Person"
        case .place(let name): name
        case .smart(let album): album.title
        case .account(let id): accountsByID[id]?.displayName ?? "Source"
        case .folder(_, let path): path.isEmpty ? "Top level" : (path as NSString).lastPathComponent
        }
    }

    // MARK: Loading & persistence

    func load() async {
        guard !isLoaded else { return }
        let persisted = await Task.detached(priority: .userInitiated) { CatalogStore.read() }.value
        if let p = persisted {
            accounts = p.accounts
            itemsByID = Dictionary(p.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            cursors = p.cursors
            favorites = Set(p.favorites)
            userAlbums = p.userAlbums ?? []
            ignoredFolders = p.ignoredFolders ?? []
        }
        isLoaded = true
        if powerMonitor == nil {
            powerMonitor = PowerSourceMonitor { [weak self] in
                self?.handleOnlineVideoChargingStateChanged()
                self?.backup.handlePowerSourceChanged()
            }
        }
        if networkObserverID == nil {
            wasNetworkConnected = NetworkMonitor.shared.isConnected
            networkObserverID = NetworkMonitor.shared.addObserver { [weak self] in
                guard let self else { return }
                let nowConnected = NetworkMonitor.shared.isConnected
                let reconnected = !self.wasNetworkConnected && nowConnected
                self.wasNetworkConnected = nowConnected
                self.backup.handleNetworkStateChanged()
                if reconnected {
                    self.syncIfStale()
                }
            }
        }
        ShareExport.cleanStaging()
        rebuild()
        syncAll()
        startAutoSync()
        Task.detached(priority: .background) { await CacheManager.trimThumbnails() }
    }

    // MARK: Auto refresh

    var hasActiveProcesses: Bool {
        isSyncing
            || insightsTask != nil
            || faceScanProgress != nil
            || placesScanProgress != nil
            || (onlineVideoScanProgress != nil && !(onlineVideoScanProgress?.isFinished ?? true))
            || isScanningDuplicates
            || backup.state.isBusy
            || backup.offlineCacheState == .caching
    }

    func togglePauseAllProcesses() {
        if allProcessesPaused {
            resumeAllProcesses()
        } else {
            pauseAllProcesses()
        }
    }

    func pauseAllProcesses() {
        guard !allProcessesPaused else { return }
        allProcessesPaused = true
        backup.globalPauseActive = true

        // 1. Cancel all active sync tasks and mark syncing states idle.
        for (_, task) in syncTasks { task.cancel() }
        syncTasks.removeAll()
        for (id, state) in syncStates {
            if case .syncing = state {
                syncStates[id] = .idle
            }
        }

        // 2. Pause insights (face scan, places scan, online video scan).
        insightsGeneration += 1
        insightsTask?.cancel()
        insightsTask = nil
        isExtractingOnlineVideoFrame = false
        insightsStatus = nil
        faceScanProgress = nil
        placesScanProgress = nil
        if var video = onlineVideoScanProgress, !video.isFinished {
            video.isPaused = true
            video.pauseReason = .pausedAll
            onlineVideoScanProgress = video
        }

        // 3. Cancel active duplicate scan and remember to resume it.
        if isScanningDuplicates {
            resumeDuplicateScanAfterPause = true
            duplicateGeneration += 1
            duplicateScanTask?.cancel()
            duplicateScanTask = nil
            isScanningDuplicates = false
            duplicateProgress = nil
        } else {
            resumeDuplicateScanAfterPause = false
        }

        // 4. Pause drive backup if actively scanning or copying.
        if backup.state.isBusy {
            resumeBackupAfterPause = true
            backup.pauseBackup(reason: .user)
        } else {
            resumeBackupAfterPause = false
        }

        // 5. Pause offline pre-cache if actively downloading.
        if backup.offlineCacheState == .caching {
            resumeOfflineCacheAfterPause = true
            backup.pauseOfflineCaching()
        } else {
            resumeOfflineCacheAfterPause = false
        }
    }

    func resumeAllProcesses() {
        guard allProcessesPaused else { return }
        allProcessesPaused = false
        backup.globalPauseActive = false

        let shouldResumeDuplicates = resumeDuplicateScanAfterPause
        let shouldResumeBackup = resumeBackupAfterPause
        let shouldResumeOfflineCache = resumeOfflineCacheAfterPause
        resumeDuplicateScanAfterPause = false
        resumeBackupAfterPause = false
        resumeOfflineCacheAfterPause = false

        if !accounts.isEmpty {
            syncCloudSources()
        }
        restartInsights()

        if shouldResumeDuplicates {
            scanDuplicates()
        }
        if shouldResumeBackup && backup.isDriveConnected {
            backup.startOrResumeBackup()
        } else if shouldResumeOfflineCache && !backup.isDriveConnected && backup.config.offlineCacheLimitMB > 0 {
            backup.startOfflineCaching(userInitiated: false)
        } else if backup.hasDestination {
            backup.scanForChanges(force: false, autoStartAfterScan: true)
        }
    }

    /// Picks up new photos (e.g. phone camera uploads) without the user pressing Sync.
    /// Cheap enough to repeat: EXIF results are cached and online-only placeholders aren't read.
    func syncCloudSources() {
        guard !allProcessesPaused else { return }
        lastCloudSync = .now
        let net = NetworkMonitor.shared
        let avoidMetered = backup.config.pauseOnLowDataOrHotspot && net.isMeteredOrConstrained
        for a in accounts {
            if a.kind != .local && (!net.isConnected || avoidMetered) {
                continue
            }
            sync(a)
        }
    }

    func syncIfStale() {
        guard !allProcessesPaused else { return }
        if Date.now.timeIntervalSince(lastCloudSync) > 120 { syncCloudSources() }
    }

    private var shouldAllowBackgroundAutoSync: Bool {
        AppActivationPolicy.shouldKeepRunningOnClose
            || backup.config.autoBackupOnChanges
            || backup.config.offlineCacheLimitMB > 0
    }

    private func startAutoSync() {
        guard autoSyncTask == nil else { return }
        autoSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                let minutes = UserDefaults.standard.object(forKey: "autoSyncMinutes") as? Int ?? 5
                try? await Task.sleep(nanoseconds: UInt64(max(minutes, 1)) * 60_000_000_000)
                guard let self else { return }
                guard minutes > 0 else { continue }                           // 0 = Never
                guard !self.allProcessesPaused else { continue }
                guard !self.isSyncing else { continue }
                if NSApp.isActive || self.shouldAllowBackgroundAutoSync {
                    self.syncCloudSources()
                }
            }
        }
    }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.saveTask = nil
            let accounts = self.accounts
            let cursors = self.cursors
            let favorites = Array(self.favorites)
            let userAlbums = self.userAlbums
            let ignored = self.ignoredFolders.isEmpty ? nil : self.ignoredFolders

            let fullRewrite = self.catalogNeedsFullRewrite
            let dirtyIDs = self.dirtyCatalogIDs
            let deletedIDs = self.deletedCatalogIDs
            self.catalogNeedsFullRewrite = false
            self.dirtyCatalogIDs.removeAll()
            self.deletedCatalogIDs.removeAll()

            let delta: CatalogDelta
            if fullRewrite {
                delta = CatalogDelta(fullRewriteItems: Array(self.itemsByID.values))
            } else {
                let upserts = dirtyIDs.compactMap { self.itemsByID[$0] }
                delta = CatalogDelta(upsertedItems: upserts, deletedItemIDs: Array(deletedIDs))
            }

            let ok = await Task.detached(priority: .utility) {
                do {
                    try CatalogStore.writeIncremental(
                        accounts: accounts,
                        cursors: cursors,
                        favorites: favorites,
                        userAlbums: userAlbums,
                        ignoredFolders: ignored,
                        delta: delta
                    )
                    return true
                } catch {
                    return false
                }
            }.value
            if !ok {
                self.catalogNeedsFullRewrite = true
            }
        }
    }

    // MARK: Rebuild

    private func scheduleRebuild() {
        guard rebuildTask == nil else { return }
        // Re-indexing a big library is the costly step, so back off while a sync streams batches in.
        let delay: UInt64 = isSyncing ? 1_500_000_000 : 300_000_000
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            self?.rebuildTask = nil
            self?.rebuild()
        }
    }

    /// Items changed: recompute the library-wide index (Live Photo pairs, albums, counts), then the view.
    func rebuild(refreshInsightsNow: Bool = false) {
        indexGeneration += 1
        let gen = indexGeneration
        let ignored = self.ignoredFolders
        let items = ignored.isEmpty
            ? Array(itemsByID.values)
            : itemsByID.values.filter { item in !ignored.contains { $0.matches(item) } }
        backup.libraryDidUpdate(items: items, accounts: accounts, isSyncing: isSyncing)
        let names = Dictionary(accounts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })

        Task { @MainActor [weak self] in
            let index = await Task.detached(priority: .userInitiated) {
                SnapshotBuilder.buildIndex(items: items, accountNames: names)
            }.value
            guard let self, self.indexGeneration == gen else { return }
            self.index = index
            self.counts = index.counts
            self.smartCounts = index.smart
            self.albums = index.albums
            self.liveMap = index.liveMap
            self.refilter()
            if refreshInsightsNow {
                await self.applyPeople()
                await self.applyPlaces()
            } else {
                self.scheduleInsights()
            }
        }
    }

    /// Selection, search, grouping or favorites changed: re-filter the existing index only.
    func refilter() {
        viewGeneration += 1
        let gen = viewGeneration
        let index = self.index
        let selection = self.selection ?? .all
        let query = SearchQuery.parse(searchText)
        let favorites = self.favorites
        var members = Set<String>()
        if case .userAlbum(let id) = selection, let album = userAlbums.first(where: { $0.id == id }) {
            members = Set(album.itemIDs)
        } else if case .person(let id) = selection {
            members = peopleMembers[id] ?? []
        } else if case .place(let name) = selection {
            members = placeMembers[name] ?? []
        }
        let grouping = self.grouping
        let placeCells = self.placeNamesByCell

        Task { @MainActor [weak self] in
            let view = await Task.detached(priority: .userInitiated) {
                SnapshotBuilder.buildView(
                    index: index, selection: selection, query: query,
                    favorites: favorites, albumMembers: members, grouping: grouping,
                    placeCells: placeCells)
            }.value
            guard let self, self.viewGeneration == gen else { return }
            // Animate small changes only; re-animating thousands of cells would stutter.
            let small = !self.flat.isEmpty && abs(view.flat.count - self.flat.count) <= 24
                && view.flat.count < 2_000
            if small {
                withAnimation(.fluid) {
                    self.sections = view.sections
                    self.flat = view.flat
                }
            } else {
                self.sections = view.sections
                self.flat = view.flat
            }
        }
    }

    /// Debounced so typing in the search field doesn't re-filter on every keystroke.
    func searchChanged() {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.refilter()
        }
    }

    // MARK: Sources

    func addSource(_ kind: ProviderKind) async throws {
        let account = try await Providers.make(kind).connect()
        if let i = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[i] = account
        } else {
            accounts.append(account)
        }
        scheduleSave()
        sync(account)
    }

    /// One-click add of a folder already kept by the OneDrive / Google Drive / Dropbox / iCloud app.
    func addDetectedFolder(_ folder: DetectedFolder) {
        let account = LocalFolderProvider.makeAccount(url: folder.url, name: folder.name)
        if let i = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[i] = account
        } else {
            accounts.append(account)
        }
        scheduleSave()
        sync(account)
    }

    func removeSource(_ account: Account) async {
        syncTasks[account.id]?.cancel()
        syncTasks[account.id] = nil
        await Providers.make(account.kind).disconnect(account: account)
        accounts.removeAll { $0.id == account.id }
        itemsByID = itemsByID.filter { $0.value.accountID != account.id }
        catalogNeedsFullRewrite = true
        dirtyCatalogIDs.removeAll()
        deletedCatalogIDs.removeAll()
        cursors[account.id] = nil
        syncStates[account.id] = nil
        ignoredFolders.removeAll { $0.accountID == account.id }
        if case .account(let id)? = selection, id == account.id { selection = .all }
        if case .folder(let id, _)? = selection, id == account.id { selection = .all }
        rebuild()
        scheduleSave()
    }

    // MARK: Sync

    func syncAll() {
        lastCloudSync = .now
        for a in accounts { sync(a) }
    }

    func sync(_ account: Account) {
        guard syncTasks[account.id] == nil else { return }
        syncStates[account.id] = .syncing(0)
        let cursor = cursors[account.id]
        let accountID = account.id
        let emit: SyncEmit = { @MainActor [weak self] batch in
            self?.apply(batch, accountID: accountID)
        }

        syncTasks[account.id] = Task { [weak self] in
            let provider = Providers.make(account.kind)
            do {
                let outcome = try await provider.sync(account: account, cursor: cursor, emit: emit)
                self?.finishSync(account, outcome: outcome)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    self?.syncTasks[account.id] = nil
                    self?.syncStates[account.id] = .idle
                } else {
                    self?.failSync(account, error: error)
                }
            }
        }
    }

    private func apply(_ batch: SyncBatch, accountID: String) {
        for item in batch.upserts where !recentlyDeletedIDs.contains(item.id) {
            itemsByID[item.id] = item
            dirtyCatalogIDs.insert(item.id)
            deletedCatalogIDs.remove(item.id)
        }
        for rid in batch.deletedRemoteIDs {
            let id = MediaItem.makeID(accountID: accountID, remoteID: rid)
            if itemsByID.removeValue(forKey: id) != nil {
                deletedCatalogIDs.insert(id)
                dirtyCatalogIDs.remove(id)
            }
        }
        if !batch.deletedPathPrefixes.isEmpty {
            let prefixes = batch.deletedPathPrefixes
            var kept: [String: MediaItem] = [:]
            kept.reserveCapacity(itemsByID.count)
            for (id, item) in itemsByID {
                if item.accountID == accountID &&
                    prefixes.contains(where: { item.remoteID == $0 || item.remoteID.hasPrefix($0 + "/") }) {
                    deletedCatalogIDs.insert(id)
                    dirtyCatalogIDs.remove(id)
                } else {
                    kept[id] = item
                }
            }
            itemsByID = kept
        }
        if case .syncing(let n)? = syncStates[accountID] {
            syncStates[accountID] = .syncing(n + batch.upserts.count)
        }
        scheduleRebuild()
        scheduleSave()
    }

    private func finishSync(_ account: Account, outcome: SyncOutcome) {
        cursors[account.id] = outcome.cursor
        if let keep = outcome.authoritativeRemoteIDs {
            var kept: [String: MediaItem] = [:]
            kept.reserveCapacity(itemsByID.count)
            for (id, item) in itemsByID {
                if item.accountID == account.id && !keep.contains(item.remoteID) {
                    deletedCatalogIDs.insert(id)
                    dirtyCatalogIDs.remove(id)
                } else {
                    kept[id] = item
                }
            }
            itemsByID = kept
        }
        syncTasks[account.id] = nil
        syncStates[account.id] = .done(.now)
        rebuild()
        scheduleSave()
    }

    private func failSync(_ account: Account, error: Error) {
        syncTasks[account.id] = nil
        // An expired change token (HTTP 410) means "start over".
        if case GalleryError.http(410, _) = error {
            cursors[account.id] = nil
            sync(account)
            return
        }
        syncStates[account.id] = .failed(error.localizedDescription)
        rebuild()
    }

    // MARK: Favorites, viewer, zoom

    func toggleFavorite(_ item: MediaItem) {
        if favorites.contains(item.id) { favorites.remove(item.id) } else { favorites.insert(item.id) }
        if selection == .favorites { refilter() }
        scheduleSave()
    }

    func openViewer(_ item: MediaItem, showInfo: Bool = false, seekTime: Double? = nil) {
        peekItemID = nil
        cursorID = item.id
        selectedID = item.id
        selectedIDs = [item.id]
        openViewerWithInfo = showInfo
        pendingViewerSeekTime = seekTime.map { (item.id, max(0, $0)) }
        viewerItemID = item.id
    }

    func closeViewer() {
        openViewerWithInfo = false
        pendingViewerSeekTime = nil
        viewerItemID = nil
    }

    func neighbor(of item: MediaItem, delta: Int) -> MediaItem? {
        guard let i = flatIndex[item.id] else { return nil }
        let j = i + delta
        return flat.indices.contains(j) ? flat[j] : nil
    }

    /// Jumps straight to an item (filmstrip click).
    func jumpViewer(to item: MediaItem) {
        guard let from = viewerItemID.flatMap({ flatIndex[$0] }), let to = flatIndex[item.id], from != to else { return }
        stepDirection = to > from ? 1 : -1
        withAnimation(.fluid) {
            viewerItemID = item.id
            selectedID = item.id
            selectedIDs = [item.id]
        }
    }

    func stepViewer(_ delta: Int) {
        guard let id = viewerItemID, let i = flatIndex[id] else { return }
        let j = i + delta
        guard flat.indices.contains(j) else { return }
        stepDirection = delta >= 0 ? 1 : -1
        withAnimation(.fluid) {
            viewerItemID = flat[j].id
            selectedID = flat[j].id
            selectedIDs = [flat[j].id]
        }
    }

    // MARK: Selection

    var editingItem: MediaItem? { editingItemID.flatMap { itemsByID[$0] } }

    /// Plain click selects one; ⌘ toggles; ⇧ extends from the anchor.
    func select(_ item: MediaItem, extend: Bool = false, range: Bool = false) {
        if range, let anchor = selectedID,
           let a = flatIndex[anchor], let b = flatIndex[item.id] {
            let ids = flat[min(a, b)...max(a, b)].map(\.id)
            selectedIDs.formUnion(ids)
        } else if extend {
            if selectedIDs.contains(item.id) { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
            selectedID = item.id
        } else {
            selectedIDs = [item.id]
            selectedID = item.id
        }
        cursorID = item.id
    }

    /// Arrow-key navigation. `step` is ±1 for left/right and ±columns for up/down; `extend` (⇧) grows the
    /// selection from the anchor to the new position instead of moving it.
    func moveCursor(by step: Int, extend: Bool) {
        guard !flat.isEmpty else { return }
        let current = cursorID.flatMap { flatIndex[$0] } ?? selectedID.flatMap { flatIndex[$0] }
        let target = min(max((current ?? (step > 0 ? -1 : flat.count)) + step, 0), flat.count - 1)
        applyCursorTarget(flat[target], extend: extend, anchorFallback: current)
    }

    func setSectionsForTesting(_ newSections: [MediaSection]) {
        sections = newSections
        flat = newSections.flatMap(\.items)
    }

    /// Section-aware vertical arrow navigation so Up/Down stays aligned to visual grid columns across section breaks.
    func moveCursorVertically(direction: Int, columns: Int, extend: Bool) {
        guard !flat.isEmpty, columns > 0 else { return }
        let dir = direction >= 0 ? 1 : -1

        guard let currentID = cursorID ?? selectedID else {
            let target = dir > 0 ? flat[0] : flat[flat.count - 1]
            applyCursorTarget(target, extend: extend, anchorFallback: nil)
            return
        }

        var foundSection: Int?
        var foundIndex: Int?
        for (sIdx, sec) in sections.enumerated() {
            if let idx = sec.items.firstIndex(where: { $0.id == currentID }) {
                foundSection = sIdx
                foundIndex = idx
                break
            }
        }

        guard let sIdx = foundSection, let iIdx = foundIndex else {
            moveCursor(by: dir * columns, extend: extend)
            return
        }

        let row = iIdx / columns
        let col = iIdx % columns
        let targetItem: MediaItem

        if dir > 0 {
            let nextRowStart = (row + 1) * columns
            let currentItems = sections[sIdx].items
            if nextRowStart < currentItems.count {
                let targetIdx = min(nextRowStart + col, currentItems.count - 1)
                targetItem = currentItems[targetIdx]
            } else if sIdx + 1 < sections.count {
                let nextItems = sections[sIdx + 1].items
                let targetIdx = min(col, nextItems.count - 1)
                targetItem = nextItems[targetIdx]
            } else {
                return
            }
        } else {
            if row > 0 {
                let prevRowStart = (row - 1) * columns
                targetItem = sections[sIdx].items[prevRowStart + col]
            } else if sIdx - 1 >= 0 {
                let prevItems = sections[sIdx - 1].items
                let lastRow = (prevItems.count - 1) / columns
                let prevRowStart = lastRow * columns
                let targetIdx = min(prevRowStart + col, prevItems.count - 1)
                targetItem = prevItems[targetIdx]
            } else {
                return
            }
        }

        applyCursorTarget(targetItem, extend: extend, anchorFallback: flatIndex[currentID])
    }

    private func applyCursorTarget(_ item: MediaItem, extend: Bool, anchorFallback: Int?) {
        cursorID = item.id
        if extend,
           let target = flatIndex[item.id],
           let anchor = selectedID.flatMap({ flatIndex[$0] }) ?? anchorFallback {
            selectedIDs = Set(flat[min(anchor, target)...max(anchor, target)].map(\.id))
            if selectedID == nil { selectedID = flat[anchor].id }
        } else {
            selectedIDs = [item.id]
            selectedID = item.id
        }
    }

    /// Marquee selection: replaces the selection with `ids` (or adds to `base` when ⌘/⇧ is held).
    func setSelection(_ ids: Set<String>, keeping base: Set<String> = []) {
        selectedIDs = base.union(ids)
        if let first = ids.first, selectedID == nil || !selectedIDs.contains(selectedID!) { selectedID = first }
    }

    // MARK: Peek (Space bar / Force Touch)

    var peekItem: MediaItem? { peekItemID.flatMap { itemsByID[$0] } }

    func peek(_ item: MediaItem) {
        cursorID = item.id
        if !selectedIDs.contains(item.id) { selectedIDs = [item.id]; selectedID = item.id }
        withAnimation(.fluid) { peekItemID = item.id }
    }

    func togglePeek() {
        if peekItemID != nil { endPeek(); return }
        if let id = cursorID ?? selectedID, let item = itemsByID[id] { peek(item) }
    }

    func endPeek() {
        guard peekItemID != nil else { return }
        withAnimation(.fluid) { peekItemID = nil }
    }

    /// Arrow keys while peeking move to the neighbouring photo.
    func movePeek(by step: Int) {
        moveCursor(by: step, extend: false)
        if let id = cursorID { withAnimation(.fluid) { peekItemID = id } }
    }

    func movePeekVertically(direction: Int, columns: Int) {
        moveCursorVertically(direction: direction, columns: columns, extend: false)
        if let id = cursorID { withAnimation(.fluid) { peekItemID = id } }
    }

    func openCursor() {
        if let id = cursorID ?? selectedID, let item = itemsByID[id] { openViewer(item) }
    }

    func toggleSelectMode() {
        withAnimation(.fluid) {
            selectMode.toggle()
            if !selectMode { selectedIDs = [] }
        }
    }

    func selectAll() { selectedIDs = Set(flat.map(\.id)) }
    func clearSelection() { selectedIDs = [] }

    var selectedItems: [MediaItem] {
        guard !selectedIDs.isEmpty else { return [] }
        if selectedIDs.count == 1, let id = selectedIDs.first, let idx = flatIndex[id] {
            return [flat[idx]]
        }
        if selectedIDs.count * 4 < flat.count {
            return selectedIDs.compactMap { flatIndex[$0] }.sorted().map { flat[$0] }
        }
        return flat.filter { selectedIDs.contains($0.id) }
    }

    /// Right-clicking a selected item acts on the whole selection; otherwise just that item.
    func targets(for item: MediaItem) -> [MediaItem] {
        selectedIDs.contains(item.id) ? selectedItems : [item]
    }

    // MARK: Albums

    struct AlbumPrompt: Identifiable {
        enum Mode { case create(addingIDs: [String]), rename(id: String), person(id: String) }
        let id = UUID()
        let mode: Mode
        var initialName: String
    }

    func promptNewAlbum(adding items: [MediaItem] = []) {
        albumPrompt = AlbumPrompt(mode: .create(addingIDs: items.map(\.id)), initialName: "")
    }

    func promptRename(_ album: UserAlbum) {
        albumPrompt = AlbumPrompt(mode: .rename(id: album.id), initialName: album.name)
    }

    func commit(_ prompt: AlbumPrompt, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        switch prompt.mode {
        case .create(let ids):
            let album = UserAlbum(name: trimmed, itemIDs: ids)
            withAnimation(.fluid) { userAlbums.append(album) }
            selection = .userAlbum(album.id)
        case .rename(let id):
            if let i = userAlbums.firstIndex(where: { $0.id == id }) { userAlbums[i].name = trimmed }
        case .person(let id):
            Task { await renamePerson(id, to: trimmed) }
            return
        }
        scheduleSave()
    }

    func deleteAlbum(_ album: UserAlbum) {
        withAnimation(.fluid) { userAlbums.removeAll { $0.id == album.id } }
        if selection == .userAlbum(album.id) { selection = .all }
        scheduleSave()
    }

    func add(_ items: [MediaItem], to album: UserAlbum) { add(ids: items.map(\.id), to: album.id) }

    func add(ids: [String], to albumID: String) {
        guard let i = userAlbums.firstIndex(where: { $0.id == albumID }) else { return }
        let existing = Set(userAlbums[i].itemIDs)
        let fresh = ids.filter { !existing.contains($0) && itemsByID[$0] != nil }
        guard !fresh.isEmpty else { return }
        userAlbums[i].itemIDs.append(contentsOf: fresh)
        if selection == .userAlbum(albumID) { refilter() }
        scheduleSave()
    }

    func remove(_ items: [MediaItem], from albumID: String) {
        guard let i = userAlbums.firstIndex(where: { $0.id == albumID }) else { return }
        let gone = Set(items.map(\.id))
        userAlbums[i].itemIDs.removeAll { gone.contains($0) }
        selectedIDs.subtract(gone)
        refilter()
        scheduleSave()
    }

    // MARK: People & places

    var allPhotoIDs: Set<String> { Set(index.items.map(\.id)) }

    var calibratingPerson: Person? {
        calibratingPersonID.flatMap { id in people.first { $0.id == id } }
    }

    func person(withID id: String) -> Person? {
        people.first { $0.id == id }
    }

    func peopleInItem(_ item: MediaItem) -> [Person] {
        people.filter { peopleMembers[$0.id]?.contains(item.id) == true }
    }

    func facePreviews(for item: MediaItem) async -> [ItemFacePreview] {
        await InsightsEngine.shared.facesInItem(item.id, currentPeople: people)
    }

    func displayName(_ person: Person) -> String {
        if let n = person.name { return n }
        if let i = people.firstIndex(where: { $0.id == person.id }) { return "Person \(i + 1)" }
        if let hi = hiddenPeople.firstIndex(where: { $0.id == person.id }) { return "Hidden Person \(hi + 1)" }
        return "Person"
    }

    func openCalibration(for person: Person, startAtDoubts: Bool = false) {
        calibrationStartAtDoubts = startAtDoubts || !person.doubts.isEmpty
        calibratingPersonID = person.id
    }

    func hidePerson(_ person: Person) async {
        peopleGeneration += 1
        if let idx = people.firstIndex(where: { $0.id == person.id }) {
            let removed = people.remove(at: idx)
            if !hiddenPeople.contains(where: { $0.id == removed.id }) {
                hiddenPeople.append(removed)
            }
        } else if !hiddenPeople.contains(where: { $0.id == person.id }) {
            hiddenPeople.append(person)
        }
        peopleMembers[person.id] = nil
        if selection == .person(person.id) { selection = .all }
        if calibratingPersonID == person.id { calibratingPersonID = nil }
        await InsightsEngine.shared.hidePerson(person.id)
        scheduleApplyPeople()
    }

    func unhidePerson(_ personID: String) async {
        peopleGeneration += 1
        let target = hiddenPeople.first { $0.id == personID }
        if let idx = hiddenPeople.firstIndex(where: { $0.id == personID }) {
            let restored = hiddenPeople.remove(at: idx)
            if !people.contains(where: { $0.id == restored.id }) {
                people.append(restored)
                peopleMembers[restored.id] = Set(restored.itemIDs)
            }
        }
        await InsightsEngine.shared.unhidePerson(personID, memberFaceIDs: target?.members.map(\.faceID) ?? [])
        scheduleApplyPeople()
    }

    func unhideAllPeople() async {
        peopleGeneration += 1
        let restored = hiddenPeople
        hiddenPeople = []
        for p in restored where !people.contains(where: { $0.id == p.id }) {
            people.append(p)
            peopleMembers[p.id] = Set(p.itemIDs)
        }
        await InsightsEngine.shared.unhideAllPeople()
        scheduleApplyPeople()
    }

    // MARK: Ignored Folders

    func folderDisplayName(for item: MediaItem) -> String {
        item.folder.isEmpty ? "Top level" : (item.folder as NSString).lastPathComponent
    }

    func hiddenItemCount(in folder: IgnoredFolder) -> Int {
        itemsByID.values.reduce(0) { $0 + (folder.matches($1) ? 1 : 0) }
    }

    func ignoreFolder(for item: MediaItem) {
        ignoreFolder(accountID: item.accountID, path: item.folder)
    }

    func ignoreFolder(accountID: String, path: String) {
        let folder = IgnoredFolder(accountID: accountID, path: path)
        guard !ignoredFolders.contains(where: { $0.id == folder.id }) else { return }
        ignoredFolders.append(folder)

        if case .folder(let sid, let spath)? = selection,
           sid == accountID,
           (path.isEmpty ? spath.isEmpty : (spath == path || spath.hasPrefix(path + "/"))) {
            selection = .all
        }

        if let vid = viewerItemID, let vItem = itemsByID[vid], folder.matches(vItem) {
            viewerItemID = nextSurvivingItemID(from: vItem, excluding: folder)
            selectedID = viewerItemID
            cursorID = viewerItemID
            selectedIDs = viewerItemID.map { [$0] } ?? []
        }
        if let pid = peekItemID, let pItem = itemsByID[pid], folder.matches(pItem) {
            peekItemID = nextSurvivingItemID(from: pItem, excluding: folder)
        }
        if let eid = editingItemID, let eItem = itemsByID[eid], folder.matches(eItem) {
            editingItemID = nil
        }
        if let sid = selectedID, let sItem = itemsByID[sid], folder.matches(sItem) {
            selectedID = nil
        }
        if let cid = cursorID, let cItem = itemsByID[cid], folder.matches(cItem) {
            cursorID = nil
        }
        selectedIDs = selectedIDs.filter { id in
            guard let item = itemsByID[id] else { return false }
            return !folder.matches(item)
        }

        rebuild(refreshInsightsNow: true)
        scheduleSave()
    }

    func unignoreFolder(_ folder: IgnoredFolder) {
        let before = ignoredFolders.count
        ignoredFolders.removeAll { $0.id == folder.id }
        guard ignoredFolders.count != before else { return }
        rebuild(refreshInsightsNow: true)
        scheduleSave()
    }

    func unignoreAllFolders() {
        guard !ignoredFolders.isEmpty else { return }
        ignoredFolders.removeAll()
        rebuild(refreshInsightsNow: true)
        scheduleSave()
    }

    private func nextSurvivingItemID(from item: MediaItem, excluding folder: IgnoredFolder) -> String? {
        var d = 1
        while d < flat.count {
            if let n = neighbor(of: item, delta: d), !folder.matches(n) { return n.id }
            if let p = neighbor(of: item, delta: -d), !folder.matches(p) { return p.id }
            d += 1
        }
        return nil
    }

    func promptRename(_ person: Person) {
        albumPrompt = AlbumPrompt(mode: .person(id: person.id), initialName: person.name ?? "")
    }

    func renamePerson(_ id: String, to name: String) async {
        await InsightsEngine.shared.rename(id, to: name)
        if let i = people.firstIndex(where: { $0.id == id }) { people[i].name = name }
    }

    func mergePerson(_ person: Person, into target: Person) async {
        let sourceSeeds = Self.coreSeedFaceIDs(for: person)
        let targetSeeds = Self.coreSeedFaceIDs(for: target)
        await InsightsEngine.shared.merge(
            person.id,
            into: target.id,
            sourceSeedFaceIDs: sourceSeeds,
            targetSeedFaceIDs: targetSeeds
        )
        if selection == .person(person.id) { selection = .person(target.id) }
        if calibratingPersonID == person.id { calibratingPersonID = target.id }
        await applyPeople()
    }

    private static func coreSeedFaceIDs(for person: Person) -> [String] {
        guard person.calibration.confirmedFaceIDs.isEmpty else { return [] }
        let rejected = Set(person.calibration.rejectedFaceIDs)
        let tightCore = person.members
            .filter { !rejected.contains($0.faceID) && $0.distance <= 0.36 }
            .sorted { a, b in
                if a.distance != b.distance { return a.distance < b.distance }
                return a.quality > b.quality
            }
        let chosen = (tightCore.isEmpty ? person.members.filter { !rejected.contains($0.faceID) } : tightCore)
            .prefix(6)
            .map(\.faceID)
        var ids = Array(chosen)
        if !rejected.contains(person.id), !ids.contains(person.id) {
            ids.insert(person.id, at: 0)
        }
        return ids
    }

    func confirmFace(_ faceID: String, for personID: String) async {
        await confirmFaces([faceID], for: personID)
    }

    func confirmFaces(_ faceIDs: [String], for personID: String) async {
        guard !faceIDs.isEmpty else { return }
        applyPeopleTask?.cancel()
        optimisticallyConfirmFaces(faceIDs, for: personID)
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.confirmFacesAndRecalibrate(
            faceIDs,
            for: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID {
            scheduleApplyPeople()
        }
    }

    func rejectFace(_ faceID: String, from personID: String) async {
        await rejectFaces([faceID], from: personID)
    }

    func rejectFaces(_ faceIDs: [String], from personID: String) async {
        guard !faceIDs.isEmpty else { return }
        applyPeopleTask?.cancel()
        let dropSet = Set(faceIDs)
        var survivorID: String?
        if let person = person(withID: personID),
           person.calibration.confirmedFaceIDs.isEmpty,
           dropSet.contains(personID),
           let survivor = person.members.first(where: { !dropSet.contains($0.faceID) }) {
            survivorID = survivor.faceID
        }
        optimisticallyRejectFaces(faceIDs, from: personID)
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.rejectFacesAndRecalibrate(
            faceIDs,
            from: personID,
            confirmingSurvivor: survivorID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID || updated == nil {
            scheduleApplyPeople()
        }
    }

    func skipDoubt(_ faceID: String, for personID: String) async {
        await skipDoubts([faceID], for: personID)
    }

    func skipDoubts(_ faceIDs: [String], for personID: String) async {
        guard !faceIDs.isEmpty else { return }
        peopleGeneration += 1
        let skipSet = Set(faceIDs)
        if let idx = people.firstIndex(where: { $0.id == personID }) {
            people[idx].doubts.removeAll { skipSet.contains($0.faceID) }
            for faceID in faceIDs where !people[idx].calibration.skippedFaceIDs.contains(faceID) {
                people[idx].calibration.skippedFaceIDs.append(faceID)
            }
        }
        await InsightsEngine.shared.skipDoubts(faceIDs, for: personID)
    }

    func toggleReferenceFace(_ faceID: String, for personID: String) async {
        applyPeopleTask?.cancel()
        optimisticallyToggleReference(faceID, for: personID)
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.toggleReferenceFaceAndRecalibrate(
            faceID,
            for: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID {
            scheduleApplyPeople()
        }
    }

    func addReferenceFace(_ faceID: String, to personID: String) async {
        applyPeopleTask?.cancel()
        peopleGeneration += 1
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.addReferenceFaceAndRecalibrate(
            faceID,
            to: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID {
            scheduleApplyPeople()
        }
    }

    func optimisticallyRestorePerson(_ snapshot: Person) {
        peopleGeneration += 1
        applySingleRecalibratedPerson(snapshot)
    }

    func undoCalibrationStep(for personID: String, snapshot: PersonCalibration?, optimisticPerson: Person? = nil) async {
        applyPeopleTask?.cancel()
        if let optimisticPerson {
            optimisticallyRestorePerson(optimisticPerson)
        } else {
            peopleGeneration += 1
        }
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.restoreCalibrationAndRecalibrate(
            snapshot,
            for: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID {
            scheduleApplyPeople()
        }
    }

    private func optimisticallyConfirmFaces(_ faceIDs: [String], for personID: String) {
        peopleGeneration += 1
        guard let idx = people.firstIndex(where: { $0.id == personID }) else { return }
        let confirmSet = Set(faceIDs)
        var confirmedItemIDs = Set<String>()
        var existingMemberIDs = Set(people[idx].members.map(\.faceID))
        var existingItemIDs = Set(people[idx].itemIDs)
        var existingConfirmedIDs = Set(people[idx].calibration.confirmedFaceIDs)

        for doubt in people[idx].doubts where confirmSet.contains(doubt.faceID) {
            confirmedItemIDs.insert(doubt.itemID)
            if !existingMemberIDs.contains(doubt.faceID) {
                people[idx].members.append(PersonFaceMember(
                    faceID: doubt.faceID, itemID: doubt.itemID, faceRect: doubt.faceRect,
                    frameTime: doubt.frameTime,
                    distance: doubt.distance, quality: 0.4, yaw: 0,
                    isReference: false, isConfirmed: true
                ))
                existingMemberIDs.insert(doubt.faceID)
            }
            if existingItemIDs.insert(doubt.itemID).inserted {
                people[idx].itemIDs.append(doubt.itemID)
            }
        }

        for mIdx in people[idx].members.indices where confirmSet.contains(people[idx].members[mIdx].faceID) {
            let m = people[idx].members[mIdx]
            confirmedItemIDs.insert(m.itemID)
            people[idx].members[mIdx] = PersonFaceMember(
                faceID: m.faceID, itemID: m.itemID, faceRect: m.faceRect,
                frameTime: m.frameTime,
                distance: m.distance, quality: m.quality, yaw: m.yaw,
                isReference: m.isReference, isConfirmed: true
            )
        }

        people[idx].doubts.removeAll { doubt in
            if confirmSet.contains(doubt.faceID) { return true }
            if confirmedItemIDs.contains(doubt.itemID) {
                return doubt.frameTime != nil || doubt.distance > 0.25 || !doubt.isCurrentlyInGroup
            }
            return false
        }
        for faceID in faceIDs where existingConfirmedIDs.insert(faceID).inserted {
            people[idx].calibration.confirmedFaceIDs.append(faceID)
        }
        people[idx].calibration.isCalibrated = true
    }

    private func optimisticallyRejectFaces(_ faceIDs: [String], from personID: String) {
        peopleGeneration += 1
        guard let idx = people.firstIndex(where: { $0.id == personID }) else { return }
        let dropSet = Set(faceIDs)
        people[idx].doubts.removeAll { dropSet.contains($0.faceID) }
        people[idx].members.removeAll { dropSet.contains($0.faceID) }
        let remainingItems = Set(people[idx].members.map(\.itemID))
        people[idx].itemIDs = people[idx].itemIDs.filter { remainingItems.contains($0) }
        people[idx].calibration.confirmedFaceIDs.removeAll { dropSet.contains($0) }
        people[idx].calibration.referenceFaceIDs.removeAll { dropSet.contains($0) }
        var existingRejected = Set(people[idx].calibration.rejectedFaceIDs)
        for faceID in faceIDs where existingRejected.insert(faceID).inserted {
            people[idx].calibration.rejectedFaceIDs.append(faceID)
        }
        people[idx].calibration.isCalibrated = true
    }

    private func optimisticallyToggleReference(_ faceID: String, for personID: String) {
        peopleGeneration += 1
        guard let idx = people.firstIndex(where: { $0.id == personID }) else { return }
        let isCurrentlyRef: Bool
        if let refIdx = people[idx].calibration.referenceFaceIDs.firstIndex(of: faceID) {
            people[idx].calibration.referenceFaceIDs.remove(at: refIdx)
            isCurrentlyRef = false
        } else {
            if !people[idx].calibration.confirmedFaceIDs.contains(faceID) {
                people[idx].calibration.confirmedFaceIDs.append(faceID)
            }
            let maxRefs = max(4, people[idx].dataLimits.maxReferenceAnchors)
            while people[idx].calibration.referenceFaceIDs.count >= maxRefs {
                people[idx].calibration.referenceFaceIDs.removeFirst()
            }
            people[idx].calibration.referenceFaceIDs.append(faceID)
            isCurrentlyRef = true
        }
        if let mIdx = people[idx].members.firstIndex(where: { $0.faceID == faceID }) {
            let m = people[idx].members[mIdx]
            people[idx].members[mIdx] = PersonFaceMember(
                faceID: m.faceID, itemID: m.itemID, faceRect: m.faceRect,
                frameTime: m.frameTime,
                distance: m.distance, quality: m.quality, yaw: m.yaw,
                isReference: isCurrentlyRef, isConfirmed: m.isConfirmed || isCurrentlyRef
            )
        }
        people[idx].calibration.isCalibrated = true
    }

    func reassignFace(_ faceID: String, from oldPersonID: String?, to targetPersonID: String) async {
        if let oldPersonID, oldPersonID != targetPersonID {
            await rejectFace(faceID, from: oldPersonID)
        }
        await InsightsEngine.shared.addReferenceFace(faceID, to: targetPersonID)
        await applyPeople()
    }

    func createPerson(named name: String, fromFace faceID: String, removingFrom oldPersonID: String?) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = await InsightsEngine.shared.createPerson(named: trimmed, fromFace: faceID, removingFrom: oldPersonID)
        await applyPeople()
    }

    func updateCalibration(
        for personID: String,
        sensitivity: Double,
        includeSideProfiles: Bool,
        lockReferenceAnchors: Bool? = nil,
        dynamicThreshold: Bool? = nil
    ) async {
        applyPeopleTask?.cancel()
        peopleGeneration += 1
        if let idx = people.firstIndex(where: { $0.id == personID }) {
            people[idx].calibration.sensitivity = min(max(sensitivity, 0), 1)
            people[idx].calibration.includeSideProfiles = includeSideProfiles
            if let lockReferenceAnchors {
                people[idx].calibration.lockReferenceAnchors = lockReferenceAnchors ? true : nil
            }
            if let dynamicThreshold {
                people[idx].calibration.dynamicThreshold = dynamicThreshold ? nil : false
            }
            people[idx].calibration.isCalibrated = true
        }
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.updateCalibrationAndRecalibrate(
            for: personID,
            sensitivity: sensitivity,
            includeSideProfiles: includeSideProfiles,
            lockReferenceAnchors: lockReferenceAnchors,
            dynamicThreshold: dynamicThreshold,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
            if calibratingPersonID != personID {
                scheduleApplyPeople()
            }
        } else {
            await applyPeople()
        }
    }

    func setDynamicThreshold(_ enabled: Bool, for personID: String) async {
        applyPeopleTask?.cancel()
        peopleGeneration += 1
        if let idx = people.firstIndex(where: { $0.id == personID }) {
            people[idx].calibration.dynamicThreshold = enabled ? nil : false
            people[idx].calibration.isCalibrated = true
        }
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.setDynamicThresholdAndRecalibrate(
            enabled,
            for: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID {
            scheduleApplyPeople()
        }
    }

    func setAnchorsLocked(_ locked: Bool, for personID: String) async {
        applyPeopleTask?.cancel()
        peopleGeneration += 1
        if let idx = people.firstIndex(where: { $0.id == personID }) {
            people[idx].calibration.lockReferenceAnchors = locked ? true : nil
            people[idx].calibration.isCalibrated = true
        }
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.setAnchorsLockedAndRecalibrate(
            locked,
            for: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
        }
        if calibratingPersonID != personID {
            scheduleApplyPeople()
        }
    }

    func autoPickReferenceAnchors(for personID: String) async {
        applyPeopleTask?.cancel()
        peopleGeneration += 1
        let gen = peopleGeneration
        let ids = allPhotoIDs
        let updated = await InsightsEngine.shared.autoPickReferenceAnchorsAndRecalibrate(
            for: personID,
            existingItemIDs: ids
        )
        guard peopleGeneration == gen else { return }
        if let updated {
            applySingleRecalibratedPerson(updated)
            if calibratingPersonID != personID {
                scheduleApplyPeople()
            }
        } else {
            await applyPeople()
        }
    }

    func resetCalibration(for personID: String) async {
        await InsightsEngine.shared.resetCalibration(for: personID)
        await applyPeople()
    }

    func confirmItem(_ item: MediaItem, for personID: String) async {
        await confirmItems([item], for: personID)
    }

    func confirmItems(_ items: [MediaItem], for personID: String) async {
        guard let person = person(withID: personID) else { return }
        let targetItemIDs = Set(items.map(\.id))
        var faceIDs: [String] = []
        for m in person.members where targetItemIDs.contains(m.itemID) {
            if !faceIDs.contains(m.faceID) { faceIDs.append(m.faceID) }
        }
        for d in person.doubts where targetItemIDs.contains(d.itemID) {
            if !faceIDs.contains(d.faceID) { faceIDs.append(d.faceID) }
        }
        guard !faceIDs.isEmpty else { return }
        await InsightsEngine.shared.confirmFaces(faceIDs, for: personID)
        await applyPeople()
    }

    func rejectItem(_ item: MediaItem, from personID: String) async {
        await rejectItems([item], from: personID)
    }

    func rejectItems(_ items: [MediaItem], from personID: String) async {
        guard let person = person(withID: personID) else { return }
        let targetItemIDs = Set(items.map(\.id))
        var faceIDs: [String] = []
        for m in person.members where targetItemIDs.contains(m.itemID) {
            if !faceIDs.contains(m.faceID) { faceIDs.append(m.faceID) }
        }
        for d in person.doubts where targetItemIDs.contains(d.itemID) {
            if !faceIDs.contains(d.faceID) { faceIDs.append(d.faceID) }
        }
        guard !faceIDs.isEmpty else { return }
        let dropSet = Set(faceIDs)
        if person.calibration.confirmedFaceIDs.isEmpty,
           dropSet.contains(personID),
           let survivor = person.members.first(where: { !dropSet.contains($0.faceID) }) {
            await InsightsEngine.shared.confirmFace(survivor.faceID, for: personID)
        }
        await InsightsEngine.shared.rejectFaces(faceIDs, from: personID)
        selectedIDs.subtract(targetItemIDs)
        if let s = selectedID, targetItemIDs.contains(s) { selectedID = nil }
        await applyPeople()
    }

    func reassignItem(_ item: MediaItem, from oldPersonID: String, to targetPersonID: String) async {
        await reassignItems([item], from: oldPersonID, to: targetPersonID)
    }

    func reassignItems(_ items: [MediaItem], from oldPersonID: String, to targetPersonID: String) async {
        guard let person = person(withID: oldPersonID) else { return }
        let targetItemIDs = Set(items.map(\.id))
        var faceIDs: [String] = []
        for m in person.members where targetItemIDs.contains(m.itemID) {
            if !faceIDs.contains(m.faceID) { faceIDs.append(m.faceID) }
        }
        for d in person.doubts where targetItemIDs.contains(d.itemID) {
            if !faceIDs.contains(d.faceID) { faceIDs.append(d.faceID) }
        }
        guard !faceIDs.isEmpty else { return }
        let dropSet = Set(faceIDs)
        if person.calibration.confirmedFaceIDs.isEmpty,
           dropSet.contains(oldPersonID),
           let survivor = person.members.first(where: { !dropSet.contains($0.faceID) }) {
            await InsightsEngine.shared.confirmFace(survivor.faceID, for: oldPersonID)
        }
        await InsightsEngine.shared.rejectFaces(faceIDs, from: oldPersonID)
        for fid in faceIDs {
            await InsightsEngine.shared.addReferenceFace(fid, to: targetPersonID)
        }
        selectedIDs.subtract(targetItemIDs)
        if let s = selectedID, targetItemIDs.contains(s) { selectedID = nil }
        await applyPeople()
    }

    func faceDataSizeBytes() async -> Int64 {
        await InsightsEngine.shared.faceDataSizeBytes()
    }

    @discardableResult
    func optimizeFaceData() async -> FaceDataOptimizationSummary? {
        guard !isOptimizingFaceData else { return nil }
        isOptimizingFaceData = true
        faceOptimizationProgress = 0
        faceOptimizationStage = "Preparing face data…"
        defer {
            isOptimizingFaceData = false
            faceOptimizationStage = nil
        }
        let ids = allPhotoIDs
        let onProgress: @Sendable (Double, String) async -> Void = { @MainActor [weak self] frac, stage in
            self?.faceOptimizationProgress = frac
            self?.faceOptimizationStage = stage
        }
        let summary = await Task.detached(priority: .userInitiated) {
            await InsightsEngine.shared.optimizeFaceData(existingItemIDs: ids, progress: onProgress)
        }.value
        faceOptimizationProgress = 0.98
        faceOptimizationStage = "Updating people library…"
        lastFaceOptimizationSummary = summary
        await applyPeople()
        await refreshOnlineVideoScanProgress()
        faceOptimizationProgress = 1.0
        return summary
    }

    func resetPeopleAndPlaces() async {
        insightsTask?.cancel()
        insightsTask = nil
        insightsStatus = nil
        faceScanProgress = nil
        placesScanProgress = nil
        faceOptimizationProgress = 0
        faceOptimizationStage = nil
        lastFaceOptimizationSummary = nil
        await InsightsEngine.shared.reset()
        await applyPeople()
        await refreshOnlineVideoScanProgress()
    }

    func rescanFacesPreservingNames() async {
        insightsTask?.cancel()
        insightsTask = nil
        insightsStatus = nil
        faceScanProgress = nil
        placesScanProgress = nil
        faceOptimizationProgress = 0
        faceOptimizationStage = nil
        lastFaceOptimizationSummary = nil
        insightsGeneration += 1
        let gen = insightsGeneration
        await InsightsEngine.shared.prepareRescanPreservingNames()
        await applyPeople()
        guard !Task.isCancelled, insightsGeneration == gen else { return }
        await runInsights()
    }

    private func scheduleInsights() {
        guard insightsTask == nil, isLoaded, !allProcessesPaused else { return }
        insightsGeneration += 1
        let gen = insightsGeneration
        insightsTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)      // let a sync settle first
            guard !Task.isCancelled, let self, self.insightsGeneration == gen else { return }
            await self.runInsights()
            if self.insightsGeneration == gen {
                self.insightsTask = nil
            }
        }
    }

    nonisolated static var scanOnlineVideosOnlyOnCharging: Bool {
        UserDefaults.standard.object(forKey: "scanOnlineVideosOnlyOnCharging") as? Bool ?? false
    }

    private func currentOnlineVideoPauseReason() -> OnlineVideoScanPauseReason? {
        if allProcessesPaused { return .pausedAll }
        let videoActive = viewerItem?.kind == .video
            || peekItemID.flatMap { itemsByID[$0] }?.kind == .video
            || editingItemID.flatMap { itemsByID[$0] }?.kind == .video
        if videoActive { return .videoPlayback }
        if Self.scanOnlineVideosOnlyOnCharging && !PowerSourceMonitor.isOnExternalPower() {
            return .waitingForCharger
        }
        return nil
    }

    func handleOnlineVideoChargingStateChanged() {
        let reason = currentOnlineVideoPauseReason()
        if var progress = onlineVideoScanProgress, !progress.isFinished {
            progress.pauseReason = reason
            progress.isPaused = (reason != nil)
            if onlineVideoScanProgress != progress {
                onlineVideoScanProgress = progress
            }
        }
        if isExtractingOnlineVideoFrame && reason != nil {
            restartInsights()
        }
    }

    func restartInsights() {
        insightsTask?.cancel()
        insightsTask = nil
        isExtractingOnlineVideoFrame = false
        insightsStatus = nil
        faceScanProgress = nil
        placesScanProgress = nil
        let scanFacesEnabled = UserDefaults.standard.object(forKey: "scanFaces") as? Bool ?? true
        let scanOnlineVideosSlowly = UserDefaults.standard.object(forKey: "scanOnlineVideosSlowly") as? Bool ?? false
        if !scanFacesEnabled || !scanOnlineVideosSlowly {
            onlineVideoScanProgress = nil
        }
        guard isLoaded, !allProcessesPaused else { return }
        insightsGeneration += 1
        let gen = insightsGeneration
        insightsTask = Task { [weak self] in
            guard !Task.isCancelled, let self, self.insightsGeneration == gen else { return }
            await self.runInsights()
            if self.insightsGeneration == gen {
                self.insightsTask = nil
            }
        }
    }

    func refreshOnlineVideoScanProgress() async {
        let scanFacesEnabled = UserDefaults.standard.object(forKey: "scanFaces") as? Bool ?? true
        let scanOnlineVideosSlowly = UserDefaults.standard.object(forKey: "scanOnlineVideosSlowly") as? Bool ?? false
        guard scanFacesEnabled && scanOnlineVideosSlowly else {
            onlineVideoScanProgress = nil
            return
        }
        // Keep the live scanning progress untouched while Pass 2 is actively advancing.
        if let current = onlineVideoScanProgress, !current.isFinished, insightsTask != nil {
            return
        }
        let accountsMap = accountsByID
        let localCopies = await backup.localCopySnapshot()
        let onlineVideos = index.items.filter { item in
            guard item.kind == .video else { return false }
            let account = accountsMap[item.accountID]
            return VideoFrameService.localDownloadedURL(for: item, account: account, localCopies: localCopies) == nil
        }
        guard !onlineVideos.isEmpty else {
            onlineVideoScanProgress = nil
            return
        }
        let counts = await InsightsEngine.shared.scanCounts(
            items: onlineVideos,
            acceptedScanTags: {
                let base = $0.versionTag ?? ""
                return ["vo2|\(base)", "v2|\(base)"]
            }
        )
        let isFinished = counts.done >= counts.total && insightsTask == nil
        let reason = isFinished ? nil : currentOnlineVideoPauseReason()
        onlineVideoScanProgress = OnlineVideoScanProgress(
            completed: counts.done,
            total: counts.total,
            isPaused: reason != nil,
            pauseReason: reason,
            isFinished: isFinished
        )
    }

    func reconcileAfterCalibration() {
        scheduleApplyPeople(delayNs: 0)
    }

    private func applySingleRecalibratedPerson(_ updated: Person) {
        let newIDs = Set(updated.itemIDs)
        let oldIDs = peopleMembers[updated.id]
        if let idx = people.firstIndex(where: { $0.id == updated.id }) {
            people[idx] = updated
        } else if let hiddenIdx = hiddenPeople.firstIndex(where: { $0.id == updated.id }) {
            hiddenPeople[hiddenIdx] = updated
        }
        peopleMembers[updated.id] = newIDs
        if oldIDs != newIDs, case .person(let selectedID) = selection, selectedID == updated.id {
            refilter()
        }
    }

    private func scheduleApplyPeople(delayNs: UInt64 = 220_000_000) {
        applyPeopleTask?.cancel()
        applyPeopleTask = Task { [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            await self.applyPeople()
        }
    }

    private func applyPeople() async {
        peopleGeneration += 1
        let gen = peopleGeneration
        let ids = Set(index.items.map(\.id))
        let partitioned = await Task.detached(priority: .utility) {
            await InsightsEngine.shared.peoplePartitioned(existingItemIDs: ids)
        }.value
        guard peopleGeneration == gen else { return }
        let newMembers = Dictionary(partitioned.visible.map { ($0.id, Set($0.itemIDs)) }, uniquingKeysWith: { a, b in a.union(b) })
        if calibratingPersonID != nil {
            people = partitioned.visible
            hiddenPeople = partitioned.hidden
            peopleMembers = newMembers
        } else {
            withAnimation(.fluid) {
                people = partitioned.visible
                hiddenPeople = partitioned.hidden
                peopleMembers = newMembers
            }
        }
        if case .person? = selection { refilter() }
    }

    private func applyPlaces() async {
        let cells = await InsightsEngine.shared.placeNames()
        placeNamesByCell = cells
        var members: [String: Set<String>] = [:]
        for item in index.items {
            if let name = Self.resolvedPlaceName(for: item, cells: cells), !name.isEmpty {
                members[name, default: []].insert(item.id)
            }
        }
        withAnimation(.fluid) {
            placeMembers = members
            placeGroups = members.map { PlaceGroup(name: $0.key, count: $0.value.count) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
        }
        if case .place? = selection {
            refilter()
        } else if !searchText.isEmpty {
            refilter()
        }
    }

    private func enrichLocalMetadata() async -> [MediaItem] {
        let accountsMap = accountsByID
        let candidates: [(item: MediaItem, account: Account)] = index.items.compactMap { item in
            guard let acct = accountsMap[item.accountID], acct.kind == .local else { return nil }
            guard (item.metadataVersion ?? 0) < LocalFolderProvider.currentMetadataVersion else { return nil }
            return (item, acct)
        }
        guard !candidates.isEmpty else { return index.items }

        var updatedItems: [MediaItem] = []
        let chunkSize = 48
        var idx = 0
        while idx < candidates.count {
            if Task.isCancelled { break }
            let end = min(candidates.count, idx + chunkSize)
            let slice = Array(candidates[idx..<end])
            idx = end

            let batch = await Task.detached(priority: .utility) {
                await withTaskGroup(of: MediaItem?.self) { group in
                    var nextToSubmit = 0
                    let maxConcurrent = 6
                    var results: [MediaItem] = []

                    func enqueueNext() {
                        guard nextToSubmit < slice.count else { return }
                        let pair = slice[nextToSubmit]
                        nextToSubmit += 1
                        group.addTask {
                            await LocalFolderProvider.enrichMetadata(for: pair.item, account: pair.account)
                        }
                    }

                    for _ in 0..<min(maxConcurrent, slice.count) { enqueueNext() }
                    for await res in group {
                        if let res { results.append(res) }
                        enqueueNext()
                    }
                    return results
                }
            }.value

            if !batch.isEmpty {
                updatedItems.append(contentsOf: batch)
            }
            await Task.yield()
        }

        guard !updatedItems.isEmpty else { return index.items }
        var anyApplied = false
        for updated in updatedItems {
            guard !recentlyDeletedIDs.contains(updated.id), itemsByID[updated.id] != nil else { continue }
            itemsByID[updated.id] = updated
            dirtyCatalogIDs.insert(updated.id)
            deletedCatalogIDs.remove(updated.id)
            anyApplied = true
        }
        guard anyApplied else { return index.items }

        indexGeneration += 1
        let gen = indexGeneration
        let ignored = self.ignoredFolders
        let snapshotItems = ignored.isEmpty
            ? Array(itemsByID.values)
            : itemsByID.values.filter { item in !ignored.contains { $0.matches(item) } }
        let names = Dictionary(accounts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let newIndex = await Task.detached(priority: .utility) {
            SnapshotBuilder.buildIndex(items: snapshotItems, accountNames: names)
        }.value

        guard self.indexGeneration == gen else { return index.items }
        self.index = newIndex
        self.counts = newIndex.counts
        self.smartCounts = newIndex.smart
        self.albums = newIndex.albums
        self.liveMap = newIndex.liveMap
        self.refilter()
        self.scheduleSave()
        return newIndex.items
    }

    private func runInsights() async {
        guard !index.items.isEmpty else { return }
        let items = await enrichLocalMetadata()
        guard !items.isEmpty, !Task.isCancelled else { return }
        let accountsByID = self.accountsByID

        let setStatus: @Sendable (String?) async -> Void = { @MainActor [weak self] status in
            self?.insightsStatus = status
        }
        let refreshPeople: @Sendable () async -> Void = { @MainActor [weak self] in
            await self?.applyPeople()
        }
        let refreshPlaces: @Sendable () async -> Void = { @MainActor [weak self] in
            await self?.applyPlaces()
        }
        let pauseOnlineVideoReason: @Sendable () async -> OnlineVideoScanPauseReason? = { @MainActor [weak self] in
            guard let self else { return nil }
            let reason = self.currentOnlineVideoPauseReason()
            let paused = reason != nil
            if var current = self.onlineVideoScanProgress, !current.isFinished,
               current.isPaused != paused || current.pauseReason != reason {
                current.isPaused = paused
                current.pauseReason = reason
                self.onlineVideoScanProgress = current
            }
            if paused && self.insightsStatus?.hasPrefix("Scanning online videos") == true {
                self.insightsStatus = nil
            }
            return reason
        }
        let setExtractingOnlineVideo: @Sendable (Bool) async -> Void = { @MainActor [weak self] extracting in
            self?.isExtractingOnlineVideoFrame = extracting
        }
        let setOnlineProgress: @Sendable (OnlineVideoScanProgress?) async -> Void = { @MainActor [weak self] value in
            self?.onlineVideoScanProgress = value
        }
        let setFaceProgress: @Sendable (ActivityProgress?) async -> Void = { @MainActor [weak self] value in
            self?.faceScanProgress = value
        }
        let setPlacesProgress: @Sendable (ActivityProgress?) async -> Void = { @MainActor [weak self] value in
            self?.placesScanProgress = value
        }

        await applyPlaces()                                   // show what is already known right away
        let localCopies = await backup.localCopySnapshot()
        let scanFacesEnabled = UserDefaults.standard.object(forKey: "scanFaces") as? Bool ?? true
        let scanOnlineVideosSlowly = UserDefaults.standard.object(forKey: "scanOnlineVideosSlowly") as? Bool ?? false

        let onlineVideos = (scanFacesEnabled && scanOnlineVideosSlowly)
            ? items.filter { item in
                guard item.kind == .video else { return false }
                let account = accountsByID[item.accountID]
                return VideoFrameService.localDownloadedURL(for: item, account: account, localCopies: localCopies) == nil
            }
            : []
        let initialOnlineDone: Int
        if scanFacesEnabled && scanOnlineVideosSlowly && !onlineVideos.isEmpty {
            initialOnlineDone = await InsightsEngine.shared.scanCounts(
                items: onlineVideos,
                acceptedScanTags: {
                    let base = $0.versionTag ?? ""
                    return ["vo2|\(base)", "v2|\(base)"]
                }
            ).done
            let isFinished = initialOnlineDone >= onlineVideos.count
            let initialReason = isFinished ? nil : currentOnlineVideoPauseReason()
            onlineVideoScanProgress = OnlineVideoScanProgress(
                completed: initialOnlineDone,
                total: onlineVideos.count,
                isPaused: initialReason != nil,
                pauseReason: initialReason,
                isFinished: isFinished
            )
        } else {
            initialOnlineDone = 0
            onlineVideoScanProgress = nil
        }

        async let placesWork: Void = {
            guard !Task.isCancelled else { return }
            var seen = Set<String>()
            var cells: [(key: String, lat: Double, lon: Double)] = []
            for item in items {
                guard PlaceKey.isValid(item.latitude, item.longitude), let lat = item.latitude, let lon = item.longitude else { continue }
                let key = PlaceKey.cell(lat, lon)
                if seen.insert(key).inserted { cells.append((key, lat, lon)) }
            }
            await InsightsEngine.shared.geocode(
                cells: cells,
                progress: { done, total in
                    await setPlacesProgress(ActivityProgress(
                        id: "places",
                        label: "Places \(done)/\(total)",
                        detail: "Scanning places (\(done) of \(total))",
                        symbol: "mappin.and.ellipse",
                        fraction: total > 0 ? Double(done) / Double(total) : 0
                    ))
                },
                onUpdate: {
                    await refreshPlaces()
                }
            )
            await setPlacesProgress(nil)
            await refreshPlaces()
        }()

        if scanFacesEnabled {
            await applyPeople()
            await Task.detached(priority: .background) {
                await InsightsEngine.shared.scanFaces(
                    items: items,
                    batchSize: 4,
                    interItemDelayNs: 0,
                    acceptedScanTags: { item in
                        let base = item.versionTag ?? ""
                        guard item.kind == .video else { return [base] }
                        let account = accountsByID[item.accountID]
                        if VideoFrameService.localDownloadedURL(for: item, account: account, localCopies: localCopies) != nil {
                            return ["v2|\(base)"]
                        }
                        return ["vt2|\(base)", "vo2|\(base)", "v2|\(base)"]
                    },
                    frames: { item in
                        let account = accountsByID[item.accountID]
                        let base = item.versionTag ?? ""
                        switch item.kind {
                        case .photo:
                            if let url = VideoFrameService.localDownloadedURL(for: item, account: account, localCopies: localCopies),
                               let hi = ImageDecoding.downsampledCG(url: url, maxPixel: 960) {
                                return .loaded(frames: [ScannedMediaFrame(image: hi, frameTime: nil)], scanTag: base)
                            }
                            if let img = await ThumbnailService.shared.image(for: item, account: account),
                               let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                                return .loaded(frames: [ScannedMediaFrame(image: cg, frameTime: nil)], scanTag: base)
                            }
                            return .unavailable

                        case .video:
                            if let url = VideoFrameService.localDownloadedURL(for: item, account: account, localCopies: localCopies) {
                                let scanTag = "v2|\(base)"
                                let extracted = await VideoFrameService.extractScanFrames(url: url, maxPixel: 960)
                                if !extracted.isEmpty {
                                    return .loaded(
                                        frames: extracted.map { ScannedMediaFrame(image: $0.image, frameTime: $0.frameTime) },
                                        scanTag: scanTag
                                    )
                                }
                                if let img = await ThumbnailService.shared.image(for: item, account: account, maxPixel: 960),
                                   let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                                    return .loaded(frames: [ScannedMediaFrame(image: cg, frameTime: nil)], scanTag: scanTag)
                                }
                                return .unavailable
                            }
                            let scanTag = "vt2|\(base)"
                            if let img = await ThumbnailService.shared.image(for: item, account: account, maxPixel: 960),
                               let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                                return .loaded(frames: [ScannedMediaFrame(image: cg, frameTime: nil)], scanTag: scanTag)
                            }
                            return .unavailable
                        }
                    },
                    progress: { done, total in
                        await setStatus("Scanning faces \(done)/\(total)")
                        await setFaceProgress(ActivityProgress(
                            id: "faces",
                            label: "Faces \(done)/\(total)",
                            detail: "Scanning faces (\(done) of \(total))",
                            symbol: "person.crop.rectangle",
                            fraction: total > 0 ? Double(done) / Double(total) : 0
                        ))
                    })
            }.value
            insightsStatus = nil
            faceScanProgress = nil
            await applyPeople()
        }

        if scanFacesEnabled && scanOnlineVideosSlowly && !Task.isCancelled {
            if !onlineVideos.isEmpty {
                let onlineTotal = onlineVideos.count
                await Task.detached(priority: .background) {
                    await InsightsEngine.shared.scanFaces(
                        items: onlineVideos,
                        batchSize: 1,
                        interItemDelayNs: 4_000_000_000,
                        pauseWhile: {
                            await pauseOnlineVideoReason() != nil
                        },
                        onFacesKept: { item, keptFaces, loadedFrames in
                            var cachedTimes: [Double] = []
                            for face in keptFaces {
                                guard let ft = face.frameTime else { continue }
                                if cachedTimes.contains(where: { abs($0 - ft) < 0.05 }) { continue }
                                if let match = loadedFrames.first(where: { frame in
                                    guard let candidateTime = frame.frameTime else { return false }
                                    return abs(candidateTime - ft) < 0.05
                                }) {
                                    cachedTimes.append(ft)
                                    await VideoFrameService.shared.cacheFrame(
                                        match.image,
                                        for: item,
                                        frameTime: ft,
                                        maxPixel: 960
                                    )
                                }
                            }
                        },
                        acceptedScanTags: { item in
                            let base = item.versionTag ?? ""
                            return ["vo2|\(base)", "v2|\(base)"]
                        },
                        frames: { item in
                            let account = accountsByID[item.accountID]
                            let base = item.versionTag ?? ""
                            let scanTag = "vo2|\(base)"
                            await setExtractingOnlineVideo(true)
                            let extracted = await VideoFrameService.extractOnlineScanFrames(
                                item: item,
                                account: account,
                                maxFrames: 4,
                                maxPixel: 960,
                                timeoutSeconds: 22,
                                localCopies: localCopies
                            )
                            await setExtractingOnlineVideo(false)
                            if let extracted, !extracted.isEmpty {
                                return .loaded(
                                    frames: extracted.map { ScannedMediaFrame(image: $0.image, frameTime: $0.frameTime) },
                                    scanTag: scanTag
                                )
                            }
                            return .unavailable
                        },
                        progress: { done, _ in
                            let overallDone = min(onlineTotal, initialOnlineDone + done)
                            let reason = await pauseOnlineVideoReason()
                            await setOnlineProgress(OnlineVideoScanProgress(
                                completed: overallDone,
                                total: onlineTotal,
                                isPaused: reason != nil,
                                pauseReason: reason,
                                isFinished: false
                            ))
                            await setStatus(reason == nil ? "Scanning online videos \(overallDone)/\(onlineTotal)" : nil)
                            if done > 0 && (done % 5 == 0 || overallDone == onlineTotal) {
                                await refreshPeople()
                            }
                        }
                    )
                }.value
                isExtractingOnlineVideoFrame = false
                insightsStatus = nil
                if !Task.isCancelled {
                    let finalCounts = await InsightsEngine.shared.scanCounts(
                        items: onlineVideos,
                        acceptedScanTags: {
                            let base = $0.versionTag ?? ""
                            return ["vo2|\(base)", "v2|\(base)"]
                        }
                    )
                    onlineVideoScanProgress = OnlineVideoScanProgress(
                        completed: finalCounts.done,
                        total: finalCounts.total,
                        isPaused: false,
                        pauseReason: nil,
                        isFinished: true
                    )
                }
                await applyPeople()
            }
        }

        await placesWork
    }

    // MARK: Duplicates

    func scanDuplicates() {
        duplicateScanTask?.cancel()
        duplicateGeneration += 1
        let gen = duplicateGeneration
        let items = index.items
        let accts = accounts
        let options = duplicateOptions
        let dismissed = dismissedDuplicateGroupIDs
        isScanningDuplicates = true
        duplicateProgress = "Scanning…"

        let onProgress: @Sendable (Int, Int, String) async -> Void = { @MainActor [weak self] _, _, status in
            guard let self, self.duplicateGeneration == gen else { return }
            self.duplicateProgress = status
        }

        duplicateScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let localCopies = await self.backup.localCopySnapshot()
            guard !Task.isCancelled, self.duplicateGeneration == gen else { return }
            let groups = await DuplicateEngine.shared.find(
                items: items,
                accounts: accts,
                options: options,
                localCopies: localCopies,
                progress: onProgress
            )
            guard !Task.isCancelled, self.duplicateGeneration == gen else { return }
            self.duplicateGroups = groups.filter { !dismissed.contains($0.id) }
            self.isScanningDuplicates = false
            self.duplicateProgress = nil
        }
    }

    func applyDuplicateKeepRule(_ rule: DuplicateKeepRule) {
        duplicateOptions.keepRule = rule
        duplicateGroups = duplicateGroups.map { $0.sorted(by: rule) }
    }

    func dismissDuplicateGroup(_ group: DuplicateGroup) {
        dismissedDuplicateGroupIDs.insert(group.id)
        withAnimation(.fluid) {
            duplicateGroups.removeAll { $0.id == group.id }
        }
    }

    // MARK: Editing

    func beginEditing(_ item: MediaItem) { editingItemID = item.id }
    func endEditing() { editingItemID = nil }

    // MARK: Deleting

    func requestDelete(_ items: [MediaItem]) {
        guard !items.isEmpty, !isDeleting else { return }
        if UserDefaults.standard.object(forKey: "confirmBeforeTrash") as? Bool ?? true {
            pendingDeletion = items
            showDeleteConfirmation = true
        } else {
            Task { await deletePending(items) }
        }
    }

    func confirmPendingDeletion() {
        let items = pendingDeletion
        pendingDeletion = []
        showDeleteConfirmation = false
        guard !items.isEmpty else { return }
        Task { await deletePending(items) }
    }

    func cancelPendingDeletion() {
        pendingDeletion = []
        showDeleteConfirmation = false
    }

    func deletePending(_ override: [MediaItem]? = nil) async {
        let items = override ?? pendingDeletion
        pendingDeletion = []
        showDeleteConfirmation = false
        guard !items.isEmpty, !isDeleting else { return }

        isDeleting = true
        let total = items.count
        busyMessage = total == 1 ? "Moving “\(items[0].name)” to Trash…" : "Moving \(total) items to Trash…"
        busyProgress = 0
        defer {
            isDeleting = false
            busyMessage = nil
            busyProgress = nil
            recentlyDeletedIDs.removeAll()
        }
        await Task.yield()

        var failures: [String] = []
        var anyRemoved = false
        let gone = Set(items.map(\.id))

        func nextSurviving(from item: MediaItem, excluding removed: Set<String>) -> String? {
            var d = 1
            while d < flat.count {
                if let n = neighbor(of: item, delta: d), !gone.contains(n.id), !removed.contains(n.id) { return n.id }
                if let p = neighbor(of: item, delta: -d), !gone.contains(p.id), !removed.contains(p.id) { return p.id }
                d += 1
            }
            return nil
        }

        for (i, item) in items.enumerated() {
            busyMessage = total == 1
                ? "Moving “\(item.name)” to Trash…"
                : "Moving to Trash (\(i + 1) of \(total))…"
            busyProgress = Double(i) / Double(total)

            if recentlyDeletedIDs.contains(item.id) {
                busyProgress = Double(i + 1) / Double(total)
                continue
            }
            guard let account = account(for: item) else {
                failures.append("\(item.name): Source is no longer connected.")
                busyProgress = Double(i + 1) / Double(total)
                continue
            }
            let provider = Providers.make(account.kind)
            do {
                try await provider.delete(item, account: account)
                var batchRemoved: Set<String> = [item.id]
                if let clip = liveMap[item.id], !recentlyDeletedIDs.contains(clip.id) {      // a Live Photo's motion clip goes with it
                    try? await provider.delete(clip, account: account)
                    batchRemoved.insert(clip.id)
                }
                recentlyDeletedIDs.formUnion(batchRemoved)
                deletedCatalogIDs.formUnion(batchRemoved)
                dirtyCatalogIDs.subtract(batchRemoved)
                anyRemoved = true
                removeDeletedFromUI(batchRemoved, nextSurviving: { cur in
                    nextSurviving(from: cur, excluding: recentlyDeletedIDs)
                })
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
            busyProgress = Double(i + 1) / Double(total)
        }

        if anyRemoved {
            rebuild(refreshInsightsNow: true)
            scheduleSave()
        }
        if !failures.isEmpty {
            operationError = failures.prefix(3).joined(separator: "\n")
                + (failures.count > 3 ? "\n…and \(failures.count - 3) more." : "")
        }
    }

    private func removeDeletedFromUI(_ removed: Set<String>, nextSurviving: (MediaItem) -> String?) {
        let nextViewer: String? = viewerItemID.flatMap { vid in
            removed.contains(vid) ? itemsByID[vid].flatMap(nextSurviving) : nil
        }
        let nextPeek: String? = peekItemID.flatMap { pid in
            removed.contains(pid) ? itemsByID[pid].flatMap(nextSurviving) : nil
        }

        stepDirection = 1
        withAnimation(.fluid) {
            for id in removed {
                if let goneItem = itemsByID.removeValue(forKey: id) {
                    if counts.total > 0 { counts.total -= 1 }
                    switch goneItem.kind {
                    case .photo: if counts.photos > 0 { counts.photos -= 1 }
                    case .video: if counts.videos > 0 { counts.videos -= 1 }
                    }
                    if PlaceKey.isValid(goneItem.latitude, goneItem.longitude), counts.located > 0 { counts.located -= 1 }
                }
                favorites.remove(id)
                selectedIDs.remove(id)
                liveMap[id] = nil
            }
            for i in userAlbums.indices { userAlbums[i].itemIDs.removeAll { removed.contains($0) } }
            for key in peopleMembers.keys { peopleMembers[key]?.subtract(removed) }
            for key in placeMembers.keys { placeMembers[key]?.subtract(removed) }
            if let s = selectedID, removed.contains(s) { selectedID = nil }
            if let c = cursorID, removed.contains(c) { cursorID = nil }
            if let vid = viewerItemID, removed.contains(vid) {
                viewerItemID = nextViewer
                selectedID = nextViewer
                cursorID = nextViewer
                selectedIDs = nextViewer.map { [$0] } ?? []
            }
            if let pid = peekItemID, removed.contains(pid) { peekItemID = nextPeek }
            if let e = editingItemID, removed.contains(e) { editingItemID = nil }
            sections = sections.compactMap { sec in
                let kept = sec.items.filter { !removed.contains($0.id) }
                return kept.isEmpty ? nil : MediaSection(id: sec.id, title: sec.title, items: kept)
            }
            flat = flat.filter { !removed.contains($0.id) }
        }
    }

    func zoom(by delta: Double) {
        thumbSize = min(320, max(90, thumbSize + delta))
    }
}
