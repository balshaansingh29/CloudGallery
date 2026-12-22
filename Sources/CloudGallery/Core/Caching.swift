import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

enum Hashing {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in bytes {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func sha256Hex(_ s: String) -> String {
        hexString(SHA256.hash(data: Data(s.utf8)))
    }
}

private final class SendableImageCache: @unchecked Sendable {
    let raw = NSCache<NSString, NSImage>()

    init(countLimit: Int, totalCostLimit: Int) {
        raw.countLimit = countLimit
        raw.totalCostLimit = totalCostLimit
    }

    func object(forKey key: String) -> NSImage? {
        raw.object(forKey: key as NSString)
    }

    func setObject(_ image: NSImage, forKey key: String) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        raw.setObject(image, forKey: key as NSString, cost: cost)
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

    private nonisolated let cache = SendableImageCache(countLimit: 2000, totalCostLimit: 256 * 1024 * 1024)
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private var interest: [String: Int] = [:]
    private let throttle = Throttle(limit: 8)
    nonisolated let directory: URL

    init() {
        let dir = AppPaths.caches.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directory = dir
    }

    nonisolated func cachedImage(for item: MediaItem) -> NSImage? {
        cache.object(forKey: Self.key(for: item))
    }

    func image(for item: MediaItem, account: Account?, maxPixel: Int = 480) async -> NSImage? {
        let key = Self.key(for: item)
        if let hit = cache.object(forKey: key) { return hit }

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
            cache.setObject(image, forKey: key)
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
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe),
           let img = ImageDecoding.downsampled(data: data, maxPixel: maxPixel) { return img }

        // Prefer an already-downloaded copy from offline pre-cache or a connected backup drive
        // before requesting a thumbnail over the network.
        if let downloaded = LocalCopyIndex.shared.downloadedURL(for: item) {
            let localImage: NSImage?
            if item.kind == .photo, let cg = ImageDecoding.downsampledCG(url: downloaded, maxPixel: maxPixel) {
                localImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            } else if item.kind == .video {
                localImage = await VideoFrameService.thumbnailFromLocalFile(url: downloaded, maxPixel: maxPixel)
            } else {
                localImage = nil
            }
            if let localImage {
                if (UserDefaults.standard.object(forKey: "cacheThumbnailsOnDisk") as? Bool) ?? true,
                   let cg = localImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
                   let jpeg = ImageEncoding.jpeg(cg, quality: 0.82),
                   (try? jpeg.write(to: file, options: .atomic)) != nil {
                    CacheManager.noteDiskWrite()
                }
                return localImage
            }
        }

        guard let account else { return nil }

        await throttle.acquire()
        if Task.isCancelled { await throttle.release(); return nil }
        do {
            let data = try await Providers.make(account.kind)
                .thumbnail(for: item, account: account, maxPixel: maxPixel)
            await throttle.release()
            // Thumbnails are small; keeping them makes scrolling instant. Can be turned off in Settings.
            if (UserDefaults.standard.object(forKey: "cacheThumbnailsOnDisk") as? Bool) ?? true {
                if (try? data.write(to: file, options: .atomic)) != nil {
                    CacheManager.noteDiskWrite()
                }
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

/// Re-evicts macOS File Provider / iCloud Drive placeholders that were temporarily materialized while
/// sampling frames from online-only videos, so scanned videos do not stay permanently downloaded on disk.
actor CloudPlaceholderEvictor {
    static let shared = CloudPlaceholderEvictor()

    private var activeReaders: [String: Int] = [:]
    private var pendingEvictions: [String: URL] = [:]
    private var retryTasks: [String: Task<Void, Never>] = [:]

    func beginAccess(url: URL) {
        let key = url.path
        activeReaders[key, default: 0] += 1
        pendingEvictions[key] = url
        retryTasks[key]?.cancel()
        retryTasks[key] = nil
    }

    func endAccessAndEvict(url: URL) async {
        let key = url.path
        let next = max(0, (activeReaders[key] ?? 1) - 1)
        if next == 0 {
            activeReaders.removeValue(forKey: key)
        } else {
            activeReaders[key] = next
            return
        }

        pendingEvictions[key] = url
        if Self.tryEvictNow(url: url) {
            pendingEvictions.removeValue(forKey: key)
            return
        }

        // Brief grace period for AVURLAsset / fileproviderd to release file descriptors.
        try? await Task.sleep(nanoseconds: 300_000_000)
        if activeReaders[key] != nil { return }
        if Self.tryEvictNow(url: url) {
            pendingEvictions.removeValue(forKey: key)
            return
        }

        // If File Provider is still finishing a background download after a timeout or cancel,
        // keep checking briefly so the completed download gets evicted back to cloud-only.
        scheduleRetry(forKey: key, url: url)
    }

    func evictAllPending() {
        for (key, url) in pendingEvictions {
            guard activeReaders[key] == nil else { continue }
            if Self.tryEvictNow(url: url) {
                pendingEvictions.removeValue(forKey: key)
                retryTasks[key]?.cancel()
                retryTasks.removeValue(forKey: key)
            }
        }
    }

    private func scheduleRetry(forKey key: String, url: URL) {
        retryTasks[key]?.cancel()
        retryTasks[key] = Task.detached(priority: .utility) { [weak self] in
            let delaysNs: [UInt64] = [
                1_000_000_000,
                2_000_000_000,
                4_000_000_000,
                8_000_000_000,
                15_000_000_000,
                25_000_000_000,
                35_000_000_000
            ]
            for delay in delaysNs {
                try? await Task.sleep(nanoseconds: delay)
                if Task.isCancelled { return }
                let canAttempt = await self?.shouldAttemptRetry(forKey: key) ?? false
                guard canAttempt else { return }

                var fresh = URL(fileURLWithPath: url.path)
                fresh.removeAllCachedResourceValues()
                let vals = try? fresh.resourceValues(forKeys: [.ubiquitousItemIsDownloadingKey])
                let stillDownloading = vals?.ubiquitousItemIsDownloading == true
                if !stillDownloading || delay >= 15_000_000_000 {
                    if Self.tryEvictNow(url: fresh) {
                        await self?.markEvicted(forKey: key)
                        return
                    }
                }
            }
            await self?.clearRetryTask(forKey: key)
        }
    }

    private func shouldAttemptRetry(forKey key: String) -> Bool {
        activeReaders[key] == nil
    }

    private func markEvicted(forKey key: String) {
        pendingEvictions.removeValue(forKey: key)
        retryTasks.removeValue(forKey: key)
    }

    private func clearRetryTask(forKey key: String) {
        retryTasks.removeValue(forKey: key)
    }

    nonisolated static func tryEvictNow(url: URL) -> Bool {
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        guard FileManager.default.fileExists(atPath: fresh.path) else { return true }
        if VideoFrameService.isCloudPlaceholder(url: fresh) { return true }
        guard let vals = try? fresh.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemHasUnresolvedConflictsKey
        ]), vals.isUbiquitousItem == true else {
            return true
        }
        guard vals.ubiquitousItemIsUploaded != false,
              vals.ubiquitousItemHasUnresolvedConflicts != true else {
            return false
        }
        try? FileManager.default.evictUbiquitousItem(at: fresh)
        fresh.removeAllCachedResourceValues()
        return VideoFrameService.isCloudPlaceholder(url: fresh)
    }
}

/// Extracts and caches individual upright video frames for face detection, crops, and previews.
/// Reads already-downloaded local files by default; when the user enables slow cloud video scanning,
/// streams coarse frames from online videos without leaving full copies downloaded on disk.
actor VideoFrameService {
    static let shared = VideoFrameService()

    private nonisolated let cache = SendableImageCache(countLimit: 800, totalCostLimit: 128 * 1024 * 1024)
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    nonisolated let diskDirectory: URL

    init() {
        let dir = AppPaths.caches.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        diskDirectory = dir
    }

    nonisolated func cachedImage(for item: MediaItem, frameTime: Double?, maxPixel: Int = 960) -> NSImage? {
        guard let frameTime, item.kind == .video else {
            return ThumbnailService.shared.cachedImage(for: item)
        }
        return cache.object(forKey: Self.frameCacheKey(item: item, frameTime: frameTime, maxPixel: maxPixel))
    }

    nonisolated static func isCloudPlaceholder(url: URL) -> Bool {
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        guard let vals = try? fresh.resourceValues(forKeys: [
            .fileAllocatedSizeKey, .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ]) else { return false }
        if vals.isUbiquitousItem == true,
           vals.ubiquitousItemDownloadingStatus == .notDownloaded {
            return true
        }
        let allocated = vals.fileAllocatedSize ?? -1
        let size = vals.fileSize ?? 0
        return allocated == 0 && size > 0
    }

    /// Returns an already-downloaded local file URL if available — checking in order:
    /// 1. A materialized file on a local / File Provider source (skipping cloud-only placeholders).
    /// 2. The offline backup pre-cache.
    /// 3. A connected external backup drive copy matching the item's current version and size.
    nonisolated static func localDownloadedURL(
        for item: MediaItem,
        account: Account?,
        localCopies: LocalCopySnapshot? = nil
    ) -> URL? {
        if let account, account.kind == .local, let root = account.rootPath {
            let url = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
            if let vals = try? url.resourceValues(forKeys: [
                .fileAllocatedSizeKey, .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
            ]) {
                let notDownloaded = vals.isUbiquitousItem == true
                    && vals.ubiquitousItemDownloadingStatus == .notDownloaded
                let allocated = vals.fileAllocatedSize ?? -1
                let size = vals.fileSize ?? 0
                if !notDownloaded && (allocated > 0 || size == 0) {
                    return url
                }
            }
        }
        return (localCopies ?? LocalCopyIndex.shared.current()).downloadedURL(for: item)
    }

    static func thumbnailFromLocalFile(url: URL, maxPixel: Int) async -> NSImage? {
        await loadFrame(asset: AVURLAsset(url: url), frameTime: 0.1, maxPixel: maxPixel)
    }

    /// Samples upright frames across a local video for face detection.
    static func extractScanFrames(url: URL, maxFrames: Int = 8, maxPixel: Int = 960) async -> [(image: CGImage, frameTime: Double)] {
        await extractScanFrames(asset: AVURLAsset(url: url), maxFrames: maxFrames, maxPixel: maxPixel)
    }

    /// Gently streams a small set of upright frames from a cloud or online-only video with a bounded timeout.
    /// Any already-downloaded local copy (local folder, offline cache, or connected backup drive) is used directly.
    /// Any File Provider / iCloud Drive placeholder temporarily materialized for reading is evicted back to cloud-only.
    static func extractOnlineScanFrames(
        item: MediaItem,
        account: Account?,
        maxFrames: Int = 4,
        maxPixel: Int = 960,
        timeoutSeconds: Double = 22,
        localCopies: LocalCopySnapshot? = nil
    ) async -> [(image: CGImage, frameTime: Double)]? {
        if let downloaded = Self.localDownloadedURL(for: item, account: account, localCopies: localCopies) {
            let frames = await extractScanFrames(url: downloaded, maxFrames: maxFrames, maxPixel: maxPixel)
            return frames.isEmpty ? nil : frames
        }

        guard let account else { return nil }

        let localPlaceholderURL: URL? = {
            guard account.kind == .local, let root = account.rootPath else { return nil }
            let url = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
            return isCloudPlaceholder(url: url) ? url : nil
        }()

        if let localPlaceholderURL {
            await CloudPlaceholderEvictor.shared.beginAccess(url: localPlaceholderURL)
        }

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func take() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let releaseOnce = OnceFlag()

        let frames: [(image: CGImage, frameTime: Double)]? = await withTaskCancellationHandler {
            await withTimeout(seconds: timeoutSeconds) {
                let access: MediaAccess
                if account.kind == .local, let root = account.rootPath {
                    access = MediaAccess(url: URL(fileURLWithPath: root).appendingPathComponent(item.remoteID))
                } else if let remote = try? await MediaLoader.shared.streamingAccess(for: item, account: account) {
                    access = remote
                } else {
                    return nil
                }
                if Task.isCancelled { return nil }

                let options: [String: Any]? = access.headers.isEmpty
                    ? nil : ["AVURLAssetHTTPHeaderFieldsKey": access.headers]
                let asset = AVURLAsset(url: access.url, options: options)
                let frames = await extractScanFrames(asset: asset, maxFrames: maxFrames, maxPixel: maxPixel)
                return frames.isEmpty ? nil : frames
            }
        } onCancel: {
            if let localPlaceholderURL, releaseOnce.take() {
                Task.detached(priority: .utility) {
                    await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: localPlaceholderURL)
                }
            }
        }

        if let localPlaceholderURL, releaseOnce.take() {
            await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: localPlaceholderURL)
        }
        return frames
    }

    private static func extractScanFrames(
        asset: AVURLAsset,
        maxFrames: Int,
        maxPixel: Int
    ) async -> [(image: CGImage, frameTime: Double)] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        return await withTaskCancellationHandler {
            guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
                return []
            }

            let rawDuration = (try? await asset.load(.duration).seconds) ?? 0
            let duration = (rawDuration.isFinite && rawDuration > 0) ? rawDuration : 0
            let sampleTimes = scanTimestamps(forDuration: duration, maxFrames: maxFrames)

            var frames: [(image: CGImage, frameTime: Double)] = []
            frames.reserveCapacity(sampleTimes.count)
            var seenActual: [Double] = []

            for t in sampleTimes {
                if Task.isCancelled { break }
                let req = CMTime(seconds: t, preferredTimescale: 600)
                if let result = try? await generator.image(at: req) {
                    let actualSec = result.actualTime.seconds
                    let sec = (actualSec.isFinite && actualSec >= 0) ? actualSec : t
                    if !seenActual.contains(where: { abs($0 - sec) < 0.25 }) {
                        seenActual.append(sec)
                        frames.append((image: result.image, frameTime: sec))
                    }
                }
            }
            return frames
        } onCancel: {
            generator.cancelAllCGImageGeneration()
            asset.cancelLoading()
        }
    }

    private static func withTimeout<T: Sendable>(
        seconds: Double,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func scanTimestamps(forDuration duration: Double, maxFrames: Int) -> [Double] {
        guard duration > 0 else { return [0] }
        let fractions: [Double]
        if maxFrames <= 4 {
            if duration <= 1.5 {
                fractions = [0.3]
            } else if duration <= 6.0 {
                fractions = [0.12, 0.55]
            } else if duration <= 25.0 {
                fractions = [0.10, 0.42, 0.78]
            } else {
                fractions = [0.08, 0.34, 0.62, 0.88]
            }
        } else if duration <= 1.2 {
            fractions = [0.3]
        } else if duration <= 4.0 {
            fractions = [0.1, 0.5, 0.85]
        } else if duration <= 20.0 {
            fractions = [0.06, 0.25, 0.48, 0.72, 0.90]
        } else if duration <= 90.0 {
            fractions = [0.04, 0.16, 0.30, 0.45, 0.60, 0.75, 0.90]
        } else {
            fractions = [0.03, 0.13, 0.25, 0.38, 0.52, 0.66, 0.80, 0.92]
        }

        let maxTime = max(0, duration - 0.1)
        var times: [Double] = []
        for f in fractions.prefix(maxFrames) {
            let t = min(maxTime, max(0, duration * f))
            if let last = times.last, abs(t - last) < 0.4 { continue }
            times.append(t)
        }
        return times.isEmpty ? [0] : times
    }

    nonisolated private static func frameCacheKey(item: MediaItem, frameTime: Double, maxPixel: Int) -> String {
        let timeMs = Int((frameTime * 1000).rounded())
        return "\(ThumbnailService.key(for: item))|t\(timeMs)|\(maxPixel)"
    }

    nonisolated private func diskFrameURL(for key: String) -> URL {
        diskDirectory.appendingPathComponent("vf_" + Hashing.sha256Hex(key) + ".jpg")
    }

    /// Caches a scanned frame (e.g. from an online cloud video where a face was kept) so People crops
    /// and inspection overlays open instantly without re-streaming the video.
    func cacheFrame(_ cgImage: CGImage, for item: MediaItem, frameTime: Double, maxPixel: Int = 960) {
        let key = Self.frameCacheKey(item: item, frameTime: frameTime, maxPixel: maxPixel)
        let ns = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(ns, forKey: key)
        if (UserDefaults.standard.object(forKey: "cacheThumbnailsOnDisk") as? Bool) ?? true,
           let jpeg = ImageEncoding.jpeg(cgImage, quality: 0.82) {
            let dest = diskFrameURL(for: key)
            Task.detached(priority: .background) {
                if (try? jpeg.write(to: dest, options: .atomic)) != nil {
                    CacheManager.noteDiskWrite()
                }
            }
        }
    }

    func image(for item: MediaItem, account: Account?, frameTime: Double?, maxPixel: Int = 960) async -> NSImage? {
        guard let frameTime, item.kind == .video else {
            return await ThumbnailService.shared.image(for: item, account: account, maxPixel: maxPixel)
        }

        let key = Self.frameCacheKey(item: item, frameTime: frameTime, maxPixel: maxPixel)
        if let hit = cache.object(forKey: key) { return hit }

        let diskURL = diskFrameURL(for: key)
        // Also check the standard 960px cached scan frame if a higher maxPixel wasn't cached yet.
        let scanDiskURL = maxPixel != 960
            ? diskFrameURL(for: Self.frameCacheKey(item: item, frameTime: frameTime, maxPixel: 960))
            : diskURL

        let localURL = Self.localDownloadedURL(for: item, account: account)
        let task: Task<NSImage?, Never>
        if let existing = inflight[key] {
            task = existing
        } else {
            let cacheOnDisk = (UserDefaults.standard.object(forKey: "cacheThumbnailsOnDisk") as? Bool) ?? true
            task = Task.detached(priority: .utility) { [weak self] in
                if let data = try? Data(contentsOf: diskURL, options: .mappedIfSafe),
                   let img = ImageDecoding.downsampled(data: data, maxPixel: maxPixel) {
                    await self?.finish(key: key, image: img)
                    return img
                }
                if scanDiskURL != diskURL,
                   let data = try? Data(contentsOf: scanDiskURL, options: .mappedIfSafe),
                   let img = ImageDecoding.downsampled(data: data, maxPixel: maxPixel) {
                    await self?.finish(key: key, image: img)
                    return img
                }

                let img: NSImage?
                if let localURL {
                    img = await Self.loadFrame(asset: AVURLAsset(url: localURL), frameTime: frameTime, maxPixel: maxPixel)
                } else if let account {
                    let access: MediaAccess?
                    let localPlaceholderURL: URL?
                    if account.kind == .local, let root = account.rootPath {
                        let fileURL = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
                        localPlaceholderURL = Self.isCloudPlaceholder(url: fileURL) ? fileURL : nil
                        access = MediaAccess(url: fileURL)
                    } else {
                        localPlaceholderURL = nil
                        access = try? await MediaLoader.shared.streamingAccess(for: item, account: account)
                    }
                    if let localPlaceholderURL {
                        await CloudPlaceholderEvictor.shared.beginAccess(url: localPlaceholderURL)
                    }
                    if let access {
                        let opts: [String: Any]? = access.headers.isEmpty
                            ? nil : ["AVURLAssetHTTPHeaderFieldsKey": access.headers]
                        img = await Self.loadFrame(asset: AVURLAsset(url: access.url, options: opts),
                                                   frameTime: frameTime, maxPixel: maxPixel)
                        if let img, cacheOnDisk,
                           let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
                           let jpeg = ImageEncoding.jpeg(cg, quality: 0.82) {
                            if (try? jpeg.write(to: diskURL, options: .atomic)) != nil {
                                CacheManager.noteDiskWrite()
                            }
                        }
                    } else {
                        img = nil
                    }
                    if let localPlaceholderURL {
                        await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: localPlaceholderURL)
                    }
                } else {
                    img = nil
                }

                await self?.finish(key: key, image: img)
                return img
            }
            inflight[key] = task
        }

        if let extracted = await task.value {
            return extracted
        }
        return await ThumbnailService.shared.image(for: item, account: account, maxPixel: maxPixel)
    }

    private func finish(key: String, image: NSImage?) {
        inflight[key] = nil
        if let image {
            cache.setObject(image, forKey: key)
        }
    }

    private static func loadFrame(asset: AVURLAsset, frameTime: Double, maxPixel: Int) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        let target = CMTime(seconds: max(0, frameTime), preferredTimescale: 600)
        if let result = try? await generator.image(at: target) {
            return NSImage(cgImage: result.image, size: NSSize(width: result.image.width, height: result.image.height))
        }

        // Retry with small tolerance in case container seek precision fails near stream boundaries.
        let fallbackTol = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = fallbackTol
        generator.requestedTimeToleranceAfter = fallbackTol
        if let result = try? await generator.image(at: target) {
            return NSImage(cgImage: result.image, size: NSSize(width: result.image.width, height: result.image.height))
        }
        return nil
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

struct CacheLimitAlert: Equatable, Sendable {
    let currentBytes: Int64
    let limitBytes: Int64
    let recommendedExtraMB: Int
}

@MainActor
@Observable
final class CacheStatus {
    static let shared = CacheStatus()
    var limitAlert: CacheLimitAlert?
}

private actor CacheCoordinator {
    static let shared = CacheCoordinator()

    private let activeAgeSeconds: TimeInterval = 90
    private let graceDelayNs: UInt64 = 15_000_000_000
    private let snoozeSeconds: TimeInterval = 600

    private var debounceTask: Task<Void, Never>?
    private var graceTrimTask: Task<Void, Never>?
    private var snoozedUntil: Date?
    private var snoozedLimitBytes: Int64?
    private var recentTrimEvents: [Date] = []

    private enum TriggerSource {
        case write
        case graceExpiry
        case explicitTrim
    }

    func noteDiskWrite() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.evaluate(triggerSource: .write)
        }
    }

    func trimNow() {
        debounceTask?.cancel()
        debounceTask = nil
        graceTrimTask?.cancel()
        graceTrimTask = nil
        recentTrimEvents.removeAll()
        snoozedUntil = nil
        snoozedLimitBytes = nil
        evaluate(triggerSource: .explicitTrim)
    }

    func clear() {
        debounceTask?.cancel()
        debounceTask = nil
        graceTrimTask?.cancel()
        graceTrimTask = nil
        recentTrimEvents.removeAll()
        snoozedUntil = nil
        snoozedLimitBytes = nil
        let fm = FileManager.default
        let thumbsDir = AppPaths.caches.appendingPathComponent("thumbs", isDirectory: true)
        try? fm.removeItem(at: AppPaths.caches.appendingPathComponent("originals", isDirectory: true)) // legacy
        try? fm.removeItem(at: thumbsDir)
        try? fm.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        publishAlert(nil)
    }

    func grantExtraLimitMB(_ extraMB: Int) {
        let currentMB = (UserDefaults.standard.object(forKey: "thumbnailCacheLimitMB") as? Int) ?? 300
        let baseMB = max(currentMB, 0)
        UserDefaults.standard.set(baseMB + max(extraMB, 1), forKey: "thumbnailCacheLimitMB")
        snoozedUntil = nil
        snoozedLimitBytes = nil
        recentTrimEvents.removeAll()
        graceTrimTask?.cancel()
        graceTrimTask = nil
        evaluate(triggerSource: .explicitTrim)
    }

    func dismissLimitAlert() {
        snoozedUntil = Date.now.addingTimeInterval(snoozeSeconds)
        snoozedLimitBytes = CacheManager.thumbnailLimitBytes
        publishAlert(nil)
        evaluate(triggerSource: .graceExpiry)
    }

    private func evaluate(triggerSource: TriggerSource) {
        let fm = FileManager.default
        let thumbsDir = AppPaths.caches.appendingPathComponent("thumbs", isDirectory: true)
        try? fm.removeItem(at: AppPaths.caches.appendingPathComponent("originals", isDirectory: true)) // legacy

        guard let maxBytes = CacheManager.thumbnailLimitBytes else {
            graceTrimTask?.cancel()
            graceTrimTask = nil
            recentTrimEvents.removeAll()
            publishAlert(nil)
            return
        }

        var entries = scanEntries(in: thumbsDir, fm: fm)
        var total = entries.reduce(Int64(0)) { $0 + $1.size }

        if triggerSource == .explicitTrim {
            if total > maxBytes {
                let target = (maxBytes / 5) * 4
                entries.sort { $0.date < $1.date }
                for e in entries {
                    if total <= target { break }
                    try? fm.removeItem(at: e.url)
                    total -= e.size
                }
            }
            publishAlert(nil)
            return
        }

        guard total > maxBytes else {
            graceTrimTask?.cancel()
            graceTrimTask = nil
            publishAlert(nil)
            return
        }

        let now = Date.now
        let activeCutoff = now.addingTimeInterval(-activeAgeSeconds)
        let activeBytes = entries.reduce(Int64(0)) { $0 + ($1.date >= activeCutoff ? $1.size : 0) }
        var coldEntries = entries.filter { $0.date < activeCutoff }.sorted { $0.date < $1.date }
        let burstHeadroom = min(max(maxBytes / 4, 25_000_000), 150_000_000)
        let tempCeiling = maxBytes + burstHeadroom
        let safetyHardCap = maxBytes + max(maxBytes / 2, 100_000_000)

        recentTrimEvents.removeAll { now.timeIntervalSince($0) > 120 }

        if triggerSource == .graceExpiry {
            let target = (maxBytes / 10) * 9
            for e in coldEntries {
                if total <= target { break }
                try? fm.removeItem(at: e.url)
                total -= e.size
            }
            if total <= maxBytes {
                publishAlert(nil)
                return
            }
            if total > safetyHardCap {
                let remaining = scanEntries(in: thumbsDir, fm: fm).sorted { $0.date < $1.date }
                for e in remaining {
                    if total <= safetyHardCap { break }
                    try? fm.removeItem(at: e.url)
                    total -= e.size
                }
            }
            notifyIfNotSnoozed(totalBytes: total, maxBytes: maxBytes)
            return
        }

        // Temporary burst ("in case of need") when active working set still fits within the limit:
        // allow exceeding maxBytes briefly and schedule a return-to-limit trim after the burst settles.
        if activeBytes <= maxBytes && total <= tempCeiling && recentTrimEvents.count < 3 {
            scheduleGraceTrim()
            return
        }

        // Burst exceeded temporary headroom or is churning repeatedly: try evicting cold files first.
        if activeBytes <= maxBytes && !coldEntries.isEmpty {
            let target = (maxBytes / 10) * 9
            for e in coldEntries {
                if total <= target { break }
                try? fm.removeItem(at: e.url)
                total -= e.size
            }
            recentTrimEvents.append(now)
            if total <= maxBytes && recentTrimEvents.count < 3 {
                publishAlert(nil)
                return
            }
        }

        // Active working set itself exceeds limit or repeated thrashing prevents staying within limit:
        // evict cold files / enforce hard cap, then ask the user for extra cache limit.
        let target = (maxBytes / 10) * 9
        coldEntries = scanEntries(in: thumbsDir, fm: fm)
            .filter { $0.date < activeCutoff }
            .sorted { $0.date < $1.date }
        for e in coldEntries {
            if total <= target { break }
            try? fm.removeItem(at: e.url)
            total -= e.size
        }
        if total > safetyHardCap {
            let allSorted = scanEntries(in: thumbsDir, fm: fm).sorted { $0.date < $1.date }
            for e in allSorted {
                if total <= safetyHardCap { break }
                try? fm.removeItem(at: e.url)
                total -= e.size
            }
        }
        if total <= maxBytes {
            publishAlert(nil)
        } else {
            graceTrimTask?.cancel()
            graceTrimTask = nil
            notifyIfNotSnoozed(totalBytes: total, maxBytes: maxBytes)
        }
    }

    private func scheduleGraceTrim() {
        guard graceTrimTask == nil else { return }
        let delay = self.graceDelayNs
        graceTrimTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            await self.clearGraceTaskAndEvaluate()
        }
    }

    private func clearGraceTaskAndEvaluate() {
        graceTrimTask = nil
        evaluate(triggerSource: .graceExpiry)
    }

    private func notifyIfNotSnoozed(totalBytes: Int64, maxBytes: Int64) {
        if let until = snoozedUntil, Date.now < until, snoozedLimitBytes == maxBytes {
            return
        }
        let extraMB = Self.recommendedExtraMB(currentBytes: totalBytes, limitBytes: maxBytes)
        publishAlert(CacheLimitAlert(
            currentBytes: totalBytes,
            limitBytes: maxBytes,
            recommendedExtraMB: extraMB
        ))
    }

    private func publishAlert(_ alert: CacheLimitAlert?) {
        Task { @MainActor in
            if CacheStatus.shared.limitAlert != alert {
                CacheStatus.shared.limitAlert = alert
            }
        }
    }

    private func scanEntries(in dir: URL, fm: FileManager) -> [(url: URL, size: Int64, date: Date)] {
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (u, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
        }
    }

    private static func recommendedExtraMB(currentBytes: Int64, limitBytes: Int64) -> Int {
        let overMB = max(1, Int(((Double(currentBytes - limitBytes)) / 1_000_000.0).rounded(.up)))
        let targetBuffer = max(overMB + 40, limitBytes < 100_000_000 ? 50 : 100)
        return ((targetBuffer + 49) / 50) * 50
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

    static func clear() async {
        await CacheCoordinator.shared.clear()
    }

    /// The user's thumbnail-cache limit in bytes, or nil when set to 0 ("no limit").
    static var thumbnailLimitBytes: Int64? {
        let mb = (UserDefaults.standard.object(forKey: "thumbnailCacheLimitMB") as? Int) ?? 300
        return mb <= 0 ? nil : Int64(mb) * 1_000_000
    }

    static func noteDiskWrite() {
        Task.detached(priority: .background) {
            await CacheCoordinator.shared.noteDiskWrite()
        }
    }

    /// Immediately trims the on-disk thumbnail cache to 80% of the configured limit.
    static func trimThumbnails() async {
        await CacheCoordinator.shared.trimNow()
    }

    static func grantExtraLimitMB(_ extraMB: Int) async {
        await CacheCoordinator.shared.grantExtraLimitMB(extraMB)
    }

    static func dismissLimitAlert() async {
        await CacheCoordinator.shared.dismissLimitAlert()
    }
}
