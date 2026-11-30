import AppKit
import Foundation
import ImageIO
import QuickLookThumbnailing

/// A folder on this Mac (also handy for testing without any cloud account, and for folders
/// that a sync client such as OneDrive or Dropbox already mirrors locally).
struct LocalFolderProvider: CloudProvider {
    var kind: ProviderKind { .local }

    func connect() async throws -> Account {
        let url: URL? = await MainActor.run {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Add Folder"
            panel.message = "Choose a folder containing photos and videos."
            return panel.runModal() == .OK ? panel.url : nil
        }
        guard let url else { throw GalleryError.cancelled }
        return Self.makeAccount(url: url)
    }

    static func makeAccount(url: URL, name: String? = nil) -> Account {
        let path = url.standardizedFileURL.path
        return Account(id: "local:" + String(Hashing.sha256Hex(path).prefix(16)), kind: .local,
                       displayName: name ?? url.lastPathComponent, detail: path,
                       rootPath: path, addedAt: .now)
    }

    /// Cloud folders that the official sync apps already keep on this Mac. Adding one needs no
    /// registration and no extra sign-in: the user is already signed in through that app.
    static func detectSyncedFolders() -> [DetectedFolder] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var found: [DetectedFolder] = []

        func isDirectory(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        // macOS 12.3+ File Provider location used by OneDrive, Google Drive, Dropbox, Box…
        let cloud = home.appendingPathComponent("Library/CloudStorage")
        for name in ((try? fm.contentsOfDirectory(atPath: cloud.path)) ?? []).sorted() where !name.hasPrefix(".") {
            let url = cloud.appendingPathComponent(name)
            guard isDirectory(url) else { continue }
            let parts = name.split(separator: "-", maxSplits: 1).map(String.init)
            let base = parts.first ?? name
            let detail = parts.count > 1 ? parts[1] : nil
            let pretty: String
            let symbol: String
            switch base {
            case "OneDrive": pretty = "OneDrive"; symbol = "cloud.fill"
            case "GoogleDrive": pretty = "Google Drive"; symbol = "internaldrive.fill"
            case "Dropbox": pretty = "Dropbox"; symbol = "shippingbox.fill"
            default: pretty = base; symbol = "folder.fill"
            }
            found.append(DetectedFolder(url: url, name: detail.map { "\(pretty) (\($0))" } ?? pretty, symbol: symbol))
        }

        let icloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if isDirectory(icloud) {
            found.append(DetectedFolder(url: icloud, name: "iCloud Drive", symbol: "icloud.fill"))
        }
        // Older sync clients put the folder directly in the home directory.
        for (folder, title, symbol) in [("OneDrive", "OneDrive", "cloud.fill"), ("Dropbox", "Dropbox", "shippingbox.fill")] {
            let url = home.appendingPathComponent(folder)
            if isDirectory(url), !found.contains(where: { $0.id == url.standardizedFileURL.path }) {
                found.append(DetectedFolder(url: url, name: title, symbol: symbol))
            }
        }
        return found
    }

    func sync(account: Account, cursor: String?, emit: SyncEmit) async throws -> SyncOutcome {
        guard let root = account.rootPath else { throw GalleryError.badResponse }
        let files = Self.scan(root: root)
        let accountID = account.id

        var seen = Set<String>()
        var start = 0
        while start < files.count {
            try Task.checkCancellation()
            let chunk = Array(files[start..<min(start + 300, files.count)])
            start += 300

            // Read metadata for a chunk in parallel; unchanged files hit the in-memory cache.
            let items = await withTaskGroup(of: MediaItem?.self) { group -> [MediaItem] in
                for file in chunk {
                    group.addTask { Self.makeItem(file, accountID: accountID) }
                }
                var out: [MediaItem] = []
                for await item in group { if let item { out.append(item) } }
                return out
            }
            for item in items { seen.insert(item.remoteID) }
            await emit(SyncBatch(upserts: items))
        }
        return SyncOutcome(cursor: nil, authoritativeRemoteIDs: seen)
    }

    func thumbnail(for item: MediaItem, account: Account, maxPixel: Int) async throws -> Data {
        let url = try fileURL(item, account)
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: maxPixel, height: maxPixel),
            scale: 1, representationTypes: .thumbnail)
        let rep = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        guard let data = ImageEncoding.jpeg(rep.cgImage) else { throw GalleryError.badResponse }
        return data
    }

    func access(for item: MediaItem, account: Account) async throws -> MediaAccess {
        MediaAccess(url: try fileURL(item, account))
    }

    /// Moves the file to the Trash. If the folder is kept by OneDrive / Google Drive / Dropbox / iCloud,
    /// the sync app then removes it from the cloud as well.
    func delete(_ item: MediaItem, account: Account) async throws {
        guard let root = account.rootPath else { throw GalleryError.badResponse }
        let url = try fileURL(item, account)
        do {
            try await Task.detached(priority: .userInitiated) {
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    if FileManager.default.fileExists(atPath: root) {
                        return
                    }
                    throw error
                }
            }.value
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            throw error
        } catch {
            // FileProvider / CloudStorage volumes (such as OneDrive) may lack a local .Trash directory
            // for FileManager.trashItem; ask Finder/NSWorkspace to recycle the file instead.
            _ = try await NSWorkspace.shared.recycle([url])
        }
    }

    func disconnect(account: Account) async {}   // nothing stored in the Keychain

    // MARK: Helpers

    private func fileURL(_ item: MediaItem, _ account: Account) throws -> URL {
        guard let root = account.rootPath else { throw GalleryError.badResponse }
        return URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
    }

    private struct ScannedFile {
        let url: URL
        let relative: String
        let created: Date?
        let modified: Date?
        let size: Int
        let isPlaceholder: Bool     // "files on demand": listed locally but not downloaded
    }

    /// Synchronous on purpose: `FileManager.DirectoryEnumerator` can't be iterated from async code.
    private static func scan(root: String) -> [ScannedFile] {
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey,
                                      .fileSizeKey, .fileAllocatedSizeKey]
        guard let e = FileManager.default.enumerator(
            at: rootURL, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }

        let prefix = rootURL.path + "/"
        var out: [ScannedFile] = []
        while let url = e.nextObject() as? URL {
            guard MediaTypes.kind(name: url.lastPathComponent, mime: nil) != nil,
                  let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            out.append(ScannedFile(url: url, relative: String(path.dropFirst(prefix.count)),
                                   created: v.creationDate, modified: v.contentModificationDate,
                                   size: v.fileSize ?? 0,
                                   isPlaceholder: (v.fileAllocatedSize ?? -1) == 0 && (v.fileSize ?? 0) > 0))
        }
        return out
    }

    private static func makeItem(_ file: ScannedFile, accountID: String) -> MediaItem? {
        guard let mediaKind = MediaTypes.kind(name: file.url.lastPathComponent, mime: nil) else { return nil }

        var date = file.created ?? file.modified ?? .now
        var width: Int?, height: Int?
        var lat: Double?, lon: Double?
        // Skip EXIF for online-only placeholders: reading them would download every photo.
        if mediaKind == .photo && !file.isPlaceholder {
            let key = file.relative + "|" + String(Int(file.modified?.timeIntervalSince1970 ?? 0)) + "|" + String(file.size)
            let meta: MetaCache.Meta
            if let hit = metaCache.get(key) {
                meta = hit
            } else {
                meta = imageMeta(file.url)
                metaCache.set(key, meta)
            }
            width = meta.width; height = meta.height
            lat = meta.latitude; lon = meta.longitude
            if let taken = meta.taken { date = taken }
        }
        let folder = (file.relative as NSString).deletingLastPathComponent
        return MediaItem(
            id: MediaItem.makeID(accountID: accountID, remoteID: file.relative),
            accountID: accountID, remoteID: file.relative,
            name: file.url.lastPathComponent, kind: mediaKind, date: date,
            size: Int64(file.size), width: width, height: height, folder: folder,
            mimeType: nil, versionTag: file.modified.map { String(Int($0.timeIntervalSince1970)) },
            latitude: lat, longitude: lon)
    }

    /// Remembers EXIF results (keyed by path + modified time + size) so re-scans only read new files.
    private final class MetaCache: @unchecked Sendable {
        struct Meta { var width: Int?; var height: Int?; var taken: Date?; var latitude: Double?; var longitude: Double? }
        private let lock = NSLock()
        private var entries: [String: Meta] = [:]

        func get(_ key: String) -> Meta? {
            lock.lock(); defer { lock.unlock() }
            return entries[key]
        }
        func set(_ key: String, _ meta: Meta) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = meta
        }
    }
    private static let metaCache = MetaCache()

    private static func imageMeta(_ url: URL) -> MetaCache.Meta {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return MetaCache.Meta()
        }
        var meta = MetaCache.Meta()
        meta.width = props[kCGImagePropertyPixelWidth] as? Int
        meta.height = props[kCGImagePropertyPixelHeight] as? Int
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            meta.taken = DateParsing.exifDate(s)
        }
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
           let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
            let south = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S"
            let west = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W"
            meta.latitude = south ? -lat : lat
            meta.longitude = west ? -lon : lon
        }
        return meta
    }
}
