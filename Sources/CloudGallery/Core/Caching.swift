import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Hashing {
    static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum ImageEncoding {
    static func jpeg(_ image: CGImage, quality: CGFloat = 0.82) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

/// Limits concurrent network work (thumbnails) so scrolling doesn't open hundreds of connections.
actor Throttle {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}

/// Memory + disk thumbnail cache with in-flight de-duplication and cancellation when
/// every interested cell has scrolled away.
actor ThumbnailService {
    static let shared = ThumbnailService()

    private let cache = NSCache<NSString, NSImage>()
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private var interest: [String: Int] = [:]
    private var finishedCount = 0
    private let throttle = Throttle(limit: 8)
    nonisolated let directory: URL

    init() {
        let dir = AppPaths.caches.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directory = dir
        cache.totalCostLimit = 256 * 1024 * 1024      // decoded pixels, not item count
    }

    func image(for item: MediaItem, account: Account?, maxPixel: Int = 480) async -> NSImage? {
        let key = Self.key(for: item)
        if let hit = cache.object(forKey: key as NSString) { return hit }

        interest[key, default: 0] += 1
        let task: Task<NSImage?, Never>
        if let existing = inflight[key] {
            task = existing
        } else {
            let dir = directory
            let throttle = self.throttle
            task = Task.detached(priority: .utility) { [weak self] in
                let img = await Self.load(key: key, item: item, account: account,
                                          maxPixel: maxPixel, directory: dir, throttle: throttle)
                await self?.finish(key: key, image: img)
                return img
            }
            inflight[key] = task
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.drop(key) }
        }
    }

    private func finish(key: String, image: NSImage?) {
        inflight[key] = nil
        interest[key] = nil
        if let image {
            cache.setObject(image, forKey: key as NSString,
                            cost: Int(image.size.width * image.size.height * 4))
        }
        // Keep the on-disk cache within the user's limit as it grows.
        finishedCount += 1
        if finishedCount % 300 == 0 {
            Task.detached(priority: .background) { CacheManager.trimThumbnails() }
        }
    }

    private func drop(_ key: String) {
        guard let n = interest[key] else { return }
        if n <= 1 {
            interest[key] = nil
            inflight[key]?.cancel()
            inflight[key] = nil
        } else {
            interest[key] = n - 1
        }
    }

    nonisolated static func key(for item: MediaItem) -> String {
        item.id + "|" + (item.versionTag ?? "")
    }

    private static func load(
        key: String, item: MediaItem, account: Account?, maxPixel: Int,
        directory: URL, throttle: Throttle
    ) async -> NSImage? {
        let file = directory.appendingPathComponent(Hashing.sha256Hex(key) + ".jpg")
        if let data = try? Data(contentsOf: file),
           let img = ImageDecoding.downsampled(data: data, maxPixel: maxPixel) { return img }
        guard let account else { return nil }

        await throttle.acquire()
        if Task.isCancelled { await throttle.release(); return nil }
        do {
            let data = try await Providers.make(account.kind)
                .thumbnail(for: item, account: account, maxPixel: maxPixel)
            await throttle.release()
            // Thumbnails are small; keeping them makes scrolling instant. Can be turned off in Settings.
            if (UserDefaults.standard.object(forKey: "cacheThumbnailsOnDisk") as? Bool) ?? true {
                try? data.write(to: file, options: .atomic)
            }
            // Decode here, off the main thread, so scrolling never stalls on image decoding.
            return ImageDecoding.downsampled(data: data, maxPixel: maxPixel)
        } catch {
            await throttle.release()
            return nil
        }
    }
}

enum ImageDecoding {
    /// Decodes (and downsamples, honouring EXIF orientation) straight from memory.
    static func downsampled(data: Data, maxPixel: Int) -> NSImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Fast downsampled CGImage directly from a local file URL without downloading cloud placeholders.
    static func downsampledCG(url: URL, maxPixel: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
}

/// Streams full-size photos from the cloud straight into memory, like the OneDrive iOS app:
/// nothing is written to disk. The only thing that ever saves an original is `save(_:to:)`,
/// which runs when the user explicitly chooses "Save a Copy…".
actor MediaLoader {
    static let shared = MediaLoader()

    /// Ephemeral session with no URL cache, so responses are never persisted by the system either.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private let cache = NSCache<NSString, NSImage>()      // memory only; evicts under pressure
    private var inflight: [String: Task<NSImage, Error>] = [:]

    init() {
        cache.countLimit = 8
        cache.totalCostLimit = 400 * 1024 * 1024
    }

    func image(for item: MediaItem, account: Account, maxPixel: Int = 4096) async throws -> NSImage {
        let key = ThumbnailService.key(for: item)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if let running = inflight[key] { return try await running.value }

        let task = Task<NSImage, Error> {
            let access = try await Providers.make(account.kind).access(for: item, account: account)
            let data: Data
            if access.url.isFileURL {
                data = try Data(contentsOf: access.url, options: .mappedIfSafe)
            } else {
                var req = URLRequest(url: access.url)
                for (k, v) in access.headers { req.setValue(v, forHTTPHeaderField: k) }
                let (bytes, resp) = try await Self.session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw GalleryError.http(http.statusCode, "")
                }
                data = bytes
            }
            let decoded = await Task.detached(priority: .userInitiated) {
                ImageDecoding.downsampled(data: data, maxPixel: maxPixel)
            }.value
            guard let decoded else { throw GalleryError.unsupported("This image format can't be displayed.") }
            return decoded
        }
        inflight[key] = task
        defer { inflight[key] = nil }

        let img = try await task.value
        cache.setObject(img, forKey: key as NSString, cost: Int(img.size.width * img.size.height * 4))
        return img
    }

    /// Full-resolution bytes, in memory only (used by the editor and Export). Never cached or written to disk.
    func originalData(for item: MediaItem, account: Account) async throws -> Data {
        let access = try await Providers.make(account.kind).access(for: item, account: account)
        if access.url.isFileURL { return try Data(contentsOf: access.url, options: .mappedIfSafe) }
        var req = URLRequest(url: access.url)
        for (k, v) in access.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (bytes, resp) = try await Self.session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw GalleryError.http(http.statusCode, "")
        }
        return bytes
    }

    /// URL (+ auth headers) that AVPlayer can stream from with range requests.
    func streamingAccess(for item: MediaItem, account: Account) async throws -> MediaAccess {
        try await Providers.make(account.kind).access(for: item, account: account)
    }

    /// The only code path that writes an original to disk: an explicit "Save a Copy…".
    func save(_ item: MediaItem, account: Account, to destination: URL) async throws {
        let access = try await Providers.make(account.kind).access(for: item, account: account)
        try? FileManager.default.removeItem(at: destination)
        if access.url.isFileURL {
            try FileManager.default.copyItem(at: access.url, to: destination)
            return
        }
        var req = URLRequest(url: access.url)
        for (k, v) in access.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (tmp, resp) = try await Self.session.download(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw GalleryError.http(http.statusCode, "")
        }
        try FileManager.default.moveItem(at: tmp, to: destination)
    }
}

enum CacheManager {
    private static var thumbsDir: URL { AppPaths.caches.appendingPathComponent("thumbs", isDirectory: true) }

    static func sizeOnDisk() -> Int64 {
        guard let e = FileManager.default.enumerator(
            at: AppPaths.caches, includingPropertiesForKeys: [.fileSizeKey], options: []) else { return 0 }
        var total: Int64 = 0
        while let url = e.nextObject() as? URL {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    static func clear() {
        let fm = FileManager.default
        try? fm.removeItem(at: AppPaths.caches.appendingPathComponent("originals", isDirectory: true)) // legacy
        try? fm.removeItem(at: thumbsDir)
        try? fm.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    /// Keeps the thumbnail cache within the user's limit: when over it, deletes the oldest files down to 80%.
    /// The user's thumbnail-cache limit in bytes, or nil when set to 0 ("no limit").
    static var thumbnailLimitBytes: Int64? {
        let mb = (UserDefaults.standard.object(forKey: "thumbnailCacheLimitMB") as? Int) ?? 300
        return mb <= 0 ? nil : Int64(mb) * 1_000_000
    }

    static func trimThumbnails() {
        guard let maxBytes = thumbnailLimitBytes else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: AppPaths.caches.appendingPathComponent("originals", isDirectory: true)) // legacy
        guard let urls = try? fm.contentsOfDirectory(at: thumbsDir, includingPropertiesForKeys: nil) else { return }
        var files: [(url: URL, size: Int64, date: Date)] = urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (u, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
        }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        guard total > maxBytes else { return }
        files.sort { $0.date < $1.date }
        for f in files {
            if total <= maxBytes / 5 * 4 { break }
            try? fm.removeItem(at: f.url)
            total -= f.size
        }
    }
}
