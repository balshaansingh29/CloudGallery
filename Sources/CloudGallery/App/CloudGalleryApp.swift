import AppKit
import Observation
import ServiceManagement
import SwiftUI

extension Notification.Name {
    static let cloudGalleryOpenMainWindow = Notification.Name("cloudGalleryOpenMainWindow")
}

@MainActor
enum AppActivationPolicy {
    static let showMenuBarKey = "showMenuBarExtra"
    static let keepRunningKey = "keepRunningInMenuBar"
    static let hideDockKey = "hideDockIconInMenuBar"

    static var shouldHideDockIcon: Bool {
        let defaults = UserDefaults.standard
        let showMenuBar = defaults.object(forKey: showMenuBarKey) as? Bool ?? true
        let hideDock = defaults.bool(forKey: hideDockKey)
        return showMenuBar && hideDock
    }

    static var shouldKeepRunningOnClose: Bool {
        let defaults = UserDefaults.standard
        let showMenuBar = defaults.object(forKey: showMenuBarKey) as? Bool ?? true
        let keepRunning = defaults.object(forKey: keepRunningKey) as? Bool ?? false
        let hideDock = defaults.bool(forKey: hideDockKey)
        return showMenuBar && (keepRunning || hideDock)
    }

    static func syncFromDefaults(keepFocusOnWindow window: NSWindow? = nil) {
        let target: NSApplication.ActivationPolicy = shouldHideDockIcon ? .accessory : .regular
        guard NSApp.activationPolicy() != target else { return }

        let targetWindow = window ?? NSApp.keyWindow
        let wasActive = NSApp.isActive
        NSApp.setActivationPolicy(target)

        DispatchQueue.main.async {
            if wasActive || target == .regular {
                NSApp.activate(ignoringOtherApps: true)
            }
            targetWindow?.makeKeyAndOrderFront(nil)
        }
    }
}

@MainActor
@Observable
final class LoginItemManager {
    static let shared = LoginItemManager()

    private(set) var status: SMAppService.Status = .notRegistered
    var lastError: String?

    var isRunningAsAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    var isEnabled: Bool {
        status == .enabled || status == .requiresApproval
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    private init() {
        refresh()
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setEnabled(_ enabled: Bool) {
        lastError = nil
        do {
            if enabled {
                if status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if status == .enabled || status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            if !isRunningAsAppBundle {
                lastError = "Launch at Login requires running CloudGallery.app."
            } else {
                lastError = error.localizedDescription
            }
        }
        refresh()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?
    private var splitObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Lets the app appear in the Dock/menu bar cleanly (or stay menu-bar-only if Hide Dock Icon is enabled).
        AppActivationPolicy.syncFromDefaults()
        if NSApp.activationPolicy() == .regular {
            NSApp.activate(ignoringOtherApps: true)
        }
        LoginItemManager.shared.refresh()
        stripServicesMenu()
        WindowChrome.configureAllWindows()
        DispatchQueue.main.async { [weak self] in
            self?.stripServicesMenu()
            WindowChrome.configureAllWindows()
        }
        menuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.stripServicesMenu() }
        }
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            let win = note.object as? NSWindow
            Task { @MainActor in
                if let win { WindowChrome.configure(win) }
                else { WindowChrome.configureAllWindows() }
            }
        }
        splitObserver = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let splitView = note.object as? NSSplitView else { return }
            MainActor.assumeIsolated {
                WindowChrome.configure(splitView)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppActivationPolicy.syncFromDefaults()
        LoginItemManager.shared.refresh()
        stripServicesMenu()
        WindowChrome.configureAllWindows()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NotificationCenter.default.post(name: .cloudGalleryOpenMainWindow, object: nil)
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AppActivationPolicy.shouldKeepRunningOnClose
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            BackupManager.shared.cleanupBeforeTerminate()
        }
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await CloudPlaceholderEvictor.shared.evictAllPending()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
    }

    @MainActor
    private func stripServicesMenu() {
        let services = NSApp.servicesMenu
        NSApp.servicesMenu = nil
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        for item in appMenu.items.reversed() {
            let isServices = (services != nil && item.submenu === services)
                || item.title == "Services"
                || item.submenu?.title == "Services"
            if isServices {
                appMenu.removeItem(item)
            }
        }
        // Collapse any consecutive separators left behind after removing Services.
        var prevSeparator = false
        for item in appMenu.items.reversed() {
            if item.isSeparatorItem {
                if prevSeparator { appMenu.removeItem(item) }
                prevSeparator = true
            } else {
                prevSeparator = false
            }
        }
    }
}

@main
struct CloudGalleryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = LibraryStore()
    @State private var updater = AppUpdater.shared
    @State private var accent = SystemAccent.shared
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    var body: some Scene {
        WindowGroup("Cloud Gallery", id: "main") {
            ContentView()
                .environment(store)
                .tint(accent.color)
                .frame(minWidth: 960, minHeight: 620)
                .trackWindow { updater.mainWindow = $0 }
                .task {
                    await store.load()
                }
                .task {
                    await AppUpdater.shared.checkOnLaunchIfNeeded()
                }
                .sheet(isPresented: updater.modalBinding(for: .main)) {
                    UpdaterModalView(updater: updater)
                        .tint(accent.color)
                }
                .updateConfirmationAlert(
                    updater: updater,
                    isActive: updater.activeSheet == nil && updater.sheetHost == .main
                )
        }
        .commands {
            CloudGalleryAppCommands(store: store, updater: updater)
            DriveBackupAppCommands(store: store)
        }

        Settings {
            SettingsView()
                .environment(store)
                .tint(accent.color)
                .trackWindow { _ in }
        }

        MenuBarExtra(isInserted: $showMenuBarExtra) {
            MenuBarPopoverView()
                .environment(store)
                .tint(accent.color)
        } label: {
            MenuBarStatusLabel()
                .environment(store)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct CloudGalleryAppCommands: Commands {
    let store: LibraryStore
    let updater: AppUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            Button("Changelog…") {
                updater.presentChangelog()
            }
            Button("Welcome Tour…") {
                if let mainWin = updater.mainWindow {
                    mainWin.makeKeyAndOrderFront(nil)
                }
                withAnimation(.fluid) {
                    store.showOnboarding = true
                }
            }
        }
        CommandGroup(after: .newItem) {
            Button("Add Source…") { store.showAddSource = true }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(after: .pasteboard) {
            Button("Select All Items") { store.selectAll() }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Button("Move to Trash") { store.requestDelete(store.selectedItems) }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(store.selectedIDs.isEmpty || store.isDeleting)
        }
        CommandGroup(after: .importExport) {
            Button("Export Selected…") {
                Task { await ShareExport.export(store.selectedItems, store: store) }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(store.selectedIDs.isEmpty)
            Button("Share Selected…") {
                Task { await ShareExport.share(store.selectedItems, store: store) }
            }
            .disabled(store.selectedIDs.isEmpty)
        }
        CommandMenu("Library") {
            Button("New Album…") { store.promptNewAlbum(adding: store.selectedItems) }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("Find Duplicates…") { store.showDuplicates = true }
            Divider()
            Button("Sync All Sources") { store.syncAll() }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
            Button("Zoom In") { store.zoom(by: 30) }
                .keyboardShortcut("=", modifiers: .command)
            Button("Zoom Out") { store.zoom(by: -30) }
                .keyboardShortcut("-", modifiers: .command)
        }
    }
}

private struct DriveBackupAppCommands: Commands {
    let store: LibraryStore
    @State private var backup = BackupManager.shared

    var body: some Commands {
        CommandMenu("Drive Backup") {
            let pending = backup.diff.pendingActionCount(mirrorDeletions: backup.config.mirrorDeletions)

            Button(driveBackupMenuStatusSummary(backup)) {}
                .disabled(true)

            Divider()

            if backup.state == .backingUp {
                Button("Pause Backup") { backup.pauseBackup() }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
            } else if case .paused(let reason) = backup.state {
                Button("Resume Backup") { backup.startOrResumeBackup() }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                    .disabled(reason == .driveDisconnected && !backup.isDriveConnected)
            } else if backup.hasDestination {
                Button(pending > 0 ? "Back Up Changes Now" : "Up to Date") {
                    backup.startOrResumeBackup()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!backup.isDriveConnected || backup.state == .scanning || pending == 0 || backup.driveInfo?.isWritable == false)
            } else {
                Button("Choose Backup Drive…") { backup.chooseDestination() }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
            }

            if backup.hasDestination {
                Button("Scan for Changes") { backup.scanForChanges(force: true) }
                    .disabled(!backup.isDriveConnected || backup.state.isBusy)
            }

            Divider()

            Button(backup.hasDestination ? "Change Backup Drive…" : "Choose Backup Drive…") {
                backup.chooseDestination()
            }
            if backup.hasDestination {
                Button("Reveal Backup in Finder") { backup.revealInFinder() }
                    .disabled(!backup.isDriveConnected)
            }

            Divider()

            Toggle(
                "Auto-Back Up New Changes",
                isOn: Binding(
                    get: { backup.config.autoBackupOnChanges },
                    set: { backup.setAutoBackupOnChanges($0) }
                )
            )
            Toggle(
                "Auto-Resume When Drive Reconnects",
                isOn: Binding(
                    get: { backup.config.autoResumeWhenConnected },
                    set: { backup.setAutoResumeWhenConnected($0) }
                )
            )
            Toggle(
                "Only Back Up While Charging",
                isOn: Binding(
                    get: { backup.config.onlyWhileCharging },
                    set: { backup.setOnlyWhileCharging($0) }
                )
            )
            Toggle(
                "Pause Remote Transfers on Low Data / Hotspot",
                isOn: Binding(
                    get: { backup.config.pauseOnLowDataOrHotspot },
                    set: { backup.setPauseOnLowDataOrHotspot($0) }
                )
            )
            Toggle(
                "Verify SHA-256 Checksum After Copy",
                isOn: Binding(
                    get: { backup.config.verifyBackupChecksums },
                    set: { backup.setVerifyBackupChecksums($0) }
                )
            )
            Toggle(
                "Remove Deleted Library Files from Drive",
                isOn: Binding(
                    get: { backup.config.mirrorDeletions },
                    set: { backup.setMirrorDeletions($0) }
                )
            )

            Menu("Offline Pre-Connect Cache") {
                Picker(
                    "Cache Limit",
                    selection: Binding(
                        get: { backup.config.offlineCacheLimitMB },
                        set: { backup.setOfflineCacheLimitMB($0) }
                    )
                ) {
                    Text("Off").tag(0)
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1_000)
                    Text("2 GB").tag(2_000)
                    Text("5 GB").tag(5_000)
                    Text("10 GB").tag(10_000)
                    Text("25 GB").tag(25_000)
                    Text("50 GB").tag(50_000)
                    Text("100 GB").tag(100_000)
                }
                Divider()
                if backup.offlineCacheState == .caching {
                    Button("Pause Caching") { backup.pauseOfflineCaching() }
                } else if backup.hasDestination && !backup.isDriveConnected && backup.config.offlineCacheLimitMB > 0 {
                    Button("Cache Pending Items Now") { backup.startOfflineCaching(userInitiated: true) }
                        .disabled(backup.offlineCacheQueuedCount == 0)
                }
                if backup.offlineCacheBytes > 0 {
                    Button("Clear Offline Cache") { backup.clearOfflineCache() }
                        .disabled(backup.state == .backingUp)
                }
            }

            Divider()

            Button("Open Drive Backup") { store.openDriveBackup() }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Button("Backup Settings…") { store.openBackupSettings() }
        }
    }
}
