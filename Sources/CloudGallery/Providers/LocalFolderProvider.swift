import AppKit
import AVFoundation
import CoreServices
import Foundation
import ImageIO
import QuickLookThumbnailing

/// A folder on this Mac (also handy for testing without any cloud account, and for folders
/// that a sync client such as OneDrive or Dropbox already mirrors locally).
struct LocalFolderProvider: CloudProvider {
    static let currentMetadataVersion = 2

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
            let chunk = Array(files[start..<min(start + 240, files.count)])
            start += 240

            // Read metadata for a chunk in parallel; unchanged files hit the in-memory cache.
            let items = await withTaskGroup(of: MediaItem?.self) { group -> [MediaItem] in
                for file in chunk {
                    group.addTask { await Self.makeItem(file, accountID: accountID) }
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

    /// Backfills EXIF, QuickTime, or non-downloading Spotlight metadata for already-cataloged local items.
    static func enrichMetadata(for item: MediaItem, account: Account) async -> MediaItem? {
        guard account.kind == .local, let root = account.rootPath else { return nil }
        let url = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .creationDateKey, .contentModificationDateKey,
            .fileSizeKey, .fileAllocatedSizeKey, .ubiquitousItemDownloadingStatusKey
        ]
        guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true else { return nil }
        let isPlaceholder = isCloudPlaceholder(url, resourceValues: v)

        let existingVer = item.metadataVersion ?? 0
        if isPlaceholder && existingVer >= 1 { return nil }
        if !isPlaceholder && existingVer >= currentMetadataVersion { return nil }

        let file = ScannedFile(
            url: url,
            relative: item.remoteID,
            created: v.creationDate,
            modified: v.contentModificationDate,
            size: v.fileSize ?? Int(item.size),
            isPlaceholder: isPlaceholder
        )
        guard let scanned = await makeItem(file, accountID: account.id) else { return nil }

        var updated = item
        if let w = scanned.width { updated.width = w }
        if let h = scanned.height { updated.height = h }
        if scanned.date != item.date,
           scanned.date != (v.creationDate ?? v.contentModificationDate ?? .now) {
            updated.date = scanned.date
        }
        if PlaceKey.isValid(scanned.latitude, scanned.longitude) {
            updated.latitude = scanned.latitude
            updated.longitude = scanned.longitude
        }
        if let d = scanned.duration, d > 0 { updated.duration = d }
        if let make = scanned.cameraMake { updated.cameraMake = make }
        if let model = scanned.cameraModel { updated.cameraModel = model }
        if let lens = scanned.lensModel { updated.lensModel = lens }
        if let fl = scanned.focalLength { updated.focalLength = fl }
        if let ap = scanned.aperture { updated.aperture = ap }
        if let exp = scanned.exposureTime { updated.exposureTime = exp }
        if let iso = scanned.iso { updated.iso = iso }
        if let loc = scanned.locationName { updated.locationName = loc }
        updated.metadataVersion = scanned.metadataVersion
        return updated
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

    private struct ScannedFile: Sendable {
        let url: URL
        let relative: String
        let created: Date?
        let modified: Date?
        let size: Int
        let isPlaceholder: Bool     // "files on demand": listed locally but not downloaded
    }

    static func isCloudPlaceholder(_ url: URL, resourceValues: URLResourceValues? = nil) -> Bool {
        let keys: Set<URLResourceKey> = [.fileAllocatedSizeKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
        guard let v = resourceValues ?? (try? url.resourceValues(forKeys: keys)) else { return false }
        if let status = v.ubiquitousItemDownloadingStatus, status == .notDownloaded { return true }
        return (v.fileAllocatedSize ?? -1) == 0 && (v.fileSize ?? 0) > 0
    }

    /// Synchronous on purpose: `FileManager.DirectoryEnumerator` can't be iterated from async code.
    private static func scan(root: String) -> [ScannedFile] {
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .creationDateKey, .contentModificationDateKey,
            .fileSizeKey, .fileAllocatedSizeKey, .ubiquitousItemDownloadingStatusKey
        ]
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
                                   isPlaceholder: isCloudPlaceholder(url, resourceValues: v)))
        }
        return out
    }

    private static func makeItem(_ file: ScannedFile, accountID: String) async -> MediaItem? {
        guard let mediaKind = MediaTypes.kind(name: file.url.lastPathComponent, mime: nil) else { return nil }

        let key = file.relative
            + "|" + String(Int(file.modified?.timeIntervalSince1970 ?? 0))
            + "|" + String(file.size)
            + (file.isPlaceholder ? "|ph1" : "|dl\(currentMetadataVersion)")

        let meta: MetaCache.Meta
        if let hit = metaCache.get(key) {
            meta = hit
        } else {
            if file.isPlaceholder {
                // Never read file contents of online-only placeholders; Spotlight MDItem is local-only and zero-download.
                meta = spotlightMeta(file.url)
            } else {
                let primary: MetaCache.Meta = mediaKind == .photo
                    ? imageMeta(file.url)
                    : await videoMeta(file.url)
                let fallback = spotlightMeta(file.url)
                meta = primary.merged(with: fallback)
            }
            metaCache.set(key, meta)
        }

        let date = meta.taken ?? file.created ?? file.modified ?? .now
        let folder = (file.relative as NSString).deletingLastPathComponent
        return MediaItem(
            id: MediaItem.makeID(accountID: accountID, remoteID: file.relative),
            accountID: accountID,
            remoteID: file.relative,
            name: file.url.lastPathComponent,
            kind: mediaKind,
            date: date,
            size: Int64(file.size),
            width: meta.width,
            height: meta.height,
            folder: folder,
            mimeType: nil,
            versionTag: file.modified.map { String(Int($0.timeIntervalSince1970)) },
            latitude: meta.latitude,
            longitude: meta.longitude,
            duration: meta.duration,
            cameraMake: meta.cameraMake,
            cameraModel: meta.cameraModel,
            lensModel: meta.lensModel,
            focalLength: meta.focalLength,
            aperture: meta.aperture,
            exposureTime: meta.exposureTime,
            iso: meta.iso,
            locationName: meta.locationName,
            metadataVersion: file.isPlaceholder ? 1 : currentMetadataVersion
        )
    }

    /// Remembers metadata results (keyed by path + modified time + size + placeholder state) so re-scans only read new files.
    private final class MetaCache: @unchecked Sendable {
        struct Meta: Sendable {
            var width: Int?
            var height: Int?
            var taken: Date?
            var latitude: Double?
            var longitude: Double?
            var duration: Double?
            var cameraMake: String?
            var cameraModel: String?
            var lensModel: String?
            var focalLength: Double?
            var aperture: Double?
            var exposureTime: Double?
            var iso: Int?
            var locationName: String?

            func merged(with fallback: Meta) -> Meta {
                var out = self
                if out.width == nil { out.width = fallback.width }
                if out.height == nil { out.height = fallback.height }
                if out.taken == nil { out.taken = fallback.taken }
                if !PlaceKey.isValid(out.latitude, out.longitude), PlaceKey.isValid(fallback.latitude, fallback.longitude) {
                    out.latitude = fallback.latitude
                    out.longitude = fallback.longitude
                }
                if out.duration == nil { out.duration = fallback.duration }
                if out.cameraMake == nil { out.cameraMake = fallback.cameraMake }
                if out.cameraModel == nil { out.cameraModel = fallback.cameraModel }
                if out.lensModel == nil { out.lensModel = fallback.lensModel }
                if out.focalLength == nil { out.focalLength = fallback.focalLength }
                if out.aperture == nil { out.aperture = fallback.aperture }
                if out.exposureTime == nil { out.exposureTime = fallback.exposureTime }
                if out.iso == nil { out.iso = fallback.iso }
                if out.locationName == nil { out.locationName = fallback.locationName }
                return out
            }
        }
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

    private static func cleanString(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        return s
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func imageMeta(_ url: URL) -> MetaCache.Meta {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any] else {
            return MetaCache.Meta()
        }
        var meta = MetaCache.Meta()
        var w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        var h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        if let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(orient) {
            swap(&w, &h)
        }
        meta.width = w
        meta.height = h

        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exifAux = props["{ExifAux}" as CFString] as? [CFString: Any]

        let dateCandidates = [
            exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
            exif?[kCGImagePropertyExifDateTimeDigitized] as? String,
            tiff?[kCGImagePropertyTIFFDateTime] as? String
        ]
        for candidate in dateCandidates {
            if let s = cleanString(candidate),
               let parsed = DateParsing.exifDate(s) ?? DateParsing.iso(s) {
                meta.taken = parsed
                break
            }
        }

        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let rawLat = doubleValue(gps[kCGImagePropertyGPSLatitude]),
           let rawLon = doubleValue(gps[kCGImagePropertyGPSLongitude]) {
            let south = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S"
            let west = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W"
            let lat = south ? -abs(rawLat) : rawLat
            let lon = west ? -abs(rawLon) : rawLon
            if PlaceKey.isValid(lat, lon) {
                meta.latitude = lat
                meta.longitude = lon
            }
        }

        meta.cameraMake = cleanString(tiff?[kCGImagePropertyTIFFMake])
        meta.cameraModel = cleanString(tiff?[kCGImagePropertyTIFFModel])
        meta.lensModel = cleanString(exif?[kCGImagePropertyExifLensModel])
            ?? cleanString(exifAux?["LensModel" as CFString])

        if let fl = doubleValue(exif?[kCGImagePropertyExifFocalLength])
            ?? doubleValue(exif?[kCGImagePropertyExifFocalLenIn35mmFilm]), fl > 0 {
            meta.focalLength = fl
        }
        if let fn = doubleValue(exif?[kCGImagePropertyExifFNumber]), fn > 0 {
            meta.aperture = fn
        } else if let av = doubleValue(exif?[kCGImagePropertyExifApertureValue]), av > 0 {
            meta.aperture = pow(2.0, av / 2.0)
        }
        if let exp = doubleValue(exif?[kCGImagePropertyExifExposureTime]), exp > 0 {
            meta.exposureTime = exp
        }
        if let isoArr = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = isoArr.first?.intValue, first > 0 {
            meta.iso = first
        } else if let isoSingle = (exif?[kCGImagePropertyExifISOSpeedRatings] as? NSNumber)?.intValue, isoSingle > 0 {
            meta.iso = isoSingle
        }
        return meta
    }

    private static func videoMeta(_ url: URL) async -> MetaCache.Meta {
        var meta = MetaCache.Meta()
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

        if let dur = try? await asset.load(.duration), dur.isNumeric && !dur.isIndefinite {
            let seconds = CMTimeGetSeconds(dur)
            if seconds.isFinite && seconds > 0 {
                meta.duration = seconds
            }
        }

        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            let natural = (try? await track.load(.naturalSize)) ?? .zero
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let rect = CGRect(origin: .zero, size: natural).applying(transform)
            let w = Int(abs(rect.width).rounded())
            let h = Int(abs(rect.height).rounded())
            if w > 0 && h > 0 {
                meta.width = w
                meta.height = h
            }
        }

        if let creationItem = try? await asset.load(.creationDate),
           let date = try? await creationItem.load(.dateValue) {
            meta.taken = date
        }

        var items: [AVMetadataItem] = []
        if let common = try? await asset.load(.commonMetadata) { items.append(contentsOf: common) }
        if let specific = try? await asset.load(.metadata) { items.append(contentsOf: specific) }

        for item in items {
            let cid = item.commonKey
            let keyString = (item.key as? String) ?? ""
            let idString = item.identifier?.rawValue ?? ""

            if !PlaceKey.isValid(meta.latitude, meta.longitude),
               cid == .commonKeyLocation
                || idString == AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue
                || keyString == "©xyz" {
                if let locStr = try? await item.load(.stringValue),
                   let (lat, lon) = parseISO6709(locStr),
                   PlaceKey.isValid(lat, lon) {
                    meta.latitude = lat
                    meta.longitude = lon
                }
            } else if meta.cameraMake == nil,
                      cid == .commonKeyMake || idString == AVMetadataIdentifier.quickTimeMetadataMake.rawValue {
                meta.cameraMake = cleanString(try? await item.load(.stringValue))
            } else if meta.cameraModel == nil,
                      cid == .commonKeyModel || idString == AVMetadataIdentifier.quickTimeMetadataModel.rawValue {
                meta.cameraModel = cleanString(try? await item.load(.stringValue))
            } else if meta.taken == nil, cid == .commonKeyCreationDate {
                if let d = try? await item.load(.dateValue) {
                    meta.taken = d
                } else if let s = try? await item.load(.stringValue), let d = DateParsing.iso(s) {
                    meta.taken = d
                }
            }
        }
        return meta
    }

    private static func spotlightMeta(_ url: URL) -> MetaCache.Meta {
        guard let md = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else {
            return MetaCache.Meta()
        }
        let keys: [CFString] = [
            kMDItemPixelWidth,
            kMDItemPixelHeight,
            kMDItemDurationSeconds,
            kMDItemContentCreationDate,
            kMDItemLatitude,
            kMDItemLongitude,
            kMDItemAcquisitionMake,
            kMDItemAcquisitionModel,
            kMDItemFocalLength,
            kMDItemFNumber,
            kMDItemExposureTimeSeconds,
            kMDItemISOSpeed,
            kMDItemNamedLocation,
            kMDItemCity,
            kMDItemStateOrProvince,
            kMDItemCountry
        ]
        guard let attrs = MDItemCopyAttributes(md, keys as CFArray) as? [CFString: Any] else {
            return MetaCache.Meta()
        }

        var meta = MetaCache.Meta()
        if let w = (attrs[kMDItemPixelWidth] as? NSNumber)?.intValue, w > 0 { meta.width = w }
        if let h = (attrs[kMDItemPixelHeight] as? NSNumber)?.intValue, h > 0 { meta.height = h }
        if let d = doubleValue(attrs[kMDItemDurationSeconds]), d > 0 { meta.duration = d }
        if let date = attrs[kMDItemContentCreationDate] as? Date { meta.taken = date }
        if let lat = doubleValue(attrs[kMDItemLatitude]),
           let lon = doubleValue(attrs[kMDItemLongitude]),
           PlaceKey.isValid(lat, lon) {
            meta.latitude = lat
            meta.longitude = lon
        }
        meta.cameraMake = cleanString(attrs[kMDItemAcquisitionMake])
        meta.cameraModel = cleanString(attrs[kMDItemAcquisitionModel])
        if let fl = doubleValue(attrs[kMDItemFocalLength]), fl > 0 { meta.focalLength = fl }
        if let fn = doubleValue(attrs[kMDItemFNumber]), fn > 0 { meta.aperture = fn }
        if let exp = doubleValue(attrs[kMDItemExposureTimeSeconds]), exp > 0 { meta.exposureTime = exp }
        if let iso = (attrs[kMDItemISOSpeed] as? NSNumber)?.intValue, iso > 0 { meta.iso = iso }

        let named = cleanString(attrs[kMDItemNamedLocation])
        let city = cleanString(attrs[kMDItemCity])
        let state = cleanString(attrs[kMDItemStateOrProvince])
        let country = cleanString(attrs[kMDItemCountry])
        var parts: [String] = []
        for piece in [city ?? named, (city != nil ? nil : state), country].compactMap({ $0 }) {
            if !parts.contains(where: { $0.caseInsensitiveCompare(piece) == .orderedSame }) {
                parts.append(piece)
            }
        }
        if !parts.isEmpty {
            meta.locationName = parts.joined(separator: ", ")
        }
        return meta
    }

    private static func parseISO6709(_ s: String) -> (Double, Double)? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let chars = Array(trimmed)
        guard let firstSign = chars.first, firstSign == "+" || firstSign == "-" else { return nil }

        var idx = 1
        while idx < chars.count, chars[idx].isNumber || chars[idx] == "." {
            idx += 1
        }
        guard idx < chars.count, chars[idx] == "+" || chars[idx] == "-" else { return nil }
        let latStr = String(chars[0..<idx])

        let lonStart = idx
        idx += 1
        while idx < chars.count, chars[idx].isNumber || chars[idx] == "." {
            idx += 1
        }
        let lonStr = String(chars[lonStart..<idx])
        guard let lat = Double(latStr), let lon = Double(lonStr) else { return nil }
        return (lat, lon)
    }
}
