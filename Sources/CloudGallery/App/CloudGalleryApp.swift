import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Lets the app come to the front and get a menu bar even when launched via `swift run`.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct CloudGalleryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = LibraryStore()

    var body: some Scene {
        WindowGroup("Cloud Gallery") {
            ContentView()
                .environment(store)
                .frame(minWidth: 960, minHeight: 620)
                .task { await store.load() }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Source…") { store.showAddSource = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(after: .pasteboard) {
                Button("Select All Items") { store.selectAll() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                Button("Move to Trash") { store.requestDelete(store.selectedItems) }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(store.selectedIDs.isEmpty)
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
        }
    }
}
