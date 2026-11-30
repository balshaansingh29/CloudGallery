import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Lets the app come to the front and get a menu bar even when launched via `swift run`.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        stripServicesMenu()
        DispatchQueue.main.async { [weak self] in self?.stripServicesMenu() }
        menuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.stripServicesMenu() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        stripServicesMenu()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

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

    var body: some Scene {
        WindowGroup("Cloud Gallery") {
            ContentView()
                .environment(store)
                .tint(accent.color)
                .frame(minWidth: 960, minHeight: 620)
                .trackWindow { updater.mainWindow = $0 }
                .task {
                    await store.load()
                    await AppUpdater.shared.checkOnLaunchIfNeeded()
                }
                .sheet(item: updater.sheetBinding(for: .main)) { sheet in
                    Group {
                        switch sheet {
                        case .update:
                            UpdateSheetView(updater: updater)
                        case .changelog:
                            ChangelogView(updater: updater)
                        }
                    }
                    .tint(accent.color)
                }
                .updateConfirmationAlert(
                    updater: updater,
                    isActive: updater.activeSheet == nil && updater.sheetHost == .main
                )
        }
        .commands {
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

        Settings {
            SettingsView()
                .environment(store)
                .tint(accent.color)
        }
    }
}
