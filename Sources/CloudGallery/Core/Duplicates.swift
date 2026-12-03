import Accelerate
import AppKit
import CryptoKit
import Foundation
import ImageIO

// MARK: - Duplicate Detection Options & Models

enum DuplicateMatchMode: String, CaseIterable, Identifiable, Sendable {
    case all, exact, similar, sameMoment
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All Matches"
        case .exact: "Exact Match"
        case .similar: "Similar"
        case .sameMoment: "Same Moment"
        }
    }

    var subtitle: String {
        switch self {
        case .all: "Exact copies, similar visuals, and renamed duplicates"
        case .exact: "Byte-identical files and strict metadata matches"
        case .similar: "Resized, re-encoded, edited, or visually similar shots"
        case .sameMoment: "Burst shots taken within seconds or matching filenames"
        }
    }
}

enum DuplicateSimilarityLevel: String, CaseIterable, Identifiable, Sendable {
    case strict, balanced, broad
    var id: String { rawValue }

    var title: String {
        switch self {
        case .strict: "Strict (95%+)"
        case .balanced: "Balanced (88%+)"
        case .broad: "Broad (80%+)"
        }
    }

    var shortTitle: String {
        switch self {
        case .strict: "Strict"
        case .balanced: "Balanced"
        case .broad: "Broad"
        }
    }

    var minSimilarity: Float {
        switch self {
        case .strict: 0.945
        case .balanced: 0.88
        case .broad: 0.805
        }
    }

    var minLumaSimilarity: Float {
        switch self {
        case .strict: 0.93
        case .balanced: 0.85
        case .broad: 0.77
        }
    }

    var maxHashBits: Int {
        switch self {
        case .strict: 18
        case .balanced: 32
        case .broad: 46
        }
    }

    var maxAspectRatio: Float {
        switch self {
        case .strict: 1.07
        case .balanced: 1.15
        case .broad: 1.25
        }
    }
}

enum DuplicateKeepRule: String, CaseIterable, Identifiable, Sendable {
    case bestQuality, largestFile, smallestFile, oldest, newest, shortestPath
    var id: String { rawValue }

    var title: String {
        switch self {
        case .bestQuality: "Best Quality"
        case .largestFile: "Largest File"
        case .smallestFile: "Smallest File"
        case .oldest: "Oldest First"
        case .newest: "Newest First"
        case .shortestPath: "Shallowest Folder"
        }
    }

    func compare(_ a: MediaItem, _ b: MediaItem) -> Bool {
        let pixelsA = Int64(a.width ?? 0) * Int64(a.height ?? 0)
        let pixelsB = Int64(b.width ?? 0) * Int64(b.height ?? 0)
        switch self {
        case .bestQuality:
            if pixelsA != pixelsB { return pixelsA > pixelsB }
            if a.size != b.size { return a.size > b.size }
            if a.date != b.date { return a.date < b.date }
            if a.folder.count != b.folder.count { return a.folder.count < b.folder.count }
            return a.id < b.id
        case .largestFile:
            if a.size != b.size { return a.size > b.size }
            if pixelsA != pixelsB { return pixelsA > pixelsB }
            return a.date < b.date
        case .smallestFile:
            if a.size != b.size { return a.size < b.size }
            if pixelsA != pixelsB { return pixelsA > pixelsB }
            return a.date < b.date
        case .oldest:
            if a.date != b.date { return a.date < b.date }
            if pixelsA != pixelsB { return pixelsA > pixelsB }
            return a.size > b.size
        case .newest:
            if a.date != b.date { return a.date > b.date }
            if pixelsA != pixelsB { return pixelsA > pixelsB }
            return a.size > b.size
        case .shortestPath:
            if a.folder.count != b.folder.count { return a.folder.count < b.folder.count }
            if pixelsA != pixelsB { return pixelsA > pixelsB }
            return a.size > b.size
        }
    }
}

enum DuplicateMediaFilter: String, CaseIterable, Identifiable, Sendable {
    case all, photos, videos
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All Media"
        case .photos: "Photos Only"
        case .videos: "Videos Only"
        }
    }
}

enum DuplicateMatchKind: String, Sendable, Hashable {
    case exactByte
    case exactMetadata
    case similarVisual
    case sameMoment
    case similarName

    var badge: String {
        switch self {
        case .exactByte, .exactMetadata: "Exact Copy"
        case .similarVisual: "Similar"
        case .sameMoment: "Same Moment"
        case .similarName: "Same Name"
        }
    }
}

struct DuplicateScanOptions: Equatable, Sendable {
    var mode: DuplicateMatchMode = .all
    var similarity: DuplicateSimilarityLevel = .balanced
    var keepRule: DuplicateKeepRule = .bestQuality
    var mediaFilter: DuplicateMediaFilter = .all
    var crossFolderOnly: Bool = false
}

struct DuplicateGroup: Identifiable, Sendable {
    let id: String
    let kind: DuplicateMatchKind
    let similarity: Double?
    let detail: String
    var items: [MediaItem]          // best copy to keep first

    var reclaimableBytes: Int64 { items.dropFirst().reduce(0) { $0 + $1.size } }

    func sorted(by rule: DuplicateKeepRule) -> DuplicateGroup {
        var copy = self
        copy.items = items.sorted { rule.compare($0, $1) }
        return copy
    }
}

// MARK: - Fast Metadata Finder (Sync Fallback)

enum DuplicateFinder {
    private static let trailingCopyNumberRegex = try! NSRegularExpression(pattern: #"[ _-]?\(?\d{1,2}\)?$"#)

    static func find(_ items: [MediaItem], rule: DuplicateKeepRule = .bestQuality) -> [DuplicateGroup] {
        var parent = Array(0..<items.count)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func union(_ a: Int, _ b: Int) { parent[root(a)] = root(b) }

        var byTime: [String: Int] = [:]
        var byName: [String: Int] = [:]
        for (i, item) in items.enumerated() where item.size > 0 {
            let base = "\(item.kind.rawValue)|\(item.size)|\(item.width ?? 0)x\(item.height ?? 0)"
            let tKey = base + "|t\(Int(item.date.timeIntervalSince1970))"
            let nKey = base + "|n" + normalizedName(item.name)
            if let j = byTime[tKey] { union(i, j) } else { byTime[tKey] = i }
            if let j = byName[nKey] { union(i, j) } else { byName[nKey] = i }
        }

        var groups: [Int: [MediaItem]] = [:]
        for (i, item) in items.enumerated() { groups[root(i), default: []].append(item) }

        return groups.values.filter { $0.count > 1 }.map { members in
            let sorted = members.sorted { rule.compare($0, $1) }
            return DuplicateGroup(
                id: "meta|" + sorted.map(\.id).sorted().joined(separator: "|"),
                kind: .exactMetadata,
                similarity: 1.0,
                detail: "Same size, dimensions & capture time or filename",
                items: sorted
            )
        }.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
    }

    static func normalizedName(_ name: String) -> String {
        let base = normalizedStem(name)
        let ext = MediaTypes.extensionSlice(name).lowercased()
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    static func normalizedStem(_ name: String) -> String {
        var base = MediaTypes.stemSlice(name).lowercased()
        for suffix in [" copy", " - copy", "_copy", " edited", "-edited"] where base.hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        let nsRange = NSRange(base.startIndex..<base.endIndex, in: base)
        if let match = trailingCopyNumberRegex.firstMatch(in: base, range: nsRange),
           let swiftRange = Range(match.range, in: base),
           swiftRange.lowerBound != base.startIndex {
            base = String(base[..<swiftRange.lowerBound])
        }
        return base
    }
}

// MARK: - Multi-Mode Visual & Exact Duplicate Engine

actor DuplicateEngine {
    static let shared = DuplicateEngine()

    private struct VisualFP: Codable, Sendable {
        let tag: String
        let dHash: UInt64
        let vHash: UInt64
        let luma: [Float]      // 64 elements (8x8 zero-mean L2-normalized)
        let color: [Float]     // 192 elements (8x8 RGB zero-mean L2-normalized)
        let meanR: Float
        let meanG: Float
        let meanB: Float
        let lumaStd: Float
        let aspect: Float
    }

    private struct ByteHashEntry: Sendable {
        let tag: String
        let hash: String
    }

    private var visualCache: [String: VisualFP] = [:]
    private var visualLoaded = false
    private var byteHashCache: [String: ByteHashEntry] = [:]

    private var cacheURL: URL { AppPaths.support.appendingPathComponent("duplicate-hashes.json") }

    private func ensureLoaded() {
        guard !visualLoaded else { return }
        visualLoaded = true
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode([String: VisualFP].self, from: data) {
            visualCache = decoded
        }
    }

    private func saveVisualCache() {
        let snapshot = visualCache
        let url = cacheURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func itemTag(_ item: MediaItem) -> String {
        (item.versionTag ?? "") + "|" + String(item.size)
    }

    func find(
        items allItems: [MediaItem],
        accounts: [Account],
        options: DuplicateScanOptions,
        progress: @escaping @Sendable (Int, Int, String) async -> Void
    ) async -> [DuplicateGroup] {
        ensureLoaded()

        let filtered: [MediaItem]
        switch options.mediaFilter {
        case .all: filtered = allItems
        case .photos: filtered = allItems.filter { $0.kind == .photo }
        case .videos: filtered = allItems.filter { $0.kind == .video }
        }
        guard filtered.count >= 2 else { return [] }

        let accountsByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var claimedIDs = Set<String>()
        var result: [DuplicateGroup] = []

        // 1. Exact Matches (SHA-256 for local files with size collisions + strict metadata fallback)
        if options.mode == .all || options.mode == .exact {
            await progress(0, filtered.count, "Checking exact copies…")
            let exactGroups = await findExactGroups(items: filtered, accountsByID: accountsByID, rule: options.keepRule)
            for g in exactGroups {
                result.append(g)
                for item in g.items { claimedIDs.insert(item.id) }
            }
        }

        if Task.isCancelled { return [] }

        // 2. Same Name & Dimensions (for All mode, catches renamed/copy variants not caught by byte hash)
        if options.mode == .all {
            let remaining = filtered.filter { !claimedIDs.contains($0.id) }
            let nameGroups = findSameNameGroups(items: remaining, rule: options.keepRule, requireDimensionsMatch: true)
            for g in nameGroups {
                result.append(g)
                for item in g.items { claimedIDs.insert(item.id) }
            }
        }

        if Task.isCancelled { return [] }

        // 3. Visually Similar Photos (dHash + vHash + normalized 8x8 luma/color signature)
        if options.mode == .all || options.mode == .similar {
            let candidates = filtered.filter { item in
                guard !claimedIDs.contains(item.id) else { return false }
                // Include photos and videos that already have a cached thumbnail.
                if item.kind == .photo { return true }
                return visualCache[item.id]?.tag == Self.itemTag(item) || Self.cachedThumbURL(for: item) != nil
            }
            if candidates.count >= 2 {
                let fps = await ensureVisualFingerprints(
                    for: candidates,
                    accountsByID: accountsByID,
                    progress: progress
                )
                if Task.isCancelled { return [] }
                let visualGroups = clusterSimilar(
                    items: candidates,
                    fingerprints: fps,
                    level: options.similarity,
                    rule: options.keepRule
                )
                for g in visualGroups {
                    result.append(g)
                    for item in g.items { claimedIDs.insert(item.id) }
                }
            }
        }

        if Task.isCancelled { return [] }

        // 4. Same Moment & Copy Filenames (Burst shots <= 2.5s apart or RAW+JPEG / renamed copies)
        if options.mode == .sameMoment {
            let momentGroups = findSameMomentGroups(items: filtered, rule: options.keepRule)
            result.append(contentsOf: momentGroups)
        }

        // Cross-folder / cross-source filter
        if options.crossFolderOnly {
            result = result.filter { group in
                Set(group.items.map { "\($0.accountID)|\($0.folder)" }).count > 1
            }
        }

        // Rank Exact Copies first when showing All, then highest reclaimable bytes.
        return result
            .filter { $0.items.count > 1 }
            .sorted { a, b in
                let rankA = (a.kind == .exactByte || a.kind == .exactMetadata) ? 0 : (a.kind == .similarVisual ? 1 : 2)
                let rankB = (b.kind == .exactByte || b.kind == .exactMetadata) ? 0 : (b.kind == .similarVisual ? 1 : 2)
                if rankA != rankB { return rankA < rankB }
                if a.reclaimableBytes != b.reclaimableBytes { return a.reclaimableBytes > b.reclaimableBytes }
                return a.id < b.id
            }
    }

    // MARK: Exact Pass

    private func findExactGroups(
        items: [MediaItem],
        accountsByID: [String: Account],
        rule: DuplicateKeepRule
    ) async -> [DuplicateGroup] {
        // Bucket by (kind, size) so we only hash files that share an identical byte size.
        var bySize: [String: [MediaItem]] = [:]
        for item in items where item.size > 0 {
            bySize["\(item.kind.rawValue)|\(item.size)", default: []].append(item)
        }

        var localTodo: [(item: MediaItem, url: URL, tag: String)] = []
        var computedHashes: [String: String] = [:]

        for bucket in bySize.values where bucket.count >= 2 {
            for item in bucket {
                let tag = Self.itemTag(item)
                if let hit = byteHashCache[item.id], hit.tag == tag {
                    computedHashes[item.id] = hit.hash
                    continue
                }
                if let account = accountsByID[item.accountID],
                   account.kind == .local,
                   let root = account.rootPath {
                    let url = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
                    let vals = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
                    let alloc = vals?.fileAllocatedSize ?? -1
                    let fSize = vals?.fileSize ?? 0
                    if alloc > 0 || fSize == 0 {
                        localTodo.append((item, url, tag))
                    }
                }
            }
        }

        if !localTodo.isEmpty {
            let newHashes = await withTaskGroup(of: (String, String, String)?.self) { group -> [(String, String, String)] in
                for entry in localTodo {
                    group.addTask {
                        guard let h = Self.fastFileHash(url: entry.url, size: entry.item.size) else { return nil }
                        return (entry.item.id, entry.tag, h)
                    }
                }
                var out: [(String, String, String)] = []
                out.reserveCapacity(localTodo.count)
                for await res in group {
                    if let res { out.append(res) }
                }
                return out
            }
            for (id, tag, hash) in newHashes {
                byteHashCache[id] = ByteHashEntry(tag: tag, hash: hash)
                computedHashes[id] = hash
            }
        }

        var groups: [DuplicateGroup] = []
        var groupedByHash = Set<String>()

        // Group exact byte-identical local items by hash.
        var byByteHash: [String: [MediaItem]] = [:]
        for item in items {
            if let h = computedHashes[item.id] {
                byByteHash[h, default: []].append(item)
            }
        }
        for (_, members) in byByteHash where members.count > 1 {
            let sorted = members.sorted { rule.compare($0, $1) }
            for m in sorted { groupedByHash.insert(m.id) }
            groups.append(DuplicateGroup(
                id: "byte|" + sorted.map(\.id).sorted().joined(separator: "|"),
                kind: .exactByte,
                similarity: 1.0,
                detail: "Byte-identical SHA-256 content match",
                items: sorted
            ))
        }

        // Strict metadata fallback ONLY for unhashed / cloud / placeholder items (or matching a hashed cloud peer)
        // while never pairing two local files whose hashes differed.
        let ungroupedForMeta = items.filter { !groupedByHash.contains($0.id) && $0.size > 0 }
        var parent = Array(0..<ungroupedForMeta.count)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func canUnion(_ a: Int, _ b: Int) -> Bool {
            let ha = computedHashes[ungroupedForMeta[a].id]
            let hb = computedHashes[ungroupedForMeta[b].id]
            if let ha, let hb { return ha == hb }
            return true
        }
        func union(_ a: Int, _ b: Int) {
            guard canUnion(a, b) else { return }
            parent[root(a)] = root(b)
        }

        var byTime: [String: Int] = [:]
        var byName: [String: Int] = [:]
        for (i, item) in ungroupedForMeta.enumerated() {
            let base = "\(item.kind.rawValue)|\(item.size)|\(item.width ?? 0)x\(item.height ?? 0)"
            let tKey = base + "|t\(Int(item.date.timeIntervalSince1970))"
            let nKey = base + "|n" + DuplicateFinder.normalizedName(item.name)
            if let j = byTime[tKey] { union(i, j) } else { byTime[tKey] = i }
            if let j = byName[nKey] { union(i, j) } else { byName[nKey] = i }
        }

        var metaClusters: [Int: [MediaItem]] = [:]
        for (i, item) in ungroupedForMeta.enumerated() {
            metaClusters[root(i), default: []].append(item)
        }
        for members in metaClusters.values where members.count > 1 {
            // Confirm no two hashed members inside the cluster had different hashes.
            let hashes = Set(members.compactMap { computedHashes[$0.id] })
            guard hashes.count <= 1 else { continue }
            let sorted = members.sorted { rule.compare($0, $1) }
            groups.append(DuplicateGroup(
                id: "meta|" + sorted.map(\.id).sorted().joined(separator: "|"),
                kind: .exactMetadata,
                similarity: 1.0,
                detail: "Identical size, dimensions & timestamp or filename",
                items: sorted
            ))
        }

        return groups
    }

    private static func fastFileHash(url: URL, size: Int64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()

        if size <= 32 * 1024 * 1024 {
            while let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } else {
            // Large files (>32 MB): hash file length + head + mid + tail 512 KB slices cleanly.
            var leSize = size.littleEndian
            withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
            if let head = try? handle.read(upToCount: 512 * 1024) { hasher.update(data: head) }
            let midOffset = UInt64(max(0, size / 2 - 256 * 1024))
            try? handle.seek(toOffset: midOffset)
            if let mid = try? handle.read(upToCount: 512 * 1024) { hasher.update(data: mid) }
            let tailOffset = UInt64(max(0, size - 512 * 1024))
            try? handle.seek(toOffset: tailOffset)
            if let tail = try? handle.read(upToCount: 512 * 1024) { hasher.update(data: tail) }
        }
        return Hashing.hexString(hasher.finalize())
    }

    // MARK: Visual Similarity Pass

    private static func cachedThumbURL(for item: MediaItem) -> URL? {
        let key = ThumbnailService.key(for: item)
        let url = ThumbnailService.shared.directory.appendingPathComponent(Hashing.sha256Hex(key) + ".jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func ensureVisualFingerprints(
        for items: [MediaItem],
        accountsByID: [String: Account],
        progress: @escaping @Sendable (Int, Int, String) async -> Void
    ) async -> [String: VisualFP] {
        var out: [String: VisualFP] = [:]
        out.reserveCapacity(items.count)
        var todo: [MediaItem] = []

        for item in items {
            let tag = Self.itemTag(item)
            if let cached = visualCache[item.id], cached.tag == tag {
                out[item.id] = cached
            } else {
                todo.append(item)
            }
        }
        guard !todo.isEmpty else { return out }

        let total = todo.count
        var done = 0
        var idx = 0
        let batchSize = 10
        let thumbDir = ThumbnailService.shared.directory

        await progress(0, total, "Analyzing visuals (0/\(total))…")

        while idx < total {
            if Task.isCancelled { break }
            let end = min(idx + batchSize, total)
            let chunk = Array(todo[idx..<end])
            idx = end

            let computed = await withTaskGroup(of: (String, VisualFP)?.self) { group -> [(String, VisualFP)] in
                for item in chunk {
                    let account = accountsByID[item.accountID]
                    group.addTask {
                        if Task.isCancelled { return nil }
                        let cg = await Self.loadSmallCGImage(item: item, account: account, thumbDir: thumbDir)
                        guard let cg, let fp = Self.extractFingerprint(from: cg, item: item) else { return nil }
                        return (item.id, fp)
                    }
                }
                var batchOut: [(String, VisualFP)] = []
                batchOut.reserveCapacity(chunk.count)
                for await res in group {
                    if let res { batchOut.append(res) }
                }
                return batchOut
            }

            for (id, fp) in computed {
                visualCache[id] = fp
                out[id] = fp
            }
            done += chunk.count
            if done % 20 < batchSize || done == total {
                await progress(done, total, "Analyzing visuals (\(done)/\(total))…")
            }
        }

        if !todo.isEmpty {
            saveVisualCache()
        }
        return out
    }

    private static func loadSmallCGImage(item: MediaItem, account: Account?, thumbDir: URL) async -> CGImage? {
        if let account, account.kind == .local, let root = account.rootPath {
            let url = URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
            let vals = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
            let alloc = vals?.fileAllocatedSize ?? -1
            let fSize = vals?.fileSize ?? 0
            if (alloc > 0 || fSize == 0),
               item.kind == .photo,
               let cg = ImageDecoding.downsampledCG(url: url, maxPixel: 120) {
                return cg
            }
        }

        let key = ThumbnailService.key(for: item)
        let cacheFile = thumbDir.appendingPathComponent(Hashing.sha256Hex(key) + ".jpg")
        if let cg = ImageDecoding.downsampledCG(url: cacheFile, maxPixel: 120) {
            return cg
        }

        guard item.kind == .photo, let account else { return nil }
        if let ns = await ThumbnailService.shared.image(for: item, account: account, maxPixel: 240) {
            return ns.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return nil
    }

    private static func extractFingerprint(from cg: CGImage, item: MediaItem) -> VisualFP? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        // 9x9 RGBA for horizontal dHash (8x9) and vertical vHash (9x8)
        var buf9 = [UInt8](repeating: 0, count: 9 * 9 * 4)
        guard let ctx9 = CGContext(
            data: &buf9, width: 9, height: 9,
            bitsPerComponent: 8, bytesPerRow: 9 * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx9.interpolationQuality = .medium
        ctx9.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 9))

        var gray9 = [Float](repeating: 0, count: 81)
        for i in 0..<81 {
            let o = i * 4
            gray9[i] = 0.299 * Float(buf9[o]) + 0.587 * Float(buf9[o + 1]) + 0.114 * Float(buf9[o + 2])
        }

        var dHash: UInt64 = 0
        var bit = 0
        for row in 0..<8 {
            for col in 0..<8 {
                if gray9[row * 9 + col] > gray9[row * 9 + col + 1] {
                    dHash |= (1 &<< bit)
                }
                bit += 1
            }
        }

        var vHash: UInt64 = 0
        bit = 0
        for row in 0..<8 {
            for col in 0..<8 {
                if gray9[row * 9 + col] > gray9[(row + 1) * 9 + col] {
                    vHash |= (1 &<< bit)
                }
                bit += 1
            }
        }

        // 8x8 RGBA for normalized luminance & spatial color signature
        var buf8 = [UInt8](repeating: 0, count: 8 * 8 * 4)
        guard let ctx8 = CGContext(
            data: &buf8, width: 8, height: 8,
            bitsPerComponent: 8, bytesPerRow: 8 * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx8.interpolationQuality = .medium
        ctx8.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))

        var rawLuma = [Float](repeating: 0, count: 64)
        var rawColor = [Float](repeating: 0, count: 192)
        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, sumL: Float = 0

        for i in 0..<64 {
            let o = i * 4
            let r = Float(buf8[o]) / 255.0
            let g = Float(buf8[o + 1]) / 255.0
            let b = Float(buf8[o + 2]) / 255.0
            let l = 0.299 * r + 0.587 * g + 0.114 * b
            rawLuma[i] = l
            rawColor[i * 3] = r
            rawColor[i * 3 + 1] = g
            rawColor[i * 3 + 2] = b
            sumR += r; sumG += g; sumB += b; sumL += l
        }

        let meanR = sumR / 64.0
        let meanG = sumG / 64.0
        let meanB = sumB / 64.0
        let meanL = sumL / 64.0

        var lumaVarAcc: Float = 0
        for i in 0..<64 {
            let dl = rawLuma[i] - meanL
            rawLuma[i] = dl
            lumaVarAcc += dl * dl
            rawColor[i * 3] -= meanR
            rawColor[i * 3 + 1] -= meanG
            rawColor[i * 3 + 2] -= meanB
        }
        let lumaStd = sqrt(lumaVarAcc / 64.0)

        let normLuma = l2Normalize(rawLuma) ?? [Float](repeating: 0, count: 64)
        let normColor = l2Normalize(rawColor) ?? [Float](repeating: 0, count: 192)

        let w = Float(item.width ?? cg.width)
        let h = Float(item.height ?? cg.height)
        let aspect = h > 0 ? (w / h) : 1.0

        return VisualFP(
            tag: itemTag(item),
            dHash: dHash,
            vHash: vHash,
            luma: normLuma,
            color: normColor,
            meanR: meanR,
            meanG: meanG,
            meanB: meanB,
            lumaStd: lumaStd,
            aspect: aspect
        )
    }

    private static func l2Normalize(_ v: [Float]) -> [Float]? {
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-5, norm.isFinite else { return nil }
        var out = [Float](repeating: 0, count: v.count)
        var div = norm
        vDSP_vsdiv(v, 1, &div, &out, 1, vDSP_Length(v.count))
        return out
    }

    private static func visualSimilarity(
        _ a: VisualFP,
        _ b: VisualFP,
        level: DuplicateSimilarityLevel
    ) -> Float? {
        let bits = (a.dHash ^ b.dHash).nonzeroBitCount + (a.vHash ^ b.vHash).nonzeroBitCount
        guard bits <= level.maxHashBits else { return nil }

        let ar = max(a.aspect / max(b.aspect, 0.01), b.aspect / max(a.aspect, 0.01))
        guard ar <= level.maxAspectRatio else { return nil }

        let meanLumaA = 0.299 * a.meanR + 0.587 * a.meanG + 0.114 * a.meanB
        let meanLumaB = 0.299 * b.meanR + 0.587 * b.meanG + 0.114 * b.meanB
        let meanDiff = abs(a.meanR - b.meanR) + abs(a.meanG - b.meanG) + abs(a.meanB - b.meanB)

        // Guard against matching distinct flat/solid-color images (e.g. blank white vs blank black).
        if a.lumaStd < 0.035 || b.lumaStd < 0.035 {
            guard abs(a.lumaStd - b.lumaStd) < 0.03,
                  meanDiff < 0.14 || abs(meanLumaA - meanLumaB) < 0.05 else {
                return nil
            }
            let hashSim = 1.0 - Float(bits) / 128.0
            let meanSim = max(0, 1.0 - meanDiff * 2.5)
            let flatSim = 0.5 * hashSim + 0.5 * meanSim
            return flatSim >= level.minSimilarity ? flatSim : nil
        }

        guard abs(meanLumaA - meanLumaB) <= 0.26 else { return nil }

        var lumaSim: Float = 0
        vDSP_dotpr(a.luma, 1, b.luma, 1, &lumaSim, 64)
        guard lumaSim >= level.minLumaSimilarity else { return nil }

        var colorSim: Float = 0
        vDSP_dotpr(a.color, 1, b.color, 1, &colorSim, 192)
        let hashSim = 1.0 - Float(bits) / 128.0

        var combined = 0.45 * colorSim + 0.30 * lumaSim + 0.25 * hashSim
        // Support color-to-B&W or strong filter variants when structural luminance matches closely.
        if lumaSim >= 0.93 && hashSim >= 0.86 {
            combined = max(combined, 0.58 * lumaSim + 0.42 * hashSim)
        }
        return combined >= level.minSimilarity ? min(1.0, combined) : nil
    }

    private func clusterSimilar(
        items: [MediaItem],
        fingerprints: [String: VisualFP],
        level: DuplicateSimilarityLevel,
        rule: DuplicateKeepRule
    ) -> [DuplicateGroup] {
        struct IndexedFP {
            let itemIndex: Int
            let fp: VisualFP
            let meanLuma: Float
        }

        var entries: [IndexedFP] = []
        entries.reserveCapacity(items.count)
        for (i, item) in items.enumerated() {
            if let fp = fingerprints[item.id] {
                let ml = 0.299 * fp.meanR + 0.587 * fp.meanG + 0.114 * fp.meanB
                entries.append(IndexedFP(itemIndex: i, fp: fp, meanLuma: ml))
            }
        }
        guard entries.count >= 2 else { return [] }

        // Sort by aspect ratio so sliding window prunes incompatible ratios cleanly.
        entries.sort { $0.fp.aspect < $1.fp.aspect }

        struct Edge {
            let a: Int
            let b: Int
            let sim: Float
        }

        var edges: [Edge] = []
        let maxAR = level.maxAspectRatio
        let maxBits = level.maxHashBits
        let n = entries.count

        for i in 0..<(n - 1) {
            let ei = entries[i]
            let maxAspect = ei.fp.aspect * maxAR
            for j in (i + 1)..<n {
                let ej = entries[j]
                if ej.fp.aspect > maxAspect { break }

                let bits = (ei.fp.dHash ^ ej.fp.dHash).nonzeroBitCount
                         + (ei.fp.vHash ^ ej.fp.vHash).nonzeroBitCount
                if bits > maxBits { continue }
                if abs(ei.meanLuma - ej.meanLuma) > 0.26 { continue }

                if let sim = Self.visualSimilarity(ei.fp, ej.fp, level: level) {
                    edges.append(Edge(a: i, b: j, sim: sim))
                }
            }
        }

        guard !edges.isEmpty else { return [] }
        edges.sort { $0.sim > $1.sim }

        // Greedy seed-anchored clustering (prevents long chaining across distinct shots).
        var clusterSeedOfNode = [Int](repeating: -1, count: n)
        var clusters: [Int: (members: [Int], minSim: Float)] = [:]
        let seedFloor = max(0.75, level.minSimilarity - 0.03)

        for edge in edges {
            let sa = clusterSeedOfNode[edge.a]
            let sb = clusterSeedOfNode[edge.b]
            if sa == -1 && sb == -1 {
                let seed = rule.compare(items[entries[edge.a].itemIndex], items[entries[edge.b].itemIndex]) ? edge.a : edge.b
                clusterSeedOfNode[edge.a] = seed
                clusterSeedOfNode[edge.b] = seed
                clusters[seed] = ([edge.a, edge.b], edge.sim)
            } else if sa != -1 && sb == -1 {
                if let simToSeed = Self.visualSimilarity(entries[edge.b].fp, entries[sa].fp, level: level),
                   simToSeed >= seedFloor {
                    clusterSeedOfNode[edge.b] = sa
                    clusters[sa]?.members.append(edge.b)
                    if let cur = clusters[sa]?.minSim, simToSeed < cur {
                        clusters[sa]?.minSim = simToSeed
                    }
                }
            } else if sb != -1 && sa == -1 {
                if let simToSeed = Self.visualSimilarity(entries[edge.a].fp, entries[sb].fp, level: level),
                   simToSeed >= seedFloor {
                    clusterSeedOfNode[edge.a] = sb
                    clusters[sb]?.members.append(edge.a)
                    if let cur = clusters[sb]?.minSim, simToSeed < cur {
                        clusters[sb]?.minSim = simToSeed
                    }
                }
            }
        }

        var out: [DuplicateGroup] = []
        out.reserveCapacity(clusters.count)
        for (_, cluster) in clusters where cluster.members.count > 1 {
            let groupItems = cluster.members.map { items[entries[$0].itemIndex] }.sorted { rule.compare($0, $1) }
            let pct = Int((cluster.minSim * 100).rounded())
            let dims = Set(groupItems.map { "\($0.width ?? 0)x\($0.height ?? 0)" })
            let detail: String
            if dims.count > 1 {
                detail = "\(pct)% visual match · different resolutions or crops"
            } else if Set(groupItems.map(\.size)).count > 1 {
                detail = "\(pct)% visual match · re-saved or different compression"
            } else {
                detail = "\(pct)% visual match"
            }
            out.append(DuplicateGroup(
                id: "vis|" + groupItems.map(\.id).sorted().joined(separator: "|"),
                kind: .similarVisual,
                similarity: Double(cluster.minSim),
                detail: detail,
                items: groupItems
            ))
        }
        return out
    }

    // MARK: Same Name & Same Moment Passes

    private func findSameNameGroups(
        items: [MediaItem],
        rule: DuplicateKeepRule,
        requireDimensionsMatch: Bool
    ) -> [DuplicateGroup] {
        var byKey: [String: [MediaItem]] = [:]
        for item in items {
            let stem = DuplicateFinder.normalizedStem(item.name)
            guard !stem.isEmpty else { continue }
            let dimKey = requireDimensionsMatch ? "\(item.width ?? 0)x\(item.height ?? 0)" : "any"
            if requireDimensionsMatch && (item.width ?? 0) == 0 { continue }
            byKey["\(item.kind.rawValue)|\(dimKey)|\(stem)", default: []].append(item)
        }

        var groups: [DuplicateGroup] = []
        for members in byKey.values where members.count > 1 {
            let sorted = members.sorted { rule.compare($0, $1) }
            groups.append(DuplicateGroup(
                id: "name|" + sorted.map(\.id).sorted().joined(separator: "|"),
                kind: .similarName,
                similarity: nil,
                detail: "Matching filename stem & dimensions",
                items: sorted
            ))
        }
        return groups
    }

    private func findSameMomentGroups(items: [MediaItem], rule: DuplicateKeepRule) -> [DuplicateGroup] {
        var groups: [DuplicateGroup] = []
        var claimed = Set<String>()

        // Group same-kind shots taken within 2.5 seconds of each other.
        for kind in [MediaKind.photo, MediaKind.video] {
            let sortedByDate = items
                .filter { $0.kind == kind }
                .sorted { $0.date < $1.date }
            guard sortedByDate.count >= 2 else { continue }

            var current: [MediaItem] = [sortedByDate[0]]
            for item in sortedByDate.dropFirst() {
                let prev = current.last!
                let delta = abs(item.date.timeIntervalSince(prev.date))
                let aspectOK: Bool = {
                    guard let w1 = prev.width, let h1 = prev.height, w1 > 0, h1 > 0,
                          let w2 = item.width, let h2 = item.height, w2 > 0, h2 > 0 else { return true }
                    let a1 = Double(w1) / Double(h1)
                    let a2 = Double(w2) / Double(h2)
                    return max(a1 / a2, a2 / a1) <= 1.25
                }()

                if delta <= 2.5 && aspectOK {
                    current.append(item)
                } else {
                    if current.count > 1 {
                        let span = abs(current.last!.date.timeIntervalSince(current.first!.date))
                        let sorted = current.sorted { rule.compare($0, $1) }
                        for m in sorted { claimed.insert(m.id) }
                        groups.append(DuplicateGroup(
                            id: "moment|" + sorted.map(\.id).sorted().joined(separator: "|"),
                            kind: .sameMoment,
                            similarity: nil,
                            detail: span < 0.8 ? "Captured at the exact same moment" : String(format: "Burst sequence (%.1fs span)", span),
                            items: sorted
                        ))
                    }
                    current = [item]
                }
            }
            if current.count > 1 {
                let span = abs(current.last!.date.timeIntervalSince(current.first!.date))
                let sorted = current.sorted { rule.compare($0, $1) }
                for m in sorted { claimed.insert(m.id) }
                groups.append(DuplicateGroup(
                    id: "moment|" + sorted.map(\.id).sorted().joined(separator: "|"),
                    kind: .sameMoment,
                    similarity: nil,
                    detail: span < 0.8 ? "Captured at the exact same moment" : String(format: "Burst sequence (%.1fs span)", span),
                    items: sorted
                ))
            }
        }

        // Also catch RAW+JPEG / copy filenames across dates
        let remaining = items.filter { !claimed.contains($0.id) }
        groups.append(contentsOf: findSameNameGroups(items: remaining, rule: rule, requireDimensionsMatch: false))
        return groups
    }
}

struct UserAlbum: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var name: String
    var itemIDs: [String] = []
    var created = Date()
}
