import AppKit
import Foundation

/// Share sheet and bulk export. Originals are streamed straight to the place the user picked
/// (export) or to a temporary folder that is cleared on next launch (share) — only ever on request.
@MainActor
enum ShareExport {
    private static var stagingRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("CloudGalleryShare", isDirectory: true)
    }

    static func cleanStaging() {
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    /// Copies the originals into a folder the user chooses.
    static func export(_ items: [MediaItem], store: LibraryStore) async {
        guard !items.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = items.count == 1 ? "Choose where to save “\(items[0].name)”."
                                         : "Choose where to save \(items.count) items."
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        let failures = await copy(items, into: folder, store: store, label: "Exporting")
        if failures.isEmpty { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
    }

    /// Stages the originals temporarily, then opens the standard macOS share menu.
    static func share(_ items: [MediaItem], store: LibraryStore) async {
        guard !items.isEmpty else { return }
        cleanStaging()
        let dir = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = await copy(items, into: dir, store: store, label: "Preparing")

        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty, let view = NSApp.keyWindow?.contentView else { return }
        let picker = NSSharingServicePicker(items: files)
        let mouse = view.convert(NSApp.keyWindow?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        picker.show(relativeTo: NSRect(x: mouse.x, y: mouse.y, width: 1, height: 1), of: view, preferredEdge: .minY)
    }

    private static func copy(_ items: [MediaItem], into folder: URL, store: LibraryStore, label: String) async -> [String] {
        var failures: [String] = []
        let total = items.count
        for (i, item) in items.enumerated() {
            store.busyMessage = total == 1 ? "\(label)…" : "\(label) \(i + 1) of \(total)…"
            store.busyProgress = Double(i) / Double(total)
            guard let account = store.account(for: item) else { continue }
            do {
                try await MediaLoader.shared.save(item, account: account, to: uniqueURL(item.name, in: folder))
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
            store.busyProgress = Double(i + 1) / Double(total)
        }
        store.busyMessage = nil
        store.busyProgress = nil
        if !failures.isEmpty { store.operationError = failures.prefix(3).joined(separator: "\n") }
        return failures
    }

    private static func uniqueURL(_ name: String, in folder: URL) -> URL {
        let fm = FileManager.default
        var url = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}
