import AppKit
import CryptoKit
import Foundation
import Observation

// MARK: - Models & Config

enum BackupPauseReason: String, Codable, Equatable, Sendable {
    case user
    case driveDisconnected
    case waitingForCharger
    case waitingForNetwork
    case waitingForUnmeteredNetwork
}

enum OfflineCachePauseReason: String, Codable, Equatable, Sendable {
    case waitingForNetwork
    case waitingForUnmeteredNetwork
}

enum BackupState: Equatable, Sendable {
    case idle
    case scanning
    case backingUp
    case paused(BackupPauseReason)
    case completed(Date)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .scanning, .backingUp: true
        default: false
        }
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }
}

struct BackupConfig: Codable, Equatable, Sendable {
    var selectedFolderPath: String?
    var backupRootPath: String?
    var bookmarkData: Data?
    var volumeUUID: String?
    var volumeName: String?
    var autoBackupOnChanges: Bool = false
    var autoResumeWhenConnected: Bool = true
    var mirrorDeletions: Bool = false
    var onlyWhileCharging: Bool = false
    var pauseOnLowDataOrHotspot: Bool = false
    var verifyBackupChecksums: Bool = false
    var persistedPauseReason: BackupPauseReason? = nil
    var offlineCacheLimitMB: Int = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selectedFolderPath = try c.decodeIfPresent(String.self, forKey: .selectedFolderPath)
        backupRootPath = try c.decodeIfPresent(String.self, forKey: .backupRootPath)
        bookmarkData = try c.decodeIfPresent(Data.self, forKey: .bookmarkData)
        volumeUUID = try c.decodeIfPresent(String.self, forKey: .volumeUUID)
        volumeName = try c.decodeIfPresent(String.self, forKey: .volumeName)
        autoBackupOnChanges = try c.decodeIfPresent(Bool.self, forKey: .autoBackupOnChanges) ?? false
        autoResumeWhenConnected = try c.decodeIfPresent(Bool.self, forKey: .autoResumeWhenConnected) ?? true
        mirrorDeletions = try c.decodeIfPresent(Bool.self, forKey: .mirrorDeletions) ?? false
        onlyWhileCharging = try c.decodeIfPresent(Bool.self, forKey: .onlyWhileCharging) ?? false
        pauseOnLowDataOrHotspot = try c.decodeIfPresent(Bool.self, forKey: .pauseOnLowDataOrHotspot) ?? false
        verifyBackupChecksums = try c.decodeIfPresent(Bool.self, forKey: .verifyBackupChecksums) ?? false
        persistedPauseReason = try c.decodeIfPresent(BackupPauseReason.self, forKey: .persistedPauseReason)
        offlineCacheLimitMB = max(0, try c.decodeIfPresent(Int.self, forKey: .offlineCacheLimitMB) ?? 0)
    }
}

enum OfflineBackupCacheState: Equatable, Sendable {
    case idle
    case caching
    case pausedByUser
    case pausedWaitingForNetwork(OfflineCachePauseReason)
    case failed(String)

    var isBusy: Bool {
        self == .caching
    }
}

struct OfflineBackupCacheProgress: Equatable, Sendable {
    var completedItems: Int = 0
    var totalItems: Int = 0
    var cachedBytes: Int64 = 0
    var targetBytes: Int64 = 0
    var limitBytes: Int64 = 0
    var currentItemName: String? = nil
    var currentItemBytesTransferred: Int64 = 0
    var currentItemTotalBytes: Int64 = 0

    var fraction: Double {
        if targetBytes > 0 {
            let currentDone = currentItemTotalBytes > 0
                ? min(currentItemBytesTransferred, currentItemTotalBytes)
                : 0
            let done = Double(cachedBytes + currentDone)
            return min(max(done / Double(targetBytes), 0), 1)
        }
        guard totalItems > 0 else { return 0 }
        return min(max(Double(completedItems) / Double(totalItems), 0), 1)
    }
}

struct BackupRecord: Codable, Hashable, Sendable {
    var itemID: String
    var accountID: String
    var relativePath: String
    var sourceName: String
    var sourceFolder: String
    var size: Int64
    var versionTag: String?
    var dateTimestamp: TimeInterval
    var backedUpAt: Date
    var sha256: String? = nil
}

struct BackupVerificationSummary: Equatable, Sendable {
    let finishedAt: Date
    let checkedFiles: Int
    let verifiedHashes: Int
    let unhashedBackfilled: Int
    let missingFiles: Int
    let mismatchedFiles: Int
    let details: [String]
}

struct BackupManifest: Codable, Sendable {
    static let currentVersion = 1

    var version: Int = currentVersion
    var destinationID: String
    var lastScanDate: Date?
    var lastBackupDate: Date?
    var records: [String: BackupRecord] = [:]
}

struct BackupDriveInfo: Equatable, Sendable {
    let selectedPath: String
    let backupRootPath: String
    let displayName: String
    let volumeName: String?
    let volumeUUID: String?
    let isConnected: Bool
    let isExternal: Bool
    let isWritable: Bool
    let availableBytes: Int64?
    let totalBytes: Int64?
}

struct BackupDiffSummary: Equatable, Sendable {
    var totalLibraryItems: Int = 0
    var upToDateCount: Int = 0
    var newCount: Int = 0
    var updatedCount: Int = 0
    var movedCount: Int = 0
    var missingOnDriveCount: Int = 0
    var removedFromLibraryCount: Int = 0
    var bytesToTransfer: Int64 = 0
    var upToDateBytes: Int64 = 0
    var scannedAt: Date? = nil
    var verifiedOnDrive: Bool = false

    var pendingTransferCount: Int {
        newCount + updatedCount + missingOnDriveCount
    }

    func pendingActionCount(mirrorDeletions: Bool) -> Int {
        pendingTransferCount + movedCount + (mirrorDeletions ? removedFromLibraryCount : 0)
    }

    func hasChanges(mirrorDeletions: Bool) -> Bool {
        pendingActionCount(mirrorDeletions: mirrorDeletions) > 0
    }
}

struct BackupRunProgress: Equatable, Sendable {
    var completedItems: Int = 0
    var totalItems: Int = 0
    var completedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var currentItemName: String? = nil
    var currentItemBytesTransferred: Int64 = 0
    var currentItemTotalBytes: Int64 = 0
    var movedItems: Int = 0
    var removedItems: Int = 0
    var failedCount: Int = 0
    var recentErrors: [String] = []
    var startedAt: Date = .now

    var fraction: Double {
        if totalBytes > 0 {
            let currentDone = currentItemTotalBytes > 0
                ? min(currentItemBytesTransferred, currentItemTotalBytes)
                : 0
            let done = Double(completedBytes + currentDone)
            return min(max(done / Double(totalBytes), 0), 1)
        }
        guard totalItems > 0 else { return 0 }
        return min(max(Double(completedItems) / Double(totalItems), 0), 1)
    }
}

struct BackupRunSummary: Equatable, Sendable {
    let finishedAt: Date
    let copiedItems: Int
    let updatedItems: Int
    let movedItems: Int
    let removedItems: Int
    let bytesTransferred: Int64
    let failedCount: Int
    let errors: [String]
}

// MARK: - Plan & Operations

enum BackupOperation: Sendable {
    case copy(item: MediaItem, targetRelativePath: String, replacingRelativePath: String?, kind: CopyKind)
    case move(item: MediaItem, fromRelativePath: String, toRelativePath: String, previousRecord: BackupRecord)
    case delete(record: BackupRecord)

    enum CopyKind: Sendable {
        case added
        case updated
        case missingOnDrive
    }

    var estimatedBytes: Int64 {
        switch self {
        case .copy(let item, _, _, _): max(0, item.size)
        case .move, .delete: 0
        }
    }
}

struct BackupPlan: Sendable {
    var summary: BackupDiffSummary
    var operations: [BackupOperation]
    var manifest: BackupManifest
}

// MARK: - Backup Planner & Path Helpers

enum BackupPaths {
    static let manifestFileName = ".cloudgallery-backup-manifest.json"
    static let defaultFolderName = "CloudGallery Backup"

    static var configURL: URL {
        AppPaths.support.appendingPathComponent("backup_config.json")
    }

    static var localManifestDir: URL {
        let dir = AppPaths.support.appendingPathComponent("backup_manifests", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var offlineCacheRootDir: URL {
        var dir = AppPaths.support.appendingPathComponent("backup_staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    static func offlineCacheDir(destinationID: String) -> URL {
        var dir = offlineCacheRootDir.appendingPathComponent(Hashing.sha256Hex(destinationID), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    static func localManifestURL(destinationID: String) -> URL {
        localManifestDir.appendingPathComponent("\(Hashing.sha256Hex(destinationID)).json")
    }

    static func localManifestSQLiteURL(destinationID: String) -> URL {
        localManifestDir.appendingPathComponent("\(Hashing.sha256Hex(destinationID)).sqlite")
    }

    static func destinationID(for backupRootPath: String) -> String {
        let normalized = URL(fileURLWithPath: backupRootPath).standardizedFileURL.path
        return String(Hashing.sha256Hex(normalized).prefix(24))
    }

    static func resolveBackupRoot(forSelectedFolder url: URL) -> URL {
        let std = url.standardizedFileURL
        if std.lastPathComponent == defaultFolderName { return std }
        let directManifest = std.appendingPathComponent(manifestFileName)
        if FileManager.default.fileExists(atPath: directManifest.path) {
            return std
        }
        return std.appendingPathComponent(defaultFolderName, isDirectory: true)
    }

    static func sanitizeComponent(_ raw: String, fallback: String = "Item") -> String {
        var s = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s == "." || s == ".." { s = "_" + s }
        if s.isEmpty { return fallback }
        return s
    }

    static func accountFolderNames(for accounts: [Account]) -> [String: String] {
        var counts: [String: Int] = [:]
        var sanitized: [String: String] = [:]
        for acct in accounts {
            let base = sanitizeComponent(acct.displayName, fallback: acct.kind.title)
            sanitized[acct.id] = base
            counts[base, default: 0] += 1
        }
        var out: [String: String] = [:]
        for acct in accounts {
            let base = sanitized[acct.id] ?? acct.kind.title
            if (counts[base] ?? 0) > 1 {
                let short = String(Hashing.sha256Hex(acct.id).prefix(6))
                out[acct.id] = "\(base) (\(short))"
            } else {
                out[acct.id] = base
            }
        }
        return out
    }

    static func desiredRelativePath(
        for item: MediaItem,
        accountFolders: [String: String]
    ) -> String {
        let accountFolder = accountFolders[item.accountID]
            ?? sanitizeComponent("Source_\(Hashing.sha256Hex(item.accountID).prefix(6))")
        var components: [String] = [accountFolder]
        if !item.folder.isEmpty {
            for part in item.folder.split(separator: "/") {
                let clean = sanitizeComponent(String(part), fallback: "Folder")
                components.append(clean)
            }
        }
        let fileName = sanitizeComponent(item.name, fallback: "file")
        components.append(fileName)
        return components.joined(separator: "/")
    }

    static func uniqueRelativePath(
        preferred: String,
        claimedLowerPaths: inout Set<String>,
        backupRootURL: URL,
        checkDisk: Bool,
        allowingExistingPath allowedPath: String? = nil
    ) -> String {
        let allowedLower = allowedPath?.lowercased()
        let fm = FileManager.default

        func isAvailable(_ rel: String) -> Bool {
            let lower = rel.lowercased()
            if lower == allowedLower && !claimedLowerPaths.contains(lower) {
                return true
            }
            if claimedLowerPaths.contains(lower) {
                return false
            }
            if checkDisk && lower != allowedLower {
                let diskURL = backupRootURL.appendingPathComponent(rel)
                if fm.fileExists(atPath: diskURL.path) {
                    return false
                }
            }
            return true
        }

        if isAvailable(preferred) {
            claimedLowerPaths.insert(preferred.lowercased())
            return preferred
        }

        let ns = preferred as NSString
        let dir = ns.deletingLastPathComponent
        let file = ns.lastPathComponent as NSString
        let stem = file.deletingPathExtension
        let ext = file.pathExtension

        var suffix = 2
        while suffix < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
            let candidate = dir.isEmpty ? candidateName : "\(dir)/\(candidateName)"
            if isAvailable(candidate) {
                claimedLowerPaths.insert(candidate.lowercased())
                return candidate
            }
            suffix += 1
        }
        let fallbackName = ext.isEmpty
            ? "\(stem)_\(UUID().uuidString.prefix(6))"
            : "\(stem)_\(UUID().uuidString.prefix(6)).\(ext)"
        let fallback = dir.isEmpty ? fallbackName : "\(dir)/\(fallbackName)"
        claimedLowerPaths.insert(fallback.lowercased())
        return fallback
    }

    static func cleanupPartialFiles(in rootURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else { return }
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else { return }
        var toDelete: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            if url.lastPathComponent.hasSuffix(".cgpart") {
                toDelete.append(url)
            }
        }
        for url in toDelete {
            try? fm.removeItem(at: url)
        }
    }

    static func removeEmptyParentDirectories(startingAt fileURL: URL, stoppingAt rootURL: URL) {
        let fm = FileManager.default
        let rootStd = rootURL.standardizedFileURL.path
        var dir = fileURL.deletingLastPathComponent().standardizedFileURL
        while dir.path != rootStd && dir.path.hasPrefix(rootStd + "/") {
            let contents = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            let nonHidden = contents.filter { $0 != ".DS_Store" }
            if !nonHidden.isEmpty { break }
            for hidden in contents where hidden == ".DS_Store" {
                try? fm.removeItem(at: dir.appendingPathComponent(hidden))
            }
            if (try? fm.removeItem(at: dir)) == nil { break }
            dir = dir.deletingLastPathComponent().standardizedFileURL
        }
    }
}

enum BackupManifestStore {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder = JSONDecoder()

    static func load(
        backupRootPath: String,
        isConnected: Bool,
        sqliteURL overrideSQLiteURL: URL? = nil,
        legacyLocalURL overrideLegacyURL: URL? = nil
    ) -> BackupManifest {
        let destID = BackupPaths.destinationID(for: backupRootPath)
        let sqliteURL = overrideSQLiteURL ?? BackupPaths.localManifestSQLiteURL(destinationID: destID)
        let legacyLocalURL = overrideLegacyURL ?? BackupPaths.localManifestURL(destinationID: destID)

        var localManifest = BackupManifestSQLite.read(sqliteURL: sqliteURL)
        if let legacy = readManifest(at: legacyLocalURL) {
            if let local = localManifest {
                let lTime = local.lastBackupDate ?? .distantPast
                let legacyTime = legacy.lastBackupDate ?? .distantPast
                if legacyTime > lTime || (legacyTime == lTime && legacy.records.count > local.records.count) {
                    var merged = legacy
                    for (k, v) in local.records {
                        if let existing = merged.records[k] {
                            if v.backedUpAt > existing.backedUpAt {
                                merged.records[k] = v
                            }
                        } else {
                            merged.records[k] = v
                        }
                    }
                    if let localDate = local.lastBackupDate, localDate > (merged.lastBackupDate ?? .distantPast) {
                        merged.lastBackupDate = localDate
                    }
                    localManifest = merged
                    try? BackupManifestSQLite.writeIncremental(merged, fullRewrite: true, sqliteURL: sqliteURL)
                }
            } else {
                try? BackupManifestSQLite.writeIncremental(legacy, fullRewrite: true, sqliteURL: sqliteURL)
                localManifest = legacy
            }
        }

        guard isConnected else {
            return localManifest ?? BackupManifest(destinationID: destID)
        }

        let driveURL = URL(fileURLWithPath: backupRootPath)
            .appendingPathComponent(BackupPaths.manifestFileName)
        let driveManifest = readManifest(at: driveURL)

        let resolved: BackupManifest
        switch (driveManifest, localManifest) {
        case (let d?, let l?):
            let dTime = d.lastBackupDate ?? .distantPast
            let lTime = l.lastBackupDate ?? .distantPast
            if dTime >= lTime && d.records.count >= l.records.count {
                resolved = d
            } else {
                var merged = d
                for (k, v) in l.records {
                    if let existing = merged.records[k] {
                        if v.backedUpAt > existing.backedUpAt {
                            merged.records[k] = v
                        }
                    } else {
                        merged.records[k] = v
                    }
                }
                if let lDate = l.lastBackupDate, lDate > (merged.lastBackupDate ?? .distantPast) {
                    merged.lastBackupDate = lDate
                }
                resolved = merged
            }
        case (let d?, nil):
            resolved = d
        case (nil, let l?):
            resolved = l
        case (nil, nil):
            resolved = BackupManifest(destinationID: destID)
        }

        // Always keep the local SQLite manifest in sync with the resolved drive manifest so
        // disconnecting later never treats already-backed-up items as unbacked up or caches them offline.
        if driveManifest != nil {
            let needsLocalSync = localManifest == nil
                || localManifest?.lastBackupDate != resolved.lastBackupDate
                || localManifest?.records != resolved.records
            if needsLocalSync {
                try? BackupManifestSQLite.writeIncremental(resolved, fullRewrite: true, sqliteURL: sqliteURL)
            }
        }
        return resolved
    }

    static func save(
        _ manifest: BackupManifest,
        backupRootPath: String,
        writeToDrive: Bool,
        upsertedIDs: Set<String> = [],
        deletedIDs: Set<String> = [],
        fullRewrite: Bool = true
    ) {
        let sqliteURL = BackupPaths.localManifestSQLiteURL(destinationID: manifest.destinationID)
        try? BackupManifestSQLite.writeIncremental(
            manifest,
            upsertedIDs: upsertedIDs,
            deletedIDs: deletedIDs,
            fullRewrite: fullRewrite,
            sqliteURL: sqliteURL
        )

        if writeToDrive {
            guard let data = try? encoder.encode(manifest) else { return }
            let rootURL = URL(fileURLWithPath: backupRootPath)
            if FileManager.default.fileExists(atPath: rootURL.path) {
                let driveURL = rootURL.appendingPathComponent(BackupPaths.manifestFileName)
                try? data.write(to: driveURL, options: .atomic)
            }
        }
    }

    static func clear(backupRootPath: String) {
        let destID = BackupPaths.destinationID(for: backupRootPath)
        let fm = FileManager.default
        let sqliteURL = BackupPaths.localManifestSQLiteURL(destinationID: destID)
        try? fm.removeItem(at: sqliteURL)
        try? fm.removeItem(at: URL(fileURLWithPath: sqliteURL.path + "-wal"))
        try? fm.removeItem(at: URL(fileURLWithPath: sqliteURL.path + "-shm"))
        let localURL = BackupPaths.localManifestURL(destinationID: destID)
        try? fm.removeItem(at: localURL)
        let driveURL = URL(fileURLWithPath: backupRootPath)
            .appendingPathComponent(BackupPaths.manifestFileName)
        try? fm.removeItem(at: driveURL)
    }

    private static func readManifest(at url: URL) -> BackupManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(BackupManifest.self, from: data)
    }
}

struct LocalCopySnapshot: Sendable {
    struct OfflineEntry: Sendable, Equatable {
        let url: URL
        let size: Int64
        let versionTag: String?
        let dateTimestamp: TimeInterval
    }

    var offlineEntries: [String: OfflineEntry]
    var backupRootURL: URL?
    var backupRecords: [String: BackupRecord]

    static let empty = LocalCopySnapshot(offlineEntries: [:], backupRootURL: nil, backupRecords: [:])

    /// Resolves an already-downloaded full-resolution copy of `item` from offline pre-cache
    /// or a connected external backup drive without initiating any network download.
    func downloadedURL(for item: MediaItem) -> URL? {
        if let entry = offlineEntries[item.id],
           BackupPlanner.isVersionMatch(
               item: item,
               versionTag: entry.versionTag,
               dateTimestamp: entry.dateTimestamp,
               size: entry.size
           ),
           BackupPlanner.verifyFileOnDisk(url: entry.url, expectedSize: entry.size) {
            return entry.url
        }
        if let backupRootURL,
           let record = backupRecords[item.id],
           BackupPlanner.isContentEqual(item: item, record: record) {
            let url = backupRootURL.appendingPathComponent(record.relativePath)
            if BackupPlanner.verifyFileOnDisk(url: url, expectedSize: record.size) {
                return url
            }
        }
        return nil
    }
}

final class LocalCopyIndex: @unchecked Sendable {
    static let shared = LocalCopyIndex()

    private let lock = NSLock()
    private var snapshot = LocalCopySnapshot.empty

    func current() -> LocalCopySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func update(_ newSnapshot: LocalCopySnapshot) {
        lock.lock()
        snapshot = newSnapshot
        lock.unlock()
    }

    func upsertOfflineEntry(_ entry: LocalCopySnapshot.OfflineEntry, itemID: String) {
        lock.lock()
        snapshot.offlineEntries[itemID] = entry
        lock.unlock()
    }

    func removeOfflineEntry(itemID: String) {
        lock.lock()
        snapshot.offlineEntries.removeValue(forKey: itemID)
        lock.unlock()
    }

    func clearOfflineEntries() {
        lock.lock()
        snapshot.offlineEntries.removeAll()
        lock.unlock()
    }

    func clearBackupDrive() {
        lock.lock()
        snapshot.backupRootURL = nil
        snapshot.backupRecords.removeAll()
        lock.unlock()
    }

    func downloadedURL(for item: MediaItem) -> URL? {
        current().downloadedURL(for: item)
    }
}

private struct OfflineCachedEntry: Codable, Sendable, Equatable {
    var itemID: String
    var fileName: String
    var size: Int64
    var versionTag: String?
    var dateTimestamp: TimeInterval
    var cachedAt: Date
}

private struct OfflineCacheManifest: Codable, Sendable {
    var destinationID: String
    var entries: [String: OfflineCachedEntry] = [:]
}

actor OfflineBackupCacheStore {
    static let shared = OfflineBackupCacheStore()

    private let customRootDir: URL?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()
    private var cache: [String: OfflineCacheManifest] = [:]

    init(rootDir: URL? = nil) {
        self.customRootDir = rootDir
    }

    private func cacheDir(for destinationID: String) -> URL {
        if let customRootDir {
            var dir = customRootDir.appendingPathComponent(Hashing.sha256Hex(destinationID), isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            return dir
        }
        return BackupPaths.offlineCacheDir(destinationID: destinationID)
    }

    private func manifestURL(for destinationID: String) -> URL {
        cacheDir(for: destinationID)
            .appendingPathComponent("staging_manifest.json")
    }

    private func loadManifest(for destinationID: String) -> OfflineCacheManifest {
        if let existing = cache[destinationID] { return existing }
        let url = manifestURL(for: destinationID)
        if let data = try? Data(contentsOf: url),
           let decoded = try? decoder.decode(OfflineCacheManifest.self, from: data) {
            cache[destinationID] = decoded
            return decoded
        }
        let fresh = OfflineCacheManifest(destinationID: destinationID)
        cache[destinationID] = fresh
        return fresh
    }

    private func saveManifest(_ manifest: OfflineCacheManifest) {
        cache[manifest.destinationID] = manifest
        guard let data = try? encoder.encode(manifest) else { return }
        try? data.write(to: manifestURL(for: manifest.destinationID), options: .atomic)
    }

    private func matchesItem(_ entry: OfflineCachedEntry, item: MediaItem) -> Bool {
        let tagSame: Bool
        if item.versionTag != nil || entry.versionTag != nil {
            tagSame = item.versionTag == entry.versionTag
        } else {
            tagSame = Int64(item.date.timeIntervalSince1970.rounded()) == Int64(entry.dateTimestamp.rounded())
        }
        let sizeSame: Bool
        if item.size <= 0 || entry.size <= 0 {
            sizeSame = true
        } else {
            sizeSame = item.size == entry.size
        }
        return tagSame && sizeSame
    }

    private func validatedManifest(for destinationID: String) -> (manifest: OfflineCacheManifest, changed: Bool) {
        var manifest = loadManifest(for: destinationID)
        let dir = cacheDir(for: destinationID)
        let fm = FileManager.default
        var changed = false
        var referencedFiles = Set<String>()

        for (itemID, entry) in manifest.entries {
            let fileURL = dir.appendingPathComponent(entry.fileName)
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            let diskSize = Int64(vals?.fileSize ?? -1)
            if vals?.isRegularFile != true || diskSize < 0 {
                manifest.entries.removeValue(forKey: itemID)
                try? fm.removeItem(at: fileURL)
                changed = true
            } else if entry.size > 0 && diskSize != entry.size {
                manifest.entries.removeValue(forKey: itemID)
                try? fm.removeItem(at: fileURL)
                changed = true
            } else {
                referencedFiles.insert(entry.fileName)
            }
        }

        // Remove any orphaned .cgcache files not referenced in the manifest.
        if let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for url in contents where url.pathExtension == "cgcache" && !referencedFiles.contains(url.lastPathComponent) {
                try? fm.removeItem(at: url)
            }
        }

        return (manifest, changed)
    }

    func stats(destinationID: String) -> (count: Int, bytes: Int64, cachedIDs: Set<String>) {
        let (manifest, changed) = validatedManifest(for: destinationID)
        if changed { saveManifest(manifest) }
        let total = manifest.entries.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
        return (manifest.entries.count, total, Set(manifest.entries.keys))
    }

    func cachedItemIDs(destinationID: String) -> Set<String> {
        let (manifest, changed) = validatedManifest(for: destinationID)
        if changed { saveManifest(manifest) }
        return Set(manifest.entries.keys)
    }

    func validEntriesSnapshot(destinationID: String) -> [String: LocalCopySnapshot.OfflineEntry] {
        let (manifest, changed) = validatedManifest(for: destinationID)
        if changed { saveManifest(manifest) }
        let dir = cacheDir(for: destinationID)
        var out: [String: LocalCopySnapshot.OfflineEntry] = [:]
        out.reserveCapacity(manifest.entries.count)
        for (id, entry) in manifest.entries {
            out[id] = LocalCopySnapshot.OfflineEntry(
                url: dir.appendingPathComponent(entry.fileName),
                size: entry.size,
                versionTag: entry.versionTag,
                dateTimestamp: entry.dateTimestamp
            )
        }
        return out
    }

    func cachedFileURLIfValid(for item: MediaItem, destinationID: String) -> URL? {
        var manifest = loadManifest(for: destinationID)
        guard let entry = manifest.entries[item.id] else { return nil }
        let fileURL = cacheDir(for: destinationID).appendingPathComponent(entry.fileName)
        let fm = FileManager.default
        let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let diskSize = Int64(vals?.fileSize ?? -1)
        let valid = vals?.isRegularFile == true
            && diskSize >= 0
            && (entry.size <= 0 || diskSize == entry.size)
            && matchesItem(entry, item: item)
        if valid {
            return fileURL
        }
        manifest.entries.removeValue(forKey: item.id)
        try? fm.removeItem(at: fileURL)
        saveManifest(manifest)
        return nil
    }

    func stagingPartURL(for item: MediaItem, destinationID: String) -> URL {
        let dir = cacheDir(for: destinationID)
        let fileName = ".\(Hashing.sha256Hex(item.id)).\(UUID().uuidString.prefix(6)).cgpart"
        return dir.appendingPathComponent(fileName)
    }

    func commitStagedFile(
        from partURL: URL,
        for item: MediaItem,
        destinationID: String
    ) -> (count: Int, bytes: Int64) {
        var manifest = loadManifest(for: destinationID)
        let fm = FileManager.default
        let fileName = "\(Hashing.sha256Hex(item.id)).cgcache"
        var finalURL = cacheDir(for: destinationID).appendingPathComponent(fileName)

        do {
            if let existing = manifest.entries[item.id], existing.fileName != fileName {
                try? fm.removeItem(at: cacheDir(for: destinationID).appendingPathComponent(existing.fileName))
            }
            try? fm.removeItem(at: finalURL)
            try fm.moveItem(at: partURL, to: finalURL)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? finalURL.setResourceValues(values)

            let diskSize = Int64((try? finalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let recordedSize = diskSize > 0 ? diskSize : max(0, item.size)
            let entry = OfflineCachedEntry(
                itemID: item.id,
                fileName: fileName,
                size: recordedSize,
                versionTag: item.versionTag,
                dateTimestamp: item.date.timeIntervalSince1970,
                cachedAt: .now
            )
            manifest.entries[item.id] = entry
            saveManifest(manifest)
            if customRootDir == nil {
                LocalCopyIndex.shared.upsertOfflineEntry(
                    LocalCopySnapshot.OfflineEntry(
                        url: finalURL,
                        size: recordedSize,
                        versionTag: entry.versionTag,
                        dateTimestamp: entry.dateTimestamp
                    ),
                    itemID: item.id
                )
            }
        } catch {
            try? fm.removeItem(at: partURL)
        }

        let total = manifest.entries.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
        return (manifest.entries.count, total)
    }

    func removeCachedItem(itemID: String, destinationID: String) -> (count: Int, bytes: Int64) {
        var manifest = loadManifest(for: destinationID)
        if let entry = manifest.entries.removeValue(forKey: itemID) {
            let fileURL = cacheDir(for: destinationID).appendingPathComponent(entry.fileName)
            try? FileManager.default.removeItem(at: fileURL)
            saveManifest(manifest)
            if customRootDir == nil {
                LocalCopyIndex.shared.removeOfflineEntry(itemID: itemID)
            }
        }
        let total = manifest.entries.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
        return (manifest.entries.count, total)
    }

    func reconcileAndPrune(
        destinationID: String,
        validPendingItems: [String: MediaItem]?,
        limitBytes: Int64
    ) -> (count: Int, bytes: Int64, cachedIDs: Set<String>) {
        var (manifest, changed) = validatedManifest(for: destinationID)
        let dir = cacheDir(for: destinationID)
        let fm = FileManager.default

        if limitBytes <= 0 {
            if !manifest.entries.isEmpty {
                for entry in manifest.entries.values {
                    try? fm.removeItem(at: dir.appendingPathComponent(entry.fileName))
                }
                manifest.entries.removeAll()
                changed = true
            }
        } else {
            if let validPendingItems {
                for (itemID, entry) in manifest.entries {
                    guard let pendingItem = validPendingItems[itemID],
                          matchesItem(entry, item: pendingItem) else {
                        manifest.entries.removeValue(forKey: itemID)
                        try? fm.removeItem(at: dir.appendingPathComponent(entry.fileName))
                        changed = true
                        continue
                    }
                    if pendingItem.size > 0 && pendingItem.size > limitBytes {
                        manifest.entries.removeValue(forKey: itemID)
                        try? fm.removeItem(at: dir.appendingPathComponent(entry.fileName))
                        changed = true
                    }
                }
            }

            var total = manifest.entries.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
            if total > limitBytes {
                let evictionOrder = manifest.entries.values.sorted { lhs, rhs in
                    if let validPendingItems,
                       let li = validPendingItems[lhs.itemID],
                       let ri = validPendingItems[rhs.itemID],
                       li.date != ri.date {
                        return li.date < ri.date
                    }
                    return lhs.cachedAt < rhs.cachedAt
                }
                for entry in evictionOrder {
                    if total <= limitBytes { break }
                    manifest.entries.removeValue(forKey: entry.itemID)
                    try? fm.removeItem(at: dir.appendingPathComponent(entry.fileName))
                    total -= max(0, entry.size)
                    changed = true
                }
            }
        }

        if changed {
            saveManifest(manifest)
        }
        let finalTotal = manifest.entries.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
        return (manifest.entries.count, finalTotal, Set(manifest.entries.keys))
    }

    func cleanupPartialFiles(destinationID: String?) {
        let fm = FileManager.default
        if let destinationID {
            BackupPaths.cleanupPartialFiles(in: cacheDir(for: destinationID))
        } else {
            let root = customRootDir ?? BackupPaths.offlineCacheRootDir
            guard fm.fileExists(atPath: root.path) else { return }
            BackupPaths.cleanupPartialFiles(in: root)
        }
    }

    func clear(destinationID: String) {
        cache[destinationID] = nil
        try? FileManager.default.removeItem(at: cacheDir(for: destinationID))
        if customRootDir == nil {
            LocalCopyIndex.shared.clearOfflineEntries()
        }
    }

    func clearAll() {
        cache.removeAll()
        try? FileManager.default.removeItem(at: customRootDir ?? BackupPaths.offlineCacheRootDir)
        if customRootDir == nil {
            LocalCopyIndex.shared.clearOfflineEntries()
        }
    }
}

enum BackupPlanner {
    static func buildPlan(
        items: [MediaItem],
        accounts: [Account],
        backupRootPath: String,
        selectedFolderPath: String,
        isConnected: Bool,
        mirrorDeletions: Bool,
        includeDeletions: Bool
    ) -> BackupPlan {
        let rootURL = URL(fileURLWithPath: backupRootPath)
        var manifest = BackupManifestStore.load(backupRootPath: backupRootPath, isConnected: isConnected)
        let fm = FileManager.default
        let rootExistsOnDisk = isConnected
            && fm.fileExists(atPath: selectedFolderPath)
            && fm.fileExists(atPath: backupRootPath)

        let accountFolders = BackupPaths.accountFolderNames(for: accounts)
        let sortedItems = items.sorted {
            if $0.accountID != $1.accountID { return $0.accountID < $1.accountID }
            if $0.folder != $1.folder { return $0.folder < $1.folder }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }

        let activeIDs = Set(sortedItems.map(\.id))
        var summary = BackupDiffSummary()
        summary.totalLibraryItems = sortedItems.count
        summary.scannedAt = .now
        summary.verifiedOnDrive = rootExistsOnDisk

        var claimedLowerPaths = Set<String>()
        var keptExisting: [(item: MediaItem, record: BackupRecord)] = []
        var newOrChanged: [MediaItem] = []

        // First reserve paths of existing records whose relative location did not change,
        // so moved or brand-new items never collide with stable backed-up files.
        for item in sortedItems {
            if let rec = manifest.records[item.id] {
                if rec.sourceFolder == item.folder && rec.sourceName == item.name {
                    claimedLowerPaths.insert(rec.relativePath.lowercased())
                }
                keptExisting.append((item, rec))
            } else {
                newOrChanged.append(item)
            }
        }

        var copyOps: [BackupOperation] = []
        var moveOps: [BackupOperation] = []
        var upToDateBytes: Int64 = 0

        for (item, rec) in keptExisting {
            let contentSame = isContentEqual(item: item, record: rec)
            let pathSame = (rec.sourceFolder == item.folder && rec.sourceName == item.name)
            let targetRelPath: String
            if pathSame {
                targetRelPath = rec.relativePath
            } else {
                let desired = BackupPaths.desiredRelativePath(for: item, accountFolders: accountFolders)
                targetRelPath = BackupPaths.uniqueRelativePath(
                    preferred: desired,
                    claimedLowerPaths: &claimedLowerPaths,
                    backupRootURL: rootURL,
                    checkDisk: rootExistsOnDisk,
                    allowingExistingPath: rec.relativePath
                )
            }

            let fileValidOnDisk: Bool
            if rootExistsOnDisk {
                fileValidOnDisk = verifyFileOnDisk(
                    url: rootURL.appendingPathComponent(rec.relativePath),
                    expectedSize: rec.size
                )
            } else {
                fileValidOnDisk = true
            }

            if contentSame && fileValidOnDisk {
                if targetRelPath == rec.relativePath {
                    summary.upToDateCount += 1
                    upToDateBytes += max(0, item.size)
                } else {
                    summary.movedCount += 1
                    moveOps.append(.move(
                        item: item,
                        fromRelativePath: rec.relativePath,
                        toRelativePath: targetRelPath,
                        previousRecord: rec
                    ))
                }
            } else if !contentSame {
                summary.updatedCount += 1
                summary.bytesToTransfer += max(0, item.size)
                let oldPath = (rec.relativePath != targetRelPath) ? rec.relativePath : nil
                copyOps.append(.copy(
                    item: item,
                    targetRelativePath: targetRelPath,
                    replacingRelativePath: oldPath,
                    kind: .updated
                ))
            } else {
                summary.missingOnDriveCount += 1
                summary.bytesToTransfer += max(0, item.size)
                copyOps.append(.copy(
                    item: item,
                    targetRelativePath: targetRelPath,
                    replacingRelativePath: rec.relativePath != targetRelPath ? rec.relativePath : nil,
                    kind: .missingOnDrive
                ))
            }
        }

        for item in newOrChanged {
            let desired = BackupPaths.desiredRelativePath(for: item, accountFolders: accountFolders)
            let targetRel = BackupPaths.uniqueRelativePath(
                preferred: desired,
                claimedLowerPaths: &claimedLowerPaths,
                backupRootURL: rootURL,
                checkDisk: rootExistsOnDisk
            )
            summary.newCount += 1
            summary.bytesToTransfer += max(0, item.size)
            copyOps.append(.copy(
                item: item,
                targetRelativePath: targetRel,
                replacingRelativePath: nil,
                kind: .added
            ))
        }

        var deleteOps: [BackupOperation] = []
        if includeDeletions {
            let orphans = manifest.records.values
                .filter { !activeIDs.contains($0.itemID) }
                .sorted { $0.relativePath < $1.relativePath }
            summary.removedFromLibraryCount = orphans.count
            if mirrorDeletions {
                for rec in orphans {
                    deleteOps.append(.delete(record: rec))
                }
            }
        }

        summary.upToDateBytes = upToDateBytes
        manifest.lastScanDate = summary.scannedAt

        let operations = moveOps + copyOps + deleteOps
        return BackupPlan(summary: summary, operations: operations, manifest: manifest)
    }

    static func isVersionMatch(
        item: MediaItem,
        versionTag: String?,
        dateTimestamp: TimeInterval,
        size: Int64
    ) -> Bool {
        let tagSame: Bool
        if item.versionTag != nil || versionTag != nil {
            tagSame = item.versionTag == versionTag
        } else {
            tagSame = Int64(item.date.timeIntervalSince1970.rounded()) == Int64(dateTimestamp.rounded())
        }
        let sizeSame: Bool
        if item.size <= 0 || size <= 0 {
            sizeSame = true
        } else {
            sizeSame = item.size == size
        }
        return tagSame && sizeSame
    }

    static func isContentEqual(item: MediaItem, record: BackupRecord) -> Bool {
        isVersionMatch(
            item: item,
            versionTag: record.versionTag,
            dateTimestamp: record.dateTimestamp,
            size: record.size
        )
    }

    static func verifyFileOnDisk(url: URL, expectedSize: Int64) -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let vals = try? url.resourceValues(forKeys: keys),
              vals.isRegularFile == true else {
            return false
        }
        if expectedSize > 0 {
            return Int64(vals.fileSize ?? -1) == expectedSize
        }
        return true
    }
}

// MARK: - Cancellable Streaming Transfer

private final class DownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = DownloadSession()

    private struct Entry {
        let task: URLSessionDownloadTask
        let stagingURL: URL
        let onProgress: @Sendable (Int64, Int64) -> Void
        var continuation: CheckedContinuation<Void, Error>?
        var lastReportedTime: CFAbsoluteTime = 0
        var moveError: Error?
        var moved = false
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func download(
        request: URLRequest,
        to stagingURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        try Task.checkCancellation()
        let task = session.downloadTask(with: request)
        let id = task.taskIdentifier

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                entries[id] = Entry(
                    task: task,
                    stagingURL: stagingURL,
                    onProgress: onProgress,
                    continuation: cont
                )
                lock.unlock()
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.cancelTask(id: id)
        }
    }

    private func cancelTask(id: Int) {
        lock.lock()
        let removed = entries.removeValue(forKey: id)
        lock.unlock()
        if let removed {
            removed.task.cancel()
            try? FileManager.default.removeItem(at: removed.stagingURL)
            removed.continuation?.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard var entry = entries[downloadTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        let shouldReport = (now - entry.lastReportedTime) >= 0.12
        if shouldReport {
            entry.lastReportedTime = now
            entries[downloadTask.taskIdentifier] = entry
        }
        let callback = entry.onProgress
        lock.unlock()
        if shouldReport {
            callback(totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let fm = FileManager.default
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            lock.lock()
            if var entry = entries[downloadTask.taskIdentifier] {
                entry.moveError = GalleryError.http(http.statusCode, "")
                entries[downloadTask.taskIdentifier] = entry
            }
            lock.unlock()
            return
        }

        lock.lock()
        let stagingURL = entries[downloadTask.taskIdentifier]?.stagingURL
        lock.unlock()
        guard let stagingURL else { return }

        do {
            try? fm.removeItem(at: stagingURL)
            try fm.moveItem(at: location, to: stagingURL)
            lock.lock()
            if var entry = entries[downloadTask.taskIdentifier] {
                entry.moved = true
                entries[downloadTask.taskIdentifier] = entry
            }
            lock.unlock()
        } catch {
            lock.lock()
            if var entry = entries[downloadTask.taskIdentifier] {
                entry.moveError = error
                entries[downloadTask.taskIdentifier] = entry
            }
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = entries.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let entry else { return }

        if let error {
            try? FileManager.default.removeItem(at: entry.stagingURL)
            if (error as? URLError)?.code == .cancelled {
                entry.continuation?.resume(throwing: CancellationError())
            } else {
                entry.continuation?.resume(throwing: error)
            }
            return
        }
        if let moveError = entry.moveError {
            try? FileManager.default.removeItem(at: entry.stagingURL)
            entry.continuation?.resume(throwing: moveError)
            return
        }
        guard entry.moved else {
            entry.continuation?.resume(throwing: GalleryError.badResponse)
            return
        }
        entry.continuation?.resume(returning: ())
    }
}

private enum BackupTransfer {
    @discardableResult
    static func copyItem(
        _ item: MediaItem,
        account: Account,
        to destinationURL: URL,
        driveSelectedPath: String,
        cachedFileURL: URL?,
        prestagedURL: URL? = nil,
        verifyChecksums: Bool = false,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> (usedCache: Bool, sha256: String?) {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: driveSelectedPath) else {
            throw BackupTransferError.driveDisconnected
        }

        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let partName = ".\(BackupPaths.sanitizeComponent(destinationURL.lastPathComponent)).\(UUID().uuidString.prefix(8)).cgpart"
        let tempDestURL = destDir.appendingPathComponent(partName)
        defer { try? fm.removeItem(at: tempDestURL) }

        var usedCache = false
        var computedDigest: String?
        if let cachedFileURL, fm.fileExists(atPath: cachedFileURL.path) {
            do {
                computedDigest = try copyLocalFile(
                    from: cachedFileURL,
                    to: tempDestURL,
                    expectedSize: item.size,
                    driveSelectedPath: driveSelectedPath,
                    computeSHA256: verifyChecksums,
                    onProgress: onProgress
                )
                usedCache = true
            } catch is CancellationError {
                throw CancellationError()
            } catch BackupTransferError.driveDisconnected {
                throw BackupTransferError.driveDisconnected
            } catch {
                try? fm.removeItem(at: tempDestURL)
                usedCache = false
                computedDigest = nil
            }
        }

        if !usedCache {
            if let prestagedURL, fm.fileExists(atPath: prestagedURL.path) {
                computedDigest = try copyLocalFile(
                    from: prestagedURL,
                    to: tempDestURL,
                    expectedSize: item.size,
                    driveSelectedPath: driveSelectedPath,
                    computeSHA256: verifyChecksums,
                    onProgress: onProgress
                )
            } else {
                let access = try await Providers.make(account.kind).access(for: item, account: account)
                try Task.checkCancellation()

                if access.url.isFileURL {
                    let sourceURL = access.url
                    let wasPlaceholder = VideoFrameService.isCloudPlaceholder(url: sourceURL)
                    if wasPlaceholder {
                        await CloudPlaceholderEvictor.shared.beginAccess(url: sourceURL)
                    }
                    do {
                        computedDigest = try copyLocalFile(
                            from: sourceURL,
                            to: tempDestURL,
                            expectedSize: item.size,
                            driveSelectedPath: driveSelectedPath,
                            computeSHA256: verifyChecksums,
                            onProgress: onProgress
                        )
                    } catch {
                        if wasPlaceholder {
                            await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: sourceURL)
                        }
                        throw error
                    }
                    if wasPlaceholder {
                        await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: sourceURL)
                    }
                } else {
                    let localStaging = FileManager.default.temporaryDirectory
                        .appendingPathComponent("cg-backup-\(UUID().uuidString).tmp")
                    defer { try? fm.removeItem(at: localStaging) }

                    var req = URLRequest(url: access.url)
                    for (k, v) in access.headers { req.setValue(v, forHTTPHeaderField: k) }

                    try await DownloadSession.shared.download(request: req, to: localStaging) { written, expected in
                        let total = expected > 0 ? expected : max(0, item.size)
                        onProgress(written, total)
                    }
                    try Task.checkCancellation()
                    guard fm.fileExists(atPath: driveSelectedPath) else {
                        throw BackupTransferError.driveDisconnected
                    }
                    computedDigest = try copyLocalFile(
                        from: localStaging,
                        to: tempDestURL,
                        expectedSize: item.size,
                        driveSelectedPath: driveSelectedPath,
                        computeSHA256: verifyChecksums,
                        onProgress: { _, _ in }
                    )
                }
            }
        }

        if verifyChecksums, let expectedDigest = computedDigest {
            try Task.checkCancellation()
            let driveDigest = try sha256File(at: tempDestURL, driveSelectedPath: driveSelectedPath)
            if driveDigest != expectedDigest {
                throw BackupTransferError.checksumMismatch
            }
        }

        try Task.checkCancellation()
        guard fm.fileExists(atPath: driveSelectedPath) else {
            throw BackupTransferError.driveDisconnected
        }

        try? fm.setAttributes([
            .creationDate: item.date,
            .modificationDate: item.date
        ], ofItemAtPath: tempDestURL.path)

        try? fm.removeItem(at: destinationURL)
        try fm.moveItem(at: tempDestURL, to: destinationURL)
        return (usedCache, computedDigest)
    }

    static func stageItemToLocalFile(
        _ item: MediaItem,
        account: Account,
        to partURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let dir = partURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let access = try await Providers.make(account.kind).access(for: item, account: account)
        try Task.checkCancellation()

        if access.url.isFileURL {
            let sourceURL = access.url
            let wasPlaceholder = VideoFrameService.isCloudPlaceholder(url: sourceURL)
            if wasPlaceholder {
                await CloudPlaceholderEvictor.shared.beginAccess(url: sourceURL)
            }
            do {
                _ = try copyLocalFile(
                    from: sourceURL,
                    to: partURL,
                    expectedSize: item.size,
                    driveSelectedPath: nil,
                    computeSHA256: false,
                    onProgress: onProgress
                )
            } catch {
                if wasPlaceholder {
                    await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: sourceURL)
                }
                try? fm.removeItem(at: partURL)
                throw error
            }
            if wasPlaceholder {
                await CloudPlaceholderEvictor.shared.endAccessAndEvict(url: sourceURL)
            }
        } else {
            var req = URLRequest(url: access.url)
            for (k, v) in access.headers { req.setValue(v, forHTTPHeaderField: k) }

            do {
                try await DownloadSession.shared.download(request: req, to: partURL) { written, expected in
                    let total = expected > 0 ? expected : max(0, item.size)
                    onProgress(written, total)
                }
            } catch {
                try? fm.removeItem(at: partURL)
                throw error
            }
        }

        try Task.checkCancellation()
        try? fm.setAttributes([
            .creationDate: item.date,
            .modificationDate: item.date
        ], ofItemAtPath: partURL.path)
    }

    static func sha256File(at url: URL, driveSelectedPath: String? = nil) throws -> String {
        let fm = FileManager.default
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var hasher = SHA256()
        let chunkSize = 1_048_576
        while true {
            try Task.checkCancellation()
            if let driveSelectedPath, !fm.fileExists(atPath: driveSelectedPath) {
                throw BackupTransferError.driveDisconnected
            }
            let data = try reader.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return Hashing.hexString(hasher.finalize())
    }

    private static func copyLocalFile(
        from sourceURL: URL,
        to tempDestURL: URL,
        expectedSize: Int64,
        driveSelectedPath: String?,
        computeSHA256: Bool,
        onProgress: @Sendable (Int64, Int64) -> Void
    ) throws -> String? {
        let fm = FileManager.default
        if let driveSelectedPath, !fm.fileExists(atPath: driveSelectedPath) {
            throw BackupTransferError.driveDisconnected
        }

        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }

        _ = fm.createFile(atPath: tempDestURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: tempDestURL)
        defer { try? writer.close() }

        let totalSize: Int64
        if expectedSize > 0 {
            totalSize = expectedSize
        } else {
            let attrs = try? fm.attributesOfItem(atPath: sourceURL.path)
            totalSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        var hasher = computeSHA256 ? SHA256() : nil
        let chunkSize = 1_048_576
        var copied: Int64 = 0
        var lastReport = CFAbsoluteTimeGetCurrent()

        while true {
            try Task.checkCancellation()
            if let driveSelectedPath, !fm.fileExists(atPath: driveSelectedPath) {
                throw BackupTransferError.driveDisconnected
            }
            let data = try reader.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            hasher?.update(data: data)
            try writer.write(contentsOf: data)
            copied += Int64(data.count)

            let now = CFAbsoluteTimeGetCurrent()
            if now - lastReport >= 0.12 {
                lastReport = now
                onProgress(copied, totalSize)
            }
        }
        onProgress(copied, max(totalSize, copied))
        try writer.synchronize()
        return hasher.map { Hashing.hexString($0.finalize()) }
    }
}

/// Bounded lookahead downloader that pre-stages upcoming remote backup items into temp files while
/// the current file is writing to the external drive.
private actor RemoteBackupPrestagePool {
    private var tasks: [String: (url: URL, task: Task<URL, Error>)] = [:]

    func scheduleLookahead(items: [(item: MediaItem, account: Account)]) {
        for entry in items where entry.account.kind != .local {
            let item = entry.item
            let account = entry.account
            guard tasks[item.id] == nil else { continue }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cg-prestage-\(UUID().uuidString).tmp")
            let task = Task.detached(priority: .utility) {
                try await BackupTransfer.stageItemToLocalFile(item, account: account, to: tempURL) { _, _ in }
                return tempURL
            }
            tasks[item.id] = (tempURL, task)
        }
    }

    func consumeIfReady(for itemID: String) async -> URL? {
        guard let entry = tasks.removeValue(forKey: itemID) else { return nil }
        do {
            return try await entry.task.value
        } catch {
            try? FileManager.default.removeItem(at: entry.url)
            return nil
        }
    }

    func cancelAll() {
        for (_, entry) in tasks {
            entry.task.cancel()
            try? FileManager.default.removeItem(at: entry.url)
        }
        tasks.removeAll()
    }
}

private enum BackupTransferError: LocalizedError {
    case driveDisconnected
    case checksumMismatch

    var errorDescription: String? {
        switch self {
        case .driveDisconnected: "External drive disconnected."
        case .checksumMismatch: "SHA-256 verification failed after copying to the external drive."
        }
    }
}

private enum BackupExecutionSetupError: Error, Sendable {
    case driveDisconnected
    case cannotWrite(String)
}

private struct BackupExecutionSetup: Sendable {
    let plan: BackupPlan
    let ops: [BackupOperation]
    let totalBytes: Int64
}

private struct OfflineCacheSetupPlan: Sendable {
    let initialCount: Int
    let initialBytes: Int64
    let pendingItems: [MediaItem]
    let pendingByID: [String: MediaItem]
    let queue: [MediaItem]
    let skippedOversizedCount: Int
    let blockedNetworkReason: OfflineCachePauseReason?
    let hadRemoteBlocked: Bool
    let insufficientMacSpace: Bool
    let isDriveConnected: Bool
}

private enum OfflineCacheWorkerOutcome: Sendable {
    case success(count: Int, bytes: Int64)
    case cancelled
    case failed(message: String, isNetworkError: Bool)
}

private struct OfflineCacheWorkerResult: Sendable {
    let itemID: String
    let itemName: String
    let reservedBytes: Int64
    let partURL: URL
    let outcome: OfflineCacheWorkerOutcome
}

private struct DriveInfoResolution: Sendable {
    let info: BackupDriveInfo?
    let updatedSelectedPath: String?
    let updatedRootPath: String?
    let updatedBookmarkData: Data?
}

// MARK: - BackupManager

@MainActor
@Observable
final class BackupManager {
    static let shared = BackupManager()

    private(set) var config: BackupConfig = BackupConfig()
    private(set) var driveInfo: BackupDriveInfo?
    private(set) var state: BackupState = .idle
    private(set) var diff: BackupDiffSummary = BackupDiffSummary()
    private(set) var progress: BackupRunProgress?
    private(set) var lastRunSummary: BackupRunSummary?
    private(set) var backedUpItemCount: Int = 0
    private(set) var lastBackupDate: Date?
    private(set) var offlineCacheBytes: Int64 = 0
    private(set) var offlineCacheItemCount: Int = 0
    private(set) var offlineCacheState: OfflineBackupCacheState = .idle
    private(set) var offlineCacheProgress: OfflineBackupCacheProgress?
    private(set) var offlineCacheQueuedCount: Int = 0
    private(set) var offlineCacheSkippedOversizedCount: Int = 0
    private(set) var isVerifyingDrive = false
    private(set) var lastVerificationSummary: BackupVerificationSummary?
    var globalPauseActive = false

    @ObservationIgnored private var latestItems: [MediaItem] = []
    @ObservationIgnored private var latestAccounts: [Account] = []
    @ObservationIgnored private var libraryIsSyncing = false

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var debounceScanTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var offlineCacheTask: Task<Void, Never>?
    @ObservationIgnored private var offlineCacheGeneration = 0
    @ObservationIgnored private var mountObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var offlineCacheInFlightProgress: [String: (transferred: Int64, total: Int64, name: String)] = [:]
    @ObservationIgnored private var activeManifestSnapshot: (
        manifest: BackupManifest,
        rootPath: String,
        upsertedIDs: Set<String>,
        deletedIDs: Set<String>,
        fullRewrite: Bool
    )?

    init() {
        loadConfig()
        if let selected = config.selectedFolderPath, let root = config.backupRootPath {
            let url = URL(fileURLWithPath: selected)
            driveInfo = BackupDriveInfo(
                selectedPath: selected,
                backupRootPath: root,
                displayName: config.volumeName ?? url.lastPathComponent,
                volumeName: config.volumeName,
                volumeUUID: config.volumeUUID,
                isConnected: false,
                isExternal: selected.hasPrefix("/Volumes/"),
                isWritable: false,
                availableBytes: nil,
                totalBytes: nil
            )
        }
        installVolumeObservers()
        refreshOfflineCacheStats()
        Task { [weak self] in
            await self?.refreshDriveInfoAsync()
            await self?.refreshLocalCopyIndex()
        }
    }

    // MARK: Local Copy Index

    func localCopySnapshot() async -> LocalCopySnapshot {
        guard hasDestination, let rootPath = config.backupRootPath else {
            LocalCopyIndex.shared.update(.empty)
            return .empty
        }
        let connected = isDriveConnected
        let destID = BackupPaths.destinationID(for: rootPath)
        let activeRecords = activeManifestSnapshot?.manifest.records
        let offlineEntries = await OfflineBackupCacheStore.shared.validEntriesSnapshot(destinationID: destID)
        let backupRecords: [String: BackupRecord]
        let backupRootURL: URL?
        if connected {
            backupRootURL = URL(fileURLWithPath: rootPath)
            if let activeRecords {
                backupRecords = activeRecords
            } else {
                backupRecords = await Task.detached(priority: .utility) {
                    BackupManifestStore.load(backupRootPath: rootPath, isConnected: true).records
                }.value
            }
        } else {
            backupRootURL = nil
            backupRecords = [:]
        }
        let snapshot = LocalCopySnapshot(
            offlineEntries: offlineEntries,
            backupRootURL: backupRootURL,
            backupRecords: backupRecords
        )
        LocalCopyIndex.shared.update(snapshot)
        return snapshot
    }

    func refreshLocalCopyIndex(using manifest: BackupManifest? = nil) async {
        guard hasDestination, let rootPath = config.backupRootPath else {
            LocalCopyIndex.shared.update(.empty)
            return
        }
        let connected = isDriveConnected
        let destID = BackupPaths.destinationID(for: rootPath)
        let offlineEntries = await OfflineBackupCacheStore.shared.validEntriesSnapshot(destinationID: destID)
        let backupRecords: [String: BackupRecord]
        let backupRootURL: URL?
        if connected {
            backupRootURL = URL(fileURLWithPath: rootPath)
            if let manifest {
                backupRecords = manifest.records
            } else if let active = activeManifestSnapshot {
                backupRecords = active.manifest.records
            } else {
                backupRecords = await Task.detached(priority: .utility) {
                    BackupManifestStore.load(backupRootPath: rootPath, isConnected: true).records
                }.value
            }
        } else {
            backupRootURL = nil
            backupRecords = [:]
        }
        LocalCopyIndex.shared.update(LocalCopySnapshot(
            offlineEntries: offlineEntries,
            backupRootURL: backupRootURL,
            backupRecords: backupRecords
        ))
    }

    // MARK: Derived Properties

    var hasDestination: Bool {
        config.selectedFolderPath != nil && config.backupRootPath != nil
    }

    var isDriveConnected: Bool {
        driveInfo?.isConnected == true
    }

    var offlineCacheLimitBytes: Int64 {
        config.offlineCacheLimitMB <= 0 ? 0 : Int64(config.offlineCacheLimitMB) * 1_000_000
    }

    var offlineCacheSidebarProgress: ActivityProgress? {
        switch offlineCacheState {
        case .caching:
            if let p = offlineCacheProgress {
                let done = p.completedItems
                let total = max(1, p.totalItems)
                let current = p.currentItemName.map { " • \($0)" } ?? ""
                return ActivityProgress(
                    id: "backupOfflineCache",
                    label: "Pre-cache \(done)/\(total)",
                    detail: "Caching pending backup files offline (\(done) of \(total))\(current)",
                    symbol: "icloud.and.arrow.down",
                    fraction: p.fraction
                )
            }
            return ActivityProgress(
                id: "backupOfflineCache",
                label: "Pre-caching…",
                detail: "Preparing offline backup cache…",
                symbol: "icloud.and.arrow.down",
                fraction: 0
            )
        case .pausedWaitingForNetwork(let reason):
            let detail = reason == .waitingForNetwork
                ? "Offline cache paused — waiting for internet"
                : "Offline cache paused — Low Data Mode / Hotspot"
            return ActivityProgress(
                id: "backupOfflineCache",
                label: "Pre-cache paused",
                detail: detail,
                symbol: reason == .waitingForNetwork ? "wifi.slash" : "antenna.radiowaves.left.and.right.slash",
                fraction: nil
            )
        case .idle, .pausedByUser, .failed:
            return nil
        }
    }

    var statusLabel: String {
        switch state {
        case .idle:
            if !hasDestination { return "No drive selected" }
            if !isDriveConnected { return "Drive disconnected" }
            let pending = diff.pendingActionCount(mirrorDeletions: config.mirrorDeletions)
            return pending == 0 ? "Up to date" : "\(pending) changes ready"
        case .scanning:
            return "Scanning for changes…"
        case .backingUp:
            return "Backing up…"
        case .paused(let reason):
            switch reason {
            case .user: return "Paused"
            case .driveDisconnected: return "Paused — drive disconnected"
            case .waitingForCharger: return "Paused — waiting for charger"
            case .waitingForNetwork: return "Paused — waiting for internet"
            case .waitingForUnmeteredNetwork: return "Paused — Low Data Mode / Hotspot"
            }
        case .completed:
            return "Backup complete"
        case .failed(let msg):
            return msg
        }
    }

    var sidebarProgress: ActivityProgress? {
        switch state {
        case .scanning:
            return ActivityProgress(
                id: "backup",
                label: "Backup scan…",
                detail: "Scanning external drive for changes…",
                symbol: "externaldrive.badge.timemachine",
                fraction: nil
            )
        case .backingUp:
            if let p = progress {
                let done = p.completedItems
                let total = max(1, p.totalItems)
                let current = p.currentItemName.map { " • \($0)" } ?? ""
                return ActivityProgress(
                    id: "backup",
                    label: "Backup \(done)/\(total)",
                    detail: "Backing up to \(driveInfo?.displayName ?? "External Drive") (\(done) of \(total))\(current)",
                    symbol: "externaldrive.badge.timemachine",
                    fraction: p.fraction
                )
            }
            return ActivityProgress(
                id: "backup",
                label: "Backing up…",
                detail: "Preparing external drive backup…",
                symbol: "externaldrive.badge.timemachine",
                fraction: 0
            )
        case .paused(let reason):
            guard hasDestination else { return nil }
            let pending = diff.pendingActionCount(mirrorDeletions: config.mirrorDeletions)
            guard progress != nil || pending > 0 else { return nil }
            let total = progress?.totalItems ?? pending
            let done = progress?.completedItems ?? 0
            let symbol: String
            let label: String
            let detail: String
            switch reason {
            case .user:
                symbol = "pause.circle"
                label = total > 0 ? "Backup paused \(done)/\(total)" : "Backup paused"
                detail = "External drive backup paused (\(done) of \(total) completed)"
            case .driveDisconnected:
                symbol = "externaldrive.badge.exclamationmark"
                label = "Drive unplugged"
                detail = "External drive disconnected — reconnect to resume backup"
            case .waitingForCharger:
                symbol = "bolt.slash"
                label = "Backup paused"
                detail = "External drive backup paused until Mac is charging"
            case .waitingForNetwork:
                symbol = "wifi.slash"
                label = "Waiting for internet"
                detail = "External drive backup paused until internet returns (\(done) of \(total) completed)"
            case .waitingForUnmeteredNetwork:
                symbol = "antenna.radiowaves.left.and.right.slash"
                label = "Backup paused"
                detail = "External drive backup paused on Low Data Mode or Hotspot (\(done) of \(total) completed)"
            }
            return ActivityProgress(
                id: "backup",
                label: label,
                detail: detail,
                symbol: symbol,
                fraction: progress?.fraction
            )
        case .idle, .completed, .failed:
            return nil
        }
    }

    // MARK: Destination Management

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use for Backup"
        panel.message = "Choose an external drive or folder where Cloud Gallery will keep incremental backups."
        if let volumes = URL(string: "file:///Volumes") {
            panel.directoryURL = volumes
        }
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        setDestination(picked)
    }

    func setDestination(_ folderURL: URL) {
        if state == .backingUp {
            pauseBackup(reason: .user)
        }
        let previousRoot = config.backupRootPath
        cancelOfflineCaching(nextState: .idle)
        let std = folderURL.standardizedFileURL
        let root = BackupPaths.resolveBackupRoot(forSelectedFolder: std)
        let bookmark = try? std.bookmarkData(
            options: [],
            includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey],
            relativeTo: nil
        )
        let vals = try? std.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey])

        config.selectedFolderPath = std.path
        config.backupRootPath = root.path
        config.bookmarkData = bookmark
        config.volumeUUID = vals?.volumeUUIDString
        config.volumeName = vals?.volumeName
        config.persistedPauseReason = nil
        progress = nil
        lastRunSummary = nil
        lastVerificationSummary = nil
        offlineCacheQueuedCount = 0
        offlineCacheSkippedOversizedCount = 0
        state = .idle
        saveConfig()

        if let previousRoot, previousRoot != root.path {
            let oldDestID = BackupPaths.destinationID(for: previousRoot)
            Task {
                await OfflineBackupCacheStore.shared.clear(destinationID: oldDestID)
            }
        }

        refreshDriveInfoSync()
        refreshOfflineCacheStats()
        scanForChanges(force: true)
    }

    func clearDestination() {
        let oldRoot = config.backupRootPath
        cancelOfflineCaching(nextState: .idle)
        runTask?.cancel()
        runTask = nil
        scanTask?.cancel()
        scanTask = nil
        config.selectedFolderPath = nil
        config.backupRootPath = nil
        config.bookmarkData = nil
        config.volumeUUID = nil
        config.volumeName = nil
        config.persistedPauseReason = nil
        driveInfo = nil
        progress = nil
        lastRunSummary = nil
        lastVerificationSummary = nil
        diff = BackupDiffSummary()
        backedUpItemCount = 0
        lastBackupDate = nil
        offlineCacheBytes = 0
        offlineCacheItemCount = 0
        offlineCacheQueuedCount = 0
        offlineCacheSkippedOversizedCount = 0
        state = .idle
        saveConfig()
        if let oldRoot {
            let oldDestID = BackupPaths.destinationID(for: oldRoot)
            Task {
                await OfflineBackupCacheStore.shared.clear(destinationID: oldDestID)
            }
        }
    }

    func revealInFinder() {
        refreshDriveInfoSync()
        guard let info = driveInfo, info.isConnected else { return }
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: info.backupRootPath)
        if fm.fileExists(atPath: rootURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([rootURL])
        } else {
            let selectedURL = URL(fileURLWithPath: info.selectedPath)
            NSWorkspace.shared.activateFileViewerSelecting([selectedURL])
        }
    }

    func resetBackupManifest() {
        guard let rootPath = config.backupRootPath else { return }
        if state == .backingUp { pauseBackup(reason: .user) }
        cancelOfflineCaching(nextState: .idle)
        BackupManifestStore.clear(backupRootPath: rootPath)
        backedUpItemCount = 0
        lastBackupDate = nil
        progress = nil
        lastRunSummary = nil
        lastVerificationSummary = nil
        offlineCacheSkippedOversizedCount = 0
        clearPersistedPause()
        state = .idle
        Task {
            await BackupActivityLog.shared.append(category: "backup", message: "Reset backup tracking history.")
        }
        scanForChanges(force: true)
    }

    // MARK: Options

    func setAutoBackupOnChanges(_ enabled: Bool) {
        config.autoBackupOnChanges = enabled
        saveConfig()
        if enabled {
            triggerAutoBackupIfEligible()
        }
    }

    func setAutoResumeWhenConnected(_ enabled: Bool) {
        config.autoResumeWhenConnected = enabled
        saveConfig()
    }

    func setMirrorDeletions(_ enabled: Bool) {
        config.mirrorDeletions = enabled
        saveConfig()
        scanForChanges(force: true)
    }

    func setOnlyWhileCharging(_ enabled: Bool) {
        config.onlyWhileCharging = enabled
        saveConfig()
        handlePowerSourceChanged()
    }

    func setPauseOnLowDataOrHotspot(_ enabled: Bool) {
        config.pauseOnLowDataOrHotspot = enabled
        saveConfig()
        handleNetworkStateChanged()
    }

    func setVerifyBackupChecksums(_ enabled: Bool) {
        config.verifyBackupChecksums = enabled
        saveConfig()
    }

    func setOfflineCacheLimitMB(_ limitMB: Int) {
        let clamped = max(0, limitMB)
        let previousMB = config.offlineCacheLimitMB
        guard previousMB != clamped else { return }
        config.offlineCacheLimitMB = clamped
        saveConfig()

        if clamped == 0 {
            offlineCacheSkippedOversizedCount = 0
            clearOfflineCache()
            return
        }

        if offlineCacheState == .pausedByUser {
            offlineCacheState = .idle
        }
        if clamped > previousMB && offlineCacheState == .caching {
            cancelOfflineCaching(nextState: .idle)
        }
        guard let rootPath = config.backupRootPath else { return }
        let destID = BackupPaths.destinationID(for: rootPath)
        let limitBytes = offlineCacheLimitBytes
        let latestPending = latestItems
        let latestAccountsSnapshot = latestAccounts
        let selectedPath = config.selectedFolderPath
        let mirror = config.mirrorDeletions
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> (count: Int, bytes: Int64, skippedOversized: Int, queued: Int) in
                var validPending: [String: MediaItem]? = nil
                if let selectedPath, !latestPending.isEmpty {
                    let plan = BackupPlanner.buildPlan(
                        items: latestPending,
                        accounts: latestAccountsSnapshot,
                        backupRootPath: rootPath,
                        selectedFolderPath: selectedPath,
                        isConnected: false,
                        mirrorDeletions: mirror,
                        includeDeletions: false
                    )
                    var map: [String: MediaItem] = [:]
                    for op in plan.operations {
                        if case .copy(let item, _, _, _) = op {
                            map[item.id] = item
                        }
                    }
                    validPending = map
                }
                let stats = await OfflineBackupCacheStore.shared.reconcileAndPrune(
                    destinationID: destID,
                    validPendingItems: validPending,
                    limitBytes: limitBytes
                )
                let oversized = validPending?.values.reduce(0) { count, item in
                    guard !stats.cachedIDs.contains(item.id), limitBytes > 0, item.size > limitBytes else { return count }
                    return count + 1
                } ?? 0
                let queued = validPending?.values.reduce(0) { count, item in
                    guard !stats.cachedIDs.contains(item.id) else { return count }
                    let remaining = max(0, limitBytes - stats.bytes)
                    return (item.size <= 0 || item.size <= remaining) ? count + 1 : count
                } ?? 0
                return (stats.count, stats.bytes, oversized, queued)
            }.value
            await MainActor.run {
                guard let self else { return }
                self.offlineCacheItemCount = result.count
                self.offlineCacheBytes = result.bytes
                self.offlineCacheSkippedOversizedCount = result.skippedOversized
                self.offlineCacheQueuedCount = result.queued
                if !self.isDriveConnected && !self.libraryIsSyncing && result.queued > 0 {
                    self.startOfflineCaching(userInitiated: true)
                }
            }
        }
    }

    func startOfflineCaching(userInitiated: Bool = true) {
        guard hasDestination,
              let selectedPath = config.selectedFolderPath,
              let rootPath = config.backupRootPath,
              config.offlineCacheLimitMB > 0 else { return }

        guard !isDriveConnected else {
            cancelOfflineCaching(nextState: .idle)
            return
        }
        if offlineCacheState == .caching { return }

        let previousTask = offlineCacheTask
        previousTask?.cancel()
        offlineCacheGeneration += 1
        let gen = offlineCacheGeneration
        offlineCacheState = .caching
        offlineCacheProgress = OfflineBackupCacheProgress(
            completedItems: 0,
            totalItems: max(1, offlineCacheQueuedCount),
            cachedBytes: 0,
            targetBytes: 0,
            limitBytes: offlineCacheLimitBytes
        )

        offlineCacheTask = Task { [weak self] in
            await previousTask?.value
            guard !Task.isCancelled, let self, self.offlineCacheGeneration == gen else { return }
            await self.refreshDriveInfoAsync()
            guard !Task.isCancelled, self.offlineCacheGeneration == gen else { return }
            guard !self.isDriveConnected else {
                self.cancelOfflineCaching(nextState: .idle)
                return
            }
            let currentItems = self.latestItems
            let currentAccounts = self.latestAccounts
            let currentMirror = self.config.mirrorDeletions
            let currentLimitBytes = self.offlineCacheLimitBytes
            await self.executeOfflineCaching(
                items: currentItems,
                accounts: currentAccounts,
                selectedPath: selectedPath,
                rootPath: rootPath,
                mirrorDeletions: currentMirror,
                limitBytes: currentLimitBytes,
                generation: gen,
                userInitiated: userInitiated
            )
        }
    }

    func pauseOfflineCaching() {
        cancelOfflineCaching(nextState: .pausedByUser)
    }

    func clearOfflineCache() {
        cancelOfflineCaching(nextState: .idle)
        guard let rootPath = config.backupRootPath else {
            offlineCacheBytes = 0
            offlineCacheItemCount = 0
            offlineCacheQueuedCount = 0
            return
        }
        let destID = BackupPaths.destinationID(for: rootPath)
        Task { [weak self] in
            await OfflineBackupCacheStore.shared.clear(destinationID: destID)
            await MainActor.run {
                guard let self else { return }
                self.offlineCacheBytes = 0
                self.offlineCacheItemCount = 0
                if !self.isDriveConnected && !self.latestItems.isEmpty {
                    self.scanForChanges(force: false, autoStartAfterScan: false)
                }
            }
        }
    }

    func refreshOfflineCacheStats() {
        guard let rootPath = config.backupRootPath else {
            offlineCacheBytes = 0
            offlineCacheItemCount = 0
            return
        }
        let destID = BackupPaths.destinationID(for: rootPath)
        Task { [weak self] in
            let stats = await OfflineBackupCacheStore.shared.stats(destinationID: destID)
            await MainActor.run {
                guard let self else { return }
                self.offlineCacheItemCount = stats.count
                self.offlineCacheBytes = stats.bytes
            }
            await self?.refreshLocalCopyIndex()
        }
    }

    private func cancelOfflineCaching(nextState: OfflineBackupCacheState = .idle) {
        offlineCacheGeneration += 1
        offlineCacheTask?.cancel()
        offlineCacheTask = nil
        offlineCacheProgress = nil
        offlineCacheInFlightProgress.removeAll()
        offlineCacheState = nextState
        let destID = config.backupRootPath.map { BackupPaths.destinationID(for: $0) }
        Task.detached(priority: .utility) {
            await OfflineBackupCacheStore.shared.cleanupPartialFiles(destinationID: destID)
        }
    }

    // MARK: Library & Power Integration

    func libraryDidUpdate(items: [MediaItem], accounts: [Account], isSyncing: Bool) {
        let wasSyncing = libraryIsSyncing
        latestItems = items
        latestAccounts = accounts
        libraryIsSyncing = isSyncing

        guard hasDestination else { return }

        debounceScanTask?.cancel()
        let delayNs: UInt64 = isSyncing ? 2_500_000_000 : 750_000_000
        let triggerImmediateAfterSync = wasSyncing && !isSyncing

        debounceScanTask = Task { [weak self] in
            if !triggerImmediateAfterSync {
                try? await Task.sleep(nanoseconds: delayNs)
            } else {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.scanForChanges(force: false, autoStartAfterScan: true)
        }
    }

    func handlePowerSourceChanged() {
        guard hasDestination else { return }
        let onAC = PowerSourceMonitor.isOnExternalPower()
        if config.onlyWhileCharging && !onAC {
            if state == .backingUp {
                Task {
                    await BackupActivityLog.shared.append(category: "backup", message: "Paused backup — Mac on battery.")
                }
                pauseBackup(reason: .waitingForCharger)
            }
        } else {
            if case .paused(.waitingForCharger) = state, isDriveConnected, !globalPauseActive {
                startOrResumeBackup()
            }
        }
    }

    private func currentNetworkPauseReason() -> BackupPauseReason? {
        let net = NetworkMonitor.shared
        if !net.isConnected { return .waitingForNetwork }
        if config.pauseOnLowDataOrHotspot && net.isMeteredOrConstrained {
            return .waitingForUnmeteredNetwork
        }
        return nil
    }

    private func currentOfflineCacheNetworkBlockReason() -> OfflineCachePauseReason? {
        let net = NetworkMonitor.shared
        if !net.isConnected { return .waitingForNetwork }
        if config.pauseOnLowDataOrHotspot && net.isMeteredOrConstrained {
            return .waitingForUnmeteredNetwork
        }
        return nil
    }

    func handleNetworkStateChanged() {
        guard hasDestination else { return }
        let netPause = currentNetworkPauseReason()
        let cachePause = currentOfflineCacheNetworkBlockReason()

        if let cachePause {
            let hasLocalAccount = latestAccounts.contains { $0.kind == .local }
            if offlineCacheState == .caching && !hasLocalAccount {
                cancelOfflineCaching(nextState: .pausedWaitingForNetwork(cachePause))
                Task {
                    await BackupActivityLog.shared.append(
                        category: "cache",
                        message: "Paused offline cache (\(cachePause.rawValue))."
                    )
                }
            } else if case .pausedWaitingForNetwork(let existing) = offlineCacheState, existing != cachePause {
                offlineCacheState = .pausedWaitingForNetwork(cachePause)
            }
        } else if case .pausedWaitingForNetwork = offlineCacheState {
            offlineCacheState = .idle
            if !globalPauseActive && !isDriveConnected && !libraryIsSyncing && config.offlineCacheLimitMB > 0 {
                startOfflineCaching(userInitiated: false)
            }
        }

        if let netPause {
            let hasLocalAccount = latestAccounts.contains { $0.kind == .local }
            if state == .backingUp && !hasLocalAccount {
                Task {
                    await BackupActivityLog.shared.append(
                        category: "backup",
                        message: "Paused backup (\(netPause.rawValue))."
                    )
                }
                pauseBackup(reason: netPause)
            } else if case .paused(let current) = state,
                      (current == .waitingForNetwork || current == .waitingForUnmeteredNetwork),
                      current != netPause {
                setPausedState(netPause)
            }
        } else if case .paused(let current) = state,
                  current == .waitingForNetwork || current == .waitingForUnmeteredNetwork {
            guard !globalPauseActive else { return }
            if isDriveConnected {
                startOrResumeBackup()
            } else {
                clearPersistedPause()
                scanForChanges(force: false, autoStartAfterScan: true)
            }
        }
    }

    func cleanupBeforeTerminate() {
        refreshDriveInfoSync()
        if state == .backingUp {
            let reason: BackupPauseReason = isDriveConnected ? .user : .driveDisconnected
            config.persistedPauseReason = reason
            saveConfig()
        }
        runTask?.cancel()
        offlineCacheTask?.cancel()
        if let pending = activeManifestSnapshot {
            BackupManifestStore.save(
                pending.manifest,
                backupRootPath: pending.rootPath,
                writeToDrive: isDriveConnected,
                upsertedIDs: pending.upsertedIDs,
                deletedIDs: pending.deletedIDs,
                fullRewrite: pending.fullRewrite
            )
            activeManifestSnapshot = nil
        }
        if let rootPath = config.backupRootPath, isDriveConnected {
            BackupPaths.cleanupPartialFiles(in: URL(fileURLWithPath: rootPath))
        }
        if let rootPath = config.backupRootPath {
            let destID = BackupPaths.destinationID(for: rootPath)
            BackupPaths.cleanupPartialFiles(in: BackupPaths.offlineCacheDir(destinationID: destID))
        }
    }

    private func setPausedState(_ reason: BackupPauseReason) {
        state = .paused(reason)
        if config.persistedPauseReason != reason {
            config.persistedPauseReason = reason
            saveConfig()
        }
    }

    private func clearPersistedPause() {
        if config.persistedPauseReason != nil {
            config.persistedPauseReason = nil
            saveConfig()
        }
    }

    // MARK: Scanning & Running Backups

    func scanForChanges(force: Bool = false, autoStartAfterScan: Bool = false) {
        guard hasDestination,
              config.selectedFolderPath != nil,
              config.backupRootPath != nil else { return }

        if state == .backingUp && !force { return }

        let items = latestItems
        let accounts = latestAccounts
        let mirror = config.mirrorDeletions
        let includeDeletions = !libraryIsSyncing
        let cacheLimitBytes = offlineCacheLimitBytes

        scanTask?.cancel()
        scanGeneration += 1
        let gen = scanGeneration
        let wasPaused = state.isPaused
        let previousState = state

        if state != .backingUp && !wasPaused {
            state = .scanning
        }

        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshDriveInfoAsync()
            guard !Task.isCancelled, self.scanGeneration == gen else { return }
            guard let selectedPath = self.config.selectedFolderPath,
                  let rootPath = self.config.backupRootPath else { return }
            let connected = self.isDriveConnected
            let destID = BackupPaths.destinationID(for: rootPath)

            let result = await Task.detached(priority: .utility) {
                if connected {
                    BackupPaths.cleanupPartialFiles(in: URL(fileURLWithPath: rootPath))
                }
                let plan = BackupPlanner.buildPlan(
                    items: items,
                    accounts: accounts,
                    backupRootPath: rootPath,
                    selectedFolderPath: selectedPath,
                    isConnected: connected,
                    mirrorDeletions: mirror,
                    includeDeletions: includeDeletions
                )
                var pendingCopyByID: [String: MediaItem] = [:]
                for op in plan.operations {
                    if case .copy(let item, _, _, _) = op {
                        pendingCopyByID[item.id] = item
                    }
                }
                let cacheStats = await OfflineBackupCacheStore.shared.reconcileAndPrune(
                    destinationID: destID,
                    validPendingItems: pendingCopyByID,
                    limitBytes: cacheLimitBytes
                )
                let queuedCount: Int
                let skippedOversizedCount: Int
                if cacheLimitBytes > cacheStats.bytes {
                    let remaining = cacheLimitBytes - cacheStats.bytes
                    queuedCount = pendingCopyByID.values.reduce(0) { count, item in
                        guard !cacheStats.cachedIDs.contains(item.id) else { return count }
                        return (item.size <= 0 || item.size <= remaining) ? count + 1 : count
                    }
                } else {
                    queuedCount = 0
                }
                if cacheLimitBytes > 0 {
                    skippedOversizedCount = pendingCopyByID.values.reduce(0) { count, item in
                        guard !cacheStats.cachedIDs.contains(item.id), item.size > cacheLimitBytes else { return count }
                        return count + 1
                    }
                } else {
                    skippedOversizedCount = 0
                }
                return (plan: plan, cacheStats: cacheStats, queuedCount: queuedCount, skippedOversizedCount: skippedOversizedCount)
            }.value

            guard !Task.isCancelled, self.scanGeneration == gen else { return }
            let plan = result.plan
            let cacheStats = result.cacheStats
            let queuedCount = result.queuedCount

            self.diff = plan.summary
            self.backedUpItemCount = plan.manifest.records.count
            self.lastBackupDate = plan.manifest.lastBackupDate
            self.offlineCacheItemCount = cacheStats.count
            self.offlineCacheBytes = cacheStats.bytes
            self.offlineCacheQueuedCount = queuedCount
            self.offlineCacheSkippedOversizedCount = result.skippedOversizedCount
            Task { [weak self] in
                await self?.refreshLocalCopyIndex(using: plan.manifest)
            }

            if self.state == .scanning {
                self.state = .idle
            } else if wasPaused {
                if !connected {
                    self.setPausedState(.driveDisconnected)
                } else if !plan.summary.hasChanges(mirrorDeletions: mirror) {
                    self.progress = nil
                    self.clearPersistedPause()
                    self.state = plan.manifest.lastBackupDate.map { .completed($0) } ?? .idle
                } else {
                    self.state = previousState
                }
            }

            if autoStartAfterScan {
                self.triggerAutoBackupIfEligible()
            }
            if !connected && !self.libraryIsSyncing && cacheLimitBytes > 0 && queuedCount > 0 {
                let alreadyWaitingForNet: Bool
                if case .pausedWaitingForNetwork = self.offlineCacheState,
                   self.currentOfflineCacheNetworkBlockReason() != nil,
                   !self.latestAccounts.contains(where: { $0.kind == .local }) {
                    alreadyWaitingForNet = true
                } else {
                    alreadyWaitingForNet = false
                }
                if !self.globalPauseActive && self.offlineCacheState != .pausedByUser && self.offlineCacheState != .caching && !alreadyWaitingForNet {
                    self.startOfflineCaching(userInitiated: false)
                }
            } else if connected && self.offlineCacheState == .caching {
                self.cancelOfflineCaching(nextState: .idle)
            }
        }
    }

    func startOrResumeBackup() {
        guard hasDestination,
              let selectedPath = config.selectedFolderPath,
              let rootPath = config.backupRootPath else { return }

        refreshDriveInfoSync()
        guard isDriveConnected else {
            setPausedState(.driveDisconnected)
            return
        }
        if config.onlyWhileCharging && !PowerSourceMonitor.isOnExternalPower() {
            setPausedState(.waitingForCharger)
            return
        }
        guard state != .backingUp else { return }

        cancelOfflineCaching(nextState: .idle)
        let previousRun = runTask
        previousRun?.cancel()
        scanTask?.cancel()
        clearPersistedPause()
        state = .backingUp

        let items = latestItems
        let accounts = latestAccounts
        let mirror = config.mirrorDeletions
        let includeDeletions = !libraryIsSyncing

        runTask = Task { [weak self] in
            await previousRun?.value
            guard !Task.isCancelled, let self else { return }
            await self.executeBackup(
                items: items,
                accounts: accounts,
                selectedPath: selectedPath,
                rootPath: rootPath,
                mirrorDeletions: mirror,
                includeDeletions: includeDeletions
            )
        }
    }

    func pauseBackup(reason: BackupPauseReason = .user) {
        guard state == .backingUp || state == .scanning else {
            if state.isPaused && reason == .user {
                setPausedState(.user)
            }
            return
        }
        debounceScanTask?.cancel()
        scanTask?.cancel()
        runTask?.cancel()
        setPausedState(reason)

        if let rootPath = config.backupRootPath, isDriveConnected {
            Task.detached(priority: .utility) {
                BackupPaths.cleanupPartialFiles(in: URL(fileURLWithPath: rootPath))
            }
        }
    }

    func toggleStartPause() {
        if state == .backingUp {
            pauseBackup(reason: .user)
        } else {
            startOrResumeBackup()
        }
    }

    private func triggerAutoBackupIfEligible() {
        guard hasDestination, isDriveConnected, !globalPauseActive else { return }
        if state == .backingUp { return }
        if config.onlyWhileCharging && !PowerSourceMonitor.isOnExternalPower() { return }

        if case .paused(.waitingForNetwork) = state, currentNetworkPauseReason() != nil { return }
        if case .paused(.waitingForUnmeteredNetwork) = state, currentNetworkPauseReason() != nil { return }

        let shouldAuto = config.autoBackupOnChanges
            || (config.autoResumeWhenConnected && state == .paused(.driveDisconnected))
            || state == .paused(.waitingForNetwork)
            || state == .paused(.waitingForUnmeteredNetwork)
        guard shouldAuto else { return }

        if case .paused(.user) = state { return }
        if diff.hasChanges(mirrorDeletions: config.mirrorDeletions) {
            startOrResumeBackup()
        }
    }

    // MARK: Execution Loop

    private func executeBackup(
        items: [MediaItem],
        accounts: [Account],
        selectedPath: String,
        rootPath: String,
        mirrorDeletions: Bool,
        includeDeletions: Bool
    ) async {
        let rootURL = URL(fileURLWithPath: rootPath)
        let destID = BackupPaths.destinationID(for: rootPath)

        let setupResult = await Task.detached(priority: .userInitiated) { () -> Result<BackupExecutionSetup, BackupExecutionSetupError> in
            let fm = FileManager.default
            guard fm.fileExists(atPath: selectedPath) else {
                return .failure(.driveDisconnected)
            }
            do {
                try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
            } catch {
                return .failure(.cannotWrite(error.localizedDescription))
            }
            BackupPaths.cleanupPartialFiles(in: rootURL)
            let plan = BackupPlanner.buildPlan(
                items: items,
                accounts: accounts,
                backupRootPath: rootPath,
                selectedFolderPath: selectedPath,
                isConnected: true,
                mirrorDeletions: mirrorDeletions,
                includeDeletions: includeDeletions
            )
            let preCachedIDs = await OfflineBackupCacheStore.shared.cachedItemIDs(destinationID: destID)

            // Flush moves first, then pre-cached local files to the drive (freeing Mac cache immediately),
            // then any remaining uncached copy operations, and finally deletions.
            var moveOps: [BackupOperation] = []
            var cachedCopyOps: [BackupOperation] = []
            var remoteCopyOps: [BackupOperation] = []
            var deleteOps: [BackupOperation] = []
            for op in plan.operations {
                switch op {
                case .move:
                    moveOps.append(op)
                case .copy(let item, _, _, _):
                    if preCachedIDs.contains(item.id) {
                        cachedCopyOps.append(op)
                    } else {
                        remoteCopyOps.append(op)
                    }
                case .delete:
                    deleteOps.append(op)
                }
            }
            let ops = moveOps + cachedCopyOps + remoteCopyOps + deleteOps
            let totalBytes = ops.reduce(Int64(0)) { $0 + $1.estimatedBytes }
            return .success(BackupExecutionSetup(plan: plan, ops: ops, totalBytes: totalBytes))
        }.value

        guard !Task.isCancelled else { return }

        let plan: BackupPlan
        let ops: [BackupOperation]
        let totalBytes: Int64
        switch setupResult {
        case .success(let setup):
            plan = setup.plan
            ops = setup.ops
            totalBytes = setup.totalBytes
        case .failure(.driveDisconnected):
            await refreshDriveInfoAsync()
            setPausedState(.driveDisconnected)
            return
        case .failure(.cannotWrite(let message)):
            clearPersistedPause()
            state = .failed("Cannot write to backup folder: \(message)")
            return
        }

        diff = plan.summary
        var manifest = plan.manifest
        backedUpItemCount = manifest.records.count
        lastBackupDate = manifest.lastBackupDate

        if ops.isEmpty {
            let emptyStats = await OfflineBackupCacheStore.shared.reconcileAndPrune(
                destinationID: destID,
                validPendingItems: [:],
                limitBytes: offlineCacheLimitBytes
            )
            offlineCacheItemCount = emptyStats.count
            offlineCacheBytes = emptyStats.bytes
            offlineCacheQueuedCount = 0
            offlineCacheSkippedOversizedCount = 0

            let now = Date.now
            manifest.lastBackupDate = manifest.lastBackupDate ?? now
            await persistManifest(manifest, rootPath: rootPath, writeToDrive: true, fullRewrite: false)
            progress = nil
            lastBackupDate = manifest.lastBackupDate
            state = .completed(manifest.lastBackupDate ?? now)
            return
        }

        await BackupActivityLog.shared.append(
            category: "backup",
            message: "Started backup to \(driveInfo?.displayName ?? rootURL.lastPathComponent) (\(ops.count) operations)."
        )

        var runProg = BackupRunProgress(
            completedItems: 0,
            totalItems: ops.count,
            completedBytes: 0,
            totalBytes: totalBytes,
            currentItemName: nil,
            currentItemBytesTransferred: 0,
            currentItemTotalBytes: 0
        )
        progress = runProg

        let accountsByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let verifyChecksums = config.verifyBackupChecksums
        let preCachedIDs = await OfflineBackupCacheStore.shared.cachedItemIDs(destinationID: destID)
        let prestagePool = RemoteBackupPrestagePool()

        var copiedNew = 0
        var updatedExisting = 0
        var movedCount = 0
        var removedCount = 0
        var bytesTransferred: Int64 = 0
        var lastSaveTime = CFAbsoluteTimeGetCurrent()
        var dirtyManifest = false
        var dirtyRecordIDs = Set<String>()
        var deletedRecordIDs = Set<String>()

        for (opIndex, op) in ops.enumerated() {
            if Task.isCancelled {
                await prestagePool.cancelAll()
                break
            }
            let drivePresent = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: selectedPath)
            }.value
            if !drivePresent {
                await prestagePool.cancelAll()
                await persistManifest(
                    manifest,
                    rootPath: rootPath,
                    writeToDrive: false,
                    upsertedIDs: dirtyRecordIDs,
                    deletedIDs: deletedRecordIDs,
                    fullRewrite: false
                )
                await refreshDriveInfoAsync()
                await BackupActivityLog.shared.append(category: "backup", message: "Paused backup — external drive disconnected.")
                setPausedState(.driveDisconnected)
                return
            }
            if config.onlyWhileCharging && !PowerSourceMonitor.isOnExternalPower() {
                await prestagePool.cancelAll()
                await persistManifest(
                    manifest,
                    rootPath: rootPath,
                    writeToDrive: true,
                    upsertedIDs: dirtyRecordIDs,
                    deletedIDs: deletedRecordIDs,
                    fullRewrite: false
                )
                await BackupActivityLog.shared.append(category: "backup", message: "Paused backup — Mac on battery.")
                setPausedState(.waitingForCharger)
                return
            }

            if currentNetworkPauseReason() == nil {
                var lookahead: [(item: MediaItem, account: Account)] = []
                if opIndex + 1 < ops.count {
                    for j in (opIndex + 1)..<ops.count {
                        if lookahead.count >= 2 { break }
                        if case .copy(let nextItem, _, _, _) = ops[j],
                           !preCachedIDs.contains(nextItem.id),
                           let nextAcct = accountsByID[nextItem.accountID],
                           nextAcct.kind != .local {
                            lookahead.append((nextItem, nextAcct))
                        }
                    }
                }
                if !lookahead.isEmpty {
                    await prestagePool.scheduleLookahead(items: lookahead)
                }
            }

            switch op {
            case .move(let item, let fromRel, let toRel, var rec):
                runProg.currentItemName = item.name
                runProg.currentItemBytesTransferred = 0
                runProg.currentItemTotalBytes = 0
                progress = runProg

                let srcURL = rootURL.appendingPathComponent(fromRel)
                let dstURL = rootURL.appendingPathComponent(toRel)
                let movedOK = await Task.detached(priority: .utility) { () -> Bool in
                    let fm = FileManager.default
                    guard fm.fileExists(atPath: srcURL.path) else { return false }
                    do {
                        try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? fm.removeItem(at: dstURL)
                        try fm.moveItem(at: srcURL, to: dstURL)
                        BackupPaths.removeEmptyParentDirectories(startingAt: srcURL, stoppingAt: rootURL)
                        return true
                    } catch {
                        return false
                    }
                }.value

                if movedOK {
                    rec.relativePath = toRel
                    rec.sourceName = item.name
                    rec.sourceFolder = item.folder
                    rec.dateTimestamp = item.date.timeIntervalSince1970
                    rec.backedUpAt = .now
                    manifest.records[item.id] = rec
                    manifest.lastBackupDate = .now
                    dirtyRecordIDs.insert(item.id)
                    deletedRecordIDs.remove(item.id)
                    movedCount += 1
                    runProg.movedItems = movedCount
                    dirtyManifest = true
                } else {
                    runProg.failedCount += 1
                    appendError("\(item.name): Could not move on drive.", to: &runProg.recentErrors)
                }
                runProg.completedItems += 1

            case .delete(let rec):
                runProg.currentItemName = rec.sourceName
                runProg.currentItemBytesTransferred = 0
                runProg.currentItemTotalBytes = 0
                progress = runProg

                let targetURL = rootURL.appendingPathComponent(rec.relativePath)
                await Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: targetURL)
                    BackupPaths.removeEmptyParentDirectories(startingAt: targetURL, stoppingAt: rootURL)
                }.value
                manifest.records.removeValue(forKey: rec.itemID)
                manifest.lastBackupDate = .now
                deletedRecordIDs.insert(rec.itemID)
                dirtyRecordIDs.remove(rec.itemID)
                removedCount += 1
                runProg.removedItems = removedCount
                dirtyManifest = true
                runProg.completedItems += 1

            case .copy(let item, let targetRel, let replacingRel, let kind):
                runProg.currentItemName = item.name
                runProg.currentItemBytesTransferred = 0
                runProg.currentItemTotalBytes = max(0, item.size)
                progress = runProg

                guard let account = accountsByID[item.accountID] else {
                    runProg.failedCount += 1
                    appendError("\(item.name): Source disconnected.", to: &runProg.recentErrors)
                    runProg.completedItems += 1
                    runProg.completedBytes += max(0, item.size)
                    progress = runProg
                    continue
                }

                let itemID = item.id
                let cachedFileURL = await OfflineBackupCacheStore.shared.cachedFileURLIfValid(
                    for: item,
                    destinationID: destID
                )

                if cachedFileURL == nil && account.kind != .local, let netPause = currentNetworkPauseReason() {
                    await prestagePool.cancelAll()
                    await persistManifest(
                        manifest,
                        rootPath: rootPath,
                        writeToDrive: true,
                        upsertedIDs: dirtyRecordIDs,
                        deletedIDs: deletedRecordIDs,
                        fullRewrite: false
                    )
                    await BackupActivityLog.shared.append(
                        category: "backup",
                        message: "Paused backup (\(netPause.rawValue)) before downloading \(item.name)."
                    )
                    setPausedState(netPause)
                    return
                }

                let dstURL = rootURL.appendingPathComponent(targetRel)
                let oldURL = replacingRel.map { rootURL.appendingPathComponent($0) }
                let prestagedURL = (cachedFileURL == nil && account.kind != .local)
                    ? await prestagePool.consumeIfReady(for: itemID)
                    : nil
                defer {
                    if let prestagedURL {
                        try? FileManager.default.removeItem(at: prestagedURL)
                    }
                }

                do {
                    let onTransferProgress: @Sendable (Int64, Int64) -> Void = { [weak self] transferred, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.state == .backingUp, var current = self.progress else { return }
                            current.currentItemBytesTransferred = transferred
                            if total > 0 { current.currentItemTotalBytes = total }
                            self.progress = current
                        }
                    }
                    let transferResult = try await Task.detached(priority: .utility) {
                        try await BackupTransfer.copyItem(
                            item,
                            account: account,
                            to: dstURL,
                            driveSelectedPath: selectedPath,
                            cachedFileURL: cachedFileURL,
                            prestagedURL: prestagedURL,
                            verifyChecksums: verifyChecksums,
                            onProgress: onTransferProgress
                        )
                    }.value

                    let updatedCacheStats = await OfflineBackupCacheStore.shared.removeCachedItem(
                        itemID: itemID,
                        destinationID: destID
                    )
                    offlineCacheItemCount = updatedCacheStats.count
                    offlineCacheBytes = updatedCacheStats.bytes

                    if let oldURL, oldURL.standardizedFileURL != dstURL.standardizedFileURL {
                        await Task.detached(priority: .utility) {
                            try? FileManager.default.removeItem(at: oldURL)
                            BackupPaths.removeEmptyParentDirectories(startingAt: oldURL, stoppingAt: rootURL)
                        }.value
                    }

                    manifest.records[itemID] = BackupRecord(
                        itemID: itemID,
                        accountID: item.accountID,
                        relativePath: targetRel,
                        sourceName: item.name,
                        sourceFolder: item.folder,
                        size: item.size,
                        versionTag: item.versionTag,
                        dateTimestamp: item.date.timeIntervalSince1970,
                        backedUpAt: .now,
                        sha256: transferResult.sha256
                    )
                    manifest.lastBackupDate = .now
                    dirtyRecordIDs.insert(itemID)
                    deletedRecordIDs.remove(itemID)
                    dirtyManifest = true

                    switch kind {
                    case .added, .missingOnDrive: copiedNew += 1
                    case .updated: updatedExisting += 1
                    }
                    let actualSize = await Task.detached(priority: .utility) {
                        (try? dstURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? item.size
                    }.value
                    bytesTransferred += max(0, actualSize)
                    runProg.completedBytes += max(0, item.size)
                } catch is CancellationError {
                    await prestagePool.cancelAll()
                    if dirtyManifest {
                        let driveOK = await Task.detached(priority: .utility) {
                            FileManager.default.fileExists(atPath: selectedPath)
                        }.value
                        await persistManifest(
                            manifest,
                            rootPath: rootPath,
                            writeToDrive: driveOK,
                            upsertedIDs: dirtyRecordIDs,
                            deletedIDs: deletedRecordIDs,
                            fullRewrite: false
                        )
                    }
                    backedUpItemCount = manifest.records.count
                    lastBackupDate = manifest.lastBackupDate
                    return
                } catch BackupTransferError.driveDisconnected {
                    await prestagePool.cancelAll()
                    if dirtyManifest {
                        await persistManifest(
                            manifest,
                            rootPath: rootPath,
                            writeToDrive: false,
                            upsertedIDs: dirtyRecordIDs,
                            deletedIDs: deletedRecordIDs,
                            fullRewrite: false
                        )
                    }
                    await refreshDriveInfoAsync()
                    backedUpItemCount = manifest.records.count
                    lastBackupDate = manifest.lastBackupDate
                    await BackupActivityLog.shared.append(category: "backup", message: "Paused backup — external drive disconnected.")
                    setPausedState(.driveDisconnected)
                    return
                } catch {
                    await refreshDriveInfoAsync()
                    if !isDriveConnected {
                        await prestagePool.cancelAll()
                        if dirtyManifest {
                            await persistManifest(
                                manifest,
                                rootPath: rootPath,
                                writeToDrive: false,
                                upsertedIDs: dirtyRecordIDs,
                                deletedIDs: deletedRecordIDs,
                                fullRewrite: false
                            )
                        }
                        backedUpItemCount = manifest.records.count
                        lastBackupDate = manifest.lastBackupDate
                        await BackupActivityLog.shared.append(category: "backup", message: "Paused backup — external drive disconnected.")
                        setPausedState(.driveDisconnected)
                        return
                    }
                    if account.kind != .local, let netPause = currentNetworkPauseReason() {
                        await prestagePool.cancelAll()
                        if dirtyManifest {
                            await persistManifest(
                                manifest,
                                rootPath: rootPath,
                                writeToDrive: true,
                                upsertedIDs: dirtyRecordIDs,
                                deletedIDs: deletedRecordIDs,
                                fullRewrite: false
                            )
                        }
                        backedUpItemCount = manifest.records.count
                        lastBackupDate = manifest.lastBackupDate
                        await BackupActivityLog.shared.append(
                            category: "backup",
                            message: "Paused backup (\(netPause.rawValue)) after network interruption on \(item.name)."
                        )
                        setPausedState(netPause)
                        return
                    }
                    runProg.failedCount += 1
                    let msg = "\(item.name): \(error.localizedDescription)"
                    appendError(msg, to: &runProg.recentErrors)
                    await BackupActivityLog.shared.append(category: "error", message: "Backup failed: \(msg)")
                    runProg.completedBytes += max(0, item.size)
                }
                runProg.completedItems += 1
            }

            runProg.currentItemBytesTransferred = 0
            runProg.currentItemTotalBytes = 0
            progress = runProg
            backedUpItemCount = manifest.records.count
            lastBackupDate = manifest.lastBackupDate
            activeManifestSnapshot = (manifest, rootPath, dirtyRecordIDs, deletedRecordIDs, false)

            let now = CFAbsoluteTimeGetCurrent()
            if dirtyManifest && (now - lastSaveTime >= 2.0) {
                lastSaveTime = now
                dirtyManifest = false
                let snapshot = manifest
                let upserts = dirtyRecordIDs
                let deletes = deletedRecordIDs
                dirtyRecordIDs.removeAll()
                deletedRecordIDs.removeAll()
                let driveOK = await Task.detached(priority: .utility) {
                    FileManager.default.fileExists(atPath: selectedPath)
                }.value
                await persistManifest(
                    snapshot,
                    rootPath: rootPath,
                    writeToDrive: driveOK,
                    upsertedIDs: upserts,
                    deletedIDs: deletes,
                    fullRewrite: false
                )
                activeManifestSnapshot = (snapshot, rootPath, [], [], false)
            }
        }

        await prestagePool.cancelAll()

        if dirtyManifest || runProg.completedItems > 0 {
            let driveOK = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: selectedPath)
            }.value
            await persistManifest(
                manifest,
                rootPath: rootPath,
                writeToDrive: driveOK,
                upsertedIDs: dirtyRecordIDs,
                deletedIDs: deletedRecordIDs,
                fullRewrite: false
            )
        }
        activeManifestSnapshot = nil

        if Task.isCancelled {
            return
        }

        let finishedAt = Date.now
        lastRunSummary = BackupRunSummary(
            finishedAt: finishedAt,
            copiedItems: copiedNew,
            updatedItems: updatedExisting,
            movedItems: movedCount,
            removedItems: removedCount,
            bytesTransferred: bytesTransferred,
            failedCount: runProg.failedCount,
            errors: runProg.recentErrors
        )
        progress = nil
        backedUpItemCount = manifest.records.count
        lastBackupDate = manifest.lastBackupDate
        await refreshDriveInfoAsync()
        await refreshLocalCopyIndex(using: manifest)
        clearPersistedPause()

        let bytesStr = ByteCountFormatter.string(fromByteCount: bytesTransferred, countStyle: .file)
        await BackupActivityLog.shared.append(
            category: "backup",
            message: "Completed backup (\(bytesStr)): \(copiedNew) copied, \(updatedExisting) updated, \(movedCount) moved, \(removedCount) removed, \(runProg.failedCount) failed."
        )

        if runProg.failedCount > 0 && copiedNew == 0 && updatedExisting == 0 && movedCount == 0 && removedCount == 0 {
            state = .failed(runProg.recentErrors.first ?? "Backup failed.")
        } else {
            state = .completed(finishedAt)
        }

        scanForChanges(force: false, autoStartAfterScan: false)
    }

    private func executeOfflineCaching(
        items: [MediaItem],
        accounts: [Account],
        selectedPath: String,
        rootPath: String,
        mirrorDeletions: Bool,
        limitBytes: Int64,
        generation: Int,
        userInitiated: Bool
    ) async {
        let destID = BackupPaths.destinationID(for: rootPath)
        let accountsByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let diskReserve: Int64 = 1_000_000_000
        let initialNetBlock = currentOfflineCacheNetworkBlockReason()

        let setup = await Task.detached(priority: .utility) { () -> OfflineCacheSetupPlan in
            if limitBytes <= 0 || FileManager.default.fileExists(atPath: selectedPath) {
                return OfflineCacheSetupPlan(
                    initialCount: 0,
                    initialBytes: 0,
                    pendingItems: [],
                    pendingByID: [:],
                    queue: [],
                    skippedOversizedCount: 0,
                    blockedNetworkReason: nil,
                    hadRemoteBlocked: false,
                    insufficientMacSpace: false,
                    isDriveConnected: FileManager.default.fileExists(atPath: selectedPath)
                )
            }

            await OfflineBackupCacheStore.shared.cleanupPartialFiles(destinationID: destID)

            let plan = BackupPlanner.buildPlan(
                items: items,
                accounts: accounts,
                backupRootPath: rootPath,
                selectedFolderPath: selectedPath,
                isConnected: false,
                mirrorDeletions: mirrorDeletions,
                includeDeletions: false
            )

            var pendingCopyItems: [MediaItem] = []
            var pendingByID: [String: MediaItem] = [:]
            pendingCopyItems.reserveCapacity(plan.operations.count)
            pendingByID.reserveCapacity(plan.operations.count)
            for op in plan.operations {
                if case .copy(let item, _, _, _) = op {
                    pendingCopyItems.append(item)
                    pendingByID[item.id] = item
                }
            }

            let macAvail = (try? AppPaths.support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage) ?? Int64.max
            let usableMaxBytes = macAvail == Int64.max ? limitBytes : min(limitBytes, max(0, macAvail - diskReserve))

            let oversizedCount = pendingCopyItems.reduce(0) { count, item in
                (limitBytes > 0 && item.size > limitBytes) ? count + 1 : count
            }

            if usableMaxBytes <= 0 && macAvail != Int64.max {
                let cleared = await OfflineBackupCacheStore.shared.reconcileAndPrune(
                    destinationID: destID,
                    validPendingItems: pendingByID,
                    limitBytes: limitBytes
                )
                return OfflineCacheSetupPlan(
                    initialCount: cleared.count,
                    initialBytes: cleared.bytes,
                    pendingItems: pendingCopyItems,
                    pendingByID: pendingByID,
                    queue: [],
                    skippedOversizedCount: oversizedCount,
                    blockedNetworkReason: nil,
                    hadRemoteBlocked: false,
                    insufficientMacSpace: true,
                    isDriveConnected: false
                )
            }

            let initialStats = await OfflineBackupCacheStore.shared.reconcileAndPrune(
                destinationID: destID,
                validPendingItems: pendingByID,
                limitBytes: usableMaxBytes
            )

            // Prioritize remote cloud accounts over local folders purely in-memory (no FileProvider XPC calls).
            let uncachedCandidates = pendingCopyItems
                .filter { !initialStats.cachedIDs.contains($0.id) && accountsByID[$0.accountID] != nil }
                .sorted { lhs, rhs in
                    let lRemote = accountsByID[lhs.accountID]?.kind != .local
                    let rRemote = accountsByID[rhs.accountID]?.kind != .local
                    if lRemote != rRemote { return lRemote && !rRemote }
                    if lhs.date != rhs.date { return lhs.date > rhs.date }
                    return lhs.id < rhs.id
                }

            var remainingBudget = max(0, usableMaxBytes - initialStats.bytes)
            var queue: [MediaItem] = []
            var hadRemoteBlocked = false
            for item in uncachedCandidates {
                if item.size > 0 && item.size > remainingBudget { continue }
                let isRemote = accountsByID[item.accountID]?.kind != .local
                if isRemote && initialNetBlock != nil {
                    hadRemoteBlocked = true
                    continue
                }
                queue.append(item)
                if item.size > 0 {
                    remainingBudget -= item.size
                }
                if remainingBudget <= 0 { break }
            }

            return OfflineCacheSetupPlan(
                initialCount: initialStats.count,
                initialBytes: initialStats.bytes,
                pendingItems: pendingCopyItems,
                pendingByID: pendingByID,
                queue: queue,
                skippedOversizedCount: oversizedCount,
                blockedNetworkReason: initialNetBlock,
                hadRemoteBlocked: hadRemoteBlocked,
                insufficientMacSpace: false,
                isDriveConnected: false
            )
        }.value

        guard !Task.isCancelled, offlineCacheGeneration == generation else { return }

        if setup.isDriveConnected {
            await refreshDriveInfoAsync()
            if offlineCacheGeneration == generation {
                offlineCacheProgress = nil
                offlineCacheState = .idle
            }
            return
        }

        offlineCacheItemCount = setup.initialCount
        offlineCacheBytes = setup.initialBytes
        offlineCacheSkippedOversizedCount = setup.skippedOversizedCount

        if setup.insufficientMacSpace {
            offlineCacheProgress = nil
            offlineCacheState = .failed("Not enough free Mac storage to stage offline backup cache.")
            await BackupActivityLog.shared.append(category: "cache", message: "Offline cache stopped — insufficient Mac free storage.")
            return
        }

        let queue = setup.queue
        let pendingByID = setup.pendingByID
        let pendingCopyItems = setup.pendingItems

        offlineCacheQueuedCount = queue.count
        guard !queue.isEmpty else {
            offlineCacheProgress = nil
            if setup.hadRemoteBlocked, let reason = setup.blockedNetworkReason {
                offlineCacheState = .pausedWaitingForNetwork(reason)
            } else {
                offlineCacheState = .idle
            }
            return
        }

        await BackupActivityLog.shared.append(
            category: "cache",
            message: "Started offline pre-cache (\(queue.count) queued item(s))."
        )

        let targetBytes = queue.reduce(Int64(0)) { $0 + max(0, $1.size) }
        offlineCacheInFlightProgress.removeAll()
        offlineCacheProgress = OfflineBackupCacheProgress(
            completedItems: 0,
            totalItems: queue.count,
            cachedBytes: 0,
            targetBytes: targetBytes,
            limitBytes: limitBytes,
            currentItemName: nil,
            currentItemBytesTransferred: 0,
            currentItemTotalBytes: 0
        )

        var hadSuccess = false
        var lastError: String?
        var runtimeNetBlock: OfflineCachePauseReason? = setup.hadRemoteBlocked ? setup.blockedNetworkReason : nil
        var abortedDriveConnected = false
        var abortedInsufficientSpace = false
        var inFlightReservedBytes: Int64 = 0
        let maxConcurrency = 3

        func handleWorkerResult(_ result: OfflineCacheWorkerResult) async {
            inFlightReservedBytes = max(0, inFlightReservedBytes - result.reservedBytes)
            offlineCacheInFlightProgress.removeValue(forKey: result.itemID)
            switch result.outcome {
            case .success(let count, let bytes):
                offlineCacheItemCount = count
                offlineCacheBytes = bytes
                hadSuccess = true
                if var prog = offlineCacheProgress {
                    prog.cachedBytes += result.reservedBytes
                    prog.completedItems += 1
                    offlineCacheProgress = prog
                }
            case .cancelled:
                break
            case .failed(let message, let isNetworkError):
                lastError = message
                if isNetworkError, let reason = currentOfflineCacheNetworkBlockReason() {
                    runtimeNetBlock = reason
                } else {
                    await BackupActivityLog.shared.append(category: "error", message: "Offline cache error (\(result.itemName)): \(message)")
                }
                if var prog = offlineCacheProgress {
                    prog.completedItems += 1
                    offlineCacheProgress = prog
                }
            }
            if let prog = offlineCacheProgress {
                offlineCacheQueuedCount = max(0, queue.count - prog.completedItems)
            }
            applyOfflineCacheInFlightProgress(generation: generation)
        }

        await withTaskGroup(of: OfflineCacheWorkerResult.self) { group in
            var activeTasks = 0

            for item in queue {
                if Task.isCancelled || offlineCacheGeneration != generation {
                    group.cancelAll()
                    return
                }

                while activeTasks >= maxConcurrency {
                    guard let done = await group.next() else { break }
                    activeTasks -= 1
                    await handleWorkerResult(done)
                    if offlineCacheBytes >= limitBytes { break }
                }

                if Task.isCancelled || offlineCacheGeneration != generation {
                    group.cancelAll()
                    return
                }

                let preflight = await Task.detached(priority: .utility) { () -> (driveConnected: Bool, curAvail: Int64) in
                    let connected = FileManager.default.fileExists(atPath: selectedPath)
                    let avail = (try? AppPaths.support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                        .volumeAvailableCapacityForImportantUsage) ?? Int64.max
                    return (connected, avail)
                }.value

                guard !Task.isCancelled, offlineCacheGeneration == generation else {
                    group.cancelAll()
                    return
                }

                if preflight.driveConnected {
                    abortedDriveConnected = true
                    group.cancelAll()
                    break
                }
                guard let account = accountsByID[item.accountID] else {
                    if var prog = offlineCacheProgress {
                        prog.completedItems += 1
                        offlineCacheProgress = prog
                        offlineCacheQueuedCount = max(0, queue.count - prog.completedItems)
                    }
                    continue
                }

                if account.kind != .local, let netBlock = currentOfflineCacheNetworkBlockReason() {
                    runtimeNetBlock = netBlock
                    if var prog = offlineCacheProgress {
                        prog.completedItems += 1
                        offlineCacheProgress = prog
                        offlineCacheQueuedCount = max(0, queue.count - prog.completedItems)
                    }
                    continue
                }

                let itemSize = max(0, item.size)
                if preflight.curAvail != Int64.max && preflight.curAvail - inFlightReservedBytes - itemSize < diskReserve {
                    lastError = "Stopped offline caching to preserve free Mac storage."
                    abortedInsufficientSpace = true
                    break
                }
                if itemSize > 0 && (offlineCacheBytes + inFlightReservedBytes + itemSize) > limitBytes {
                    continue
                }

                inFlightReservedBytes += itemSize
                offlineCacheInFlightProgress[item.id] = (0, itemSize, item.name)
                applyOfflineCacheInFlightProgress(generation: generation)

                let partURL = await OfflineBackupCacheStore.shared.stagingPartURL(for: item, destinationID: destID)
                let itemID = item.id
                let itemName = item.name
                let onCacheProgress: @Sendable (Int64, Int64) -> Void = { [weak self] transferred, total in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.offlineCacheGeneration == generation,
                              self.offlineCacheState == .caching else { return }
                        let effectiveTotal = total > 0 ? total : itemSize
                        self.offlineCacheInFlightProgress[itemID] = (transferred, effectiveTotal, itemName)
                        self.applyOfflineCacheInFlightProgress(generation: generation)
                    }
                }

                activeTasks += 1
                group.addTask(priority: .utility) {
                    do {
                        try await BackupTransfer.stageItemToLocalFile(
                            item,
                            account: account,
                            to: partURL,
                            onProgress: onCacheProgress
                        )
                        let updatedStats = await OfflineBackupCacheStore.shared.commitStagedFile(
                            from: partURL,
                            for: item,
                            destinationID: destID
                        )
                        return OfflineCacheWorkerResult(
                            itemID: itemID,
                            itemName: itemName,
                            reservedBytes: itemSize,
                            partURL: partURL,
                            outcome: .success(count: updatedStats.count, bytes: updatedStats.bytes)
                        )
                    } catch is CancellationError {
                        try? FileManager.default.removeItem(at: partURL)
                        return OfflineCacheWorkerResult(
                            itemID: itemID,
                            itemName: itemName,
                            reservedBytes: itemSize,
                            partURL: partURL,
                            outcome: .cancelled
                        )
                    } catch {
                        try? FileManager.default.removeItem(at: partURL)
                        let isNet = (error as? URLError) != nil
                        return OfflineCacheWorkerResult(
                            itemID: itemID,
                            itemName: itemName,
                            reservedBytes: itemSize,
                            partURL: partURL,
                            outcome: .failed(message: error.localizedDescription, isNetworkError: isNet)
                        )
                    }
                }
            }

            while let done = await group.next() {
                await handleWorkerResult(done)
            }
        }

        guard !Task.isCancelled, offlineCacheGeneration == generation else { return }

        if abortedDriveConnected {
            await refreshDriveInfoAsync()
            if offlineCacheGeneration == generation {
                offlineCacheProgress = nil
                offlineCacheState = .idle
            }
            return
        }

        if offlineCacheBytes > limitBytes {
            let trimmed = await OfflineBackupCacheStore.shared.reconcileAndPrune(
                destinationID: destID,
                validPendingItems: pendingByID,
                limitBytes: limitBytes
            )
            offlineCacheItemCount = trimmed.count
            offlineCacheBytes = trimmed.bytes
        }

        guard !Task.isCancelled, offlineCacheGeneration == generation else { return }
        offlineCacheProgress = nil
        if let runtimeNetBlock {
            offlineCacheState = .pausedWaitingForNetwork(runtimeNetBlock)
        } else if (abortedInsufficientSpace || (!hadSuccess && userInitiated)), let lastError {
            offlineCacheState = .failed(lastError)
        } else {
            offlineCacheState = .idle
        }

        let finalSummary = await Task.detached(priority: .utility) { () -> (count: Int, bytes: Int64, queued: Int, oversized: Int) in
            let finalStats = await OfflineBackupCacheStore.shared.stats(destinationID: destID)
            let queued: Int
            if limitBytes > finalStats.bytes {
                let remaining = limitBytes - finalStats.bytes
                queued = pendingCopyItems.reduce(0) { count, item in
                    guard !finalStats.cachedIDs.contains(item.id) else { return count }
                    return (item.size <= 0 || item.size <= remaining) ? count + 1 : count
                }
            } else {
                queued = 0
            }
            let oversized = pendingCopyItems.reduce(0) { count, item in
                guard !finalStats.cachedIDs.contains(item.id), limitBytes > 0, item.size > limitBytes else { return count }
                return count + 1
            }
            return (finalStats.count, finalStats.bytes, queued, oversized)
        }.value

        if offlineCacheGeneration == generation {
            offlineCacheItemCount = finalSummary.count
            offlineCacheBytes = finalSummary.bytes
            offlineCacheQueuedCount = finalSummary.queued
            offlineCacheSkippedOversizedCount = finalSummary.oversized
        }
        offlineCacheInFlightProgress.removeAll()

        let cachedStr = ByteCountFormatter.string(fromByteCount: finalSummary.bytes, countStyle: .file)
        await BackupActivityLog.shared.append(
            category: "cache",
            message: "Offline cache finished (\(finalSummary.count) items, \(cachedStr) staged)."
        )
    }

    private func applyOfflineCacheInFlightProgress(generation: Int) {
        guard offlineCacheGeneration == generation,
              offlineCacheState == .caching,
              var current = offlineCacheProgress else { return }
        let values = offlineCacheInFlightProgress.values
        current.currentItemBytesTransferred = values.reduce(Int64(0)) { $0 + $1.transferred }
        current.currentItemTotalBytes = values.reduce(Int64(0)) { $0 + $1.total }
        if let first = values.first {
            current.currentItemName = values.count > 1
                ? "\(first.name) (+\(values.count - 1) more)"
                : first.name
        } else {
            current.currentItemName = nil
        }
        offlineCacheProgress = current
    }

    func verifyDriveFiles() async {
        guard hasDestination,
              isDriveConnected,
              !state.isBusy,
              !isVerifyingDrive,
              let rootPath = config.backupRootPath,
              let selectedPath = config.selectedFolderPath else { return }

        isVerifyingDrive = true
        defer { isVerifyingDrive = false }

        await BackupActivityLog.shared.append(category: "verify", message: "Started drive integrity verification.")

        let summary = await Task.detached(priority: .utility) { () -> BackupVerificationSummary in
            var manifest = BackupManifestStore.load(backupRootPath: rootPath, isConnected: true)
            let rootURL = URL(fileURLWithPath: rootPath)
            let fm = FileManager.default

            var checked = 0
            var verifiedHashes = 0
            var backfilled = 0
            var missing = 0
            var mismatched = 0
            var details: [String] = []
            var backfilledIDs = Set<String>()

            for (itemID, var rec) in manifest.records.sorted(by: { $0.value.relativePath < $1.value.relativePath }) {
                if !fm.fileExists(atPath: selectedPath) {
                    details.append("Drive disconnected before verification completed.")
                    break
                }
                checked += 1
                let fileURL = rootURL.appendingPathComponent(rec.relativePath)
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                let sizeOnDisk = Int64(vals?.fileSize ?? -1)
                if vals?.isRegularFile != true || (rec.size > 0 && sizeOnDisk != rec.size) {
                    missing += 1
                    if details.count < 25 {
                        details.append("Missing or size mismatch: \(rec.relativePath)")
                    }
                    continue
                }
                do {
                    let digest = try BackupTransfer.sha256File(at: fileURL, driveSelectedPath: selectedPath)
                    if let expected = rec.sha256 {
                        if digest == expected {
                            verifiedHashes += 1
                        } else {
                            mismatched += 1
                            if details.count < 25 {
                                details.append("Checksum mismatch: \(rec.relativePath)")
                            }
                        }
                    } else {
                        rec.sha256 = digest
                        manifest.records[itemID] = rec
                        backfilledIDs.insert(itemID)
                        backfilled += 1
                    }
                } catch {
                    mismatched += 1
                    if details.count < 25 {
                        details.append("\(rec.relativePath): \(error.localizedDescription)")
                    }
                }
            }

            if !backfilledIDs.isEmpty && fm.fileExists(atPath: selectedPath) {
                BackupManifestStore.save(
                    manifest,
                    backupRootPath: rootPath,
                    writeToDrive: true,
                    upsertedIDs: backfilledIDs,
                    fullRewrite: false
                )
            }

            return BackupVerificationSummary(
                finishedAt: .now,
                checkedFiles: checked,
                verifiedHashes: verifiedHashes,
                unhashedBackfilled: backfilled,
                missingFiles: missing,
                mismatchedFiles: mismatched,
                details: details
            )
        }.value

        lastVerificationSummary = summary
        await BackupActivityLog.shared.append(
            category: "verify",
            message: "Verification complete: \(summary.checkedFiles) checked, \(summary.verifiedHashes) verified, \(summary.unhashedBackfilled) hashed, \(summary.missingFiles) missing, \(summary.mismatchedFiles) mismatched."
        )
    }

    private func persistManifest(
        _ manifest: BackupManifest,
        rootPath: String,
        writeToDrive: Bool,
        upsertedIDs: Set<String> = [],
        deletedIDs: Set<String> = [],
        fullRewrite: Bool = true
    ) async {
        await Task.detached(priority: .utility) {
            BackupManifestStore.save(
                manifest,
                backupRootPath: rootPath,
                writeToDrive: writeToDrive,
                upsertedIDs: upsertedIDs,
                deletedIDs: deletedIDs,
                fullRewrite: fullRewrite
            )
        }.value
    }

    private func appendError(_ msg: String, to list: inout [String]) {
        if list.count < 25 { list.append(msg) }
    }

    // MARK: Persistence & Drive Detection

    private func loadConfig() {
        guard let data = try? Data(contentsOf: BackupPaths.configURL),
              let decoded = try? JSONDecoder().decode(BackupConfig.self, from: data) else {
            return
        }
        config = decoded
        if let paused = decoded.persistedPauseReason, decoded.selectedFolderPath != nil {
            state = .paused(paused)
        }
        if let rootPath = decoded.backupRootPath {
            let manifest = BackupManifestStore.load(backupRootPath: rootPath, isConnected: false)
            backedUpItemCount = manifest.records.count
            lastBackupDate = manifest.lastBackupDate
        }
    }

    private func saveConfig() {
        guard let data = try? JSONEncoder().encode(config) else { return }
        try? data.write(to: BackupPaths.configURL, options: .atomic)
    }

    func refreshDriveInfoSync() {
        applyDriveInfoResolution(Self.computeDriveInfo(config: config))
    }

    func refreshDriveInfoAsync() async {
        let snapshot = config
        let resolution = await Task.detached(priority: .utility) {
            Self.computeDriveInfo(config: snapshot)
        }.value
        applyDriveInfoResolution(resolution)
    }

    private func applyDriveInfoResolution(_ resolution: DriveInfoResolution) {
        var configChanged = false
        if let selected = resolution.updatedSelectedPath, config.selectedFolderPath != selected {
            config.selectedFolderPath = selected
            configChanged = true
        }
        if let root = resolution.updatedRootPath, config.backupRootPath != root {
            config.backupRootPath = root
            configChanged = true
        }
        if let bookmark = resolution.updatedBookmarkData {
            config.bookmarkData = bookmark
            configChanged = true
        }
        if configChanged {
            saveConfig()
        }
        if driveInfo != resolution.info {
            driveInfo = resolution.info
        }
    }

    nonisolated private static func computeDriveInfo(config: BackupConfig) -> DriveInfoResolution {
        guard let rawSelected = config.selectedFolderPath,
              let rawRoot = config.backupRootPath else {
            return DriveInfoResolution(info: nil, updatedSelectedPath: nil, updatedRootPath: nil, updatedBookmarkData: nil)
        }

        let fm = FileManager.default
        var selectedPath = rawSelected
        var rootPath = rawRoot
        var updatedSelected: String?
        var updatedRoot: String?
        var updatedBookmark: Data?
        var isConnected = false

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: selectedPath, isDirectory: &isDir), isDir.boolValue {
            isConnected = true
        } else if let bookmark = config.bookmarkData {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                let resolvedStd = resolved.standardizedFileURL.path
                var resolvedIsDir: ObjCBool = false
                if fm.fileExists(atPath: resolvedStd, isDirectory: &resolvedIsDir), resolvedIsDir.boolValue {
                    selectedPath = resolvedStd
                    rootPath = BackupPaths.resolveBackupRoot(forSelectedFolder: resolved).path
                    isConnected = true
                    if stale || config.selectedFolderPath != selectedPath {
                        updatedSelected = selectedPath
                        updatedRoot = rootPath
                        updatedBookmark = try? resolved.bookmarkData(
                            options: [],
                            includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey],
                            relativeTo: nil
                        )
                    }
                }
            }
        }

        let selectedURL = URL(fileURLWithPath: selectedPath)
        var volumeName: String? = config.volumeName
        var volumeUUID: String? = config.volumeUUID
        var isExternal = selectedPath.hasPrefix("/Volumes/")
        var availableBytes: Int64?
        var totalBytes: Int64?
        var isWritable = false

        if isConnected {
            let keys: Set<URLResourceKey> = [
                .volumeNameKey,
                .volumeUUIDStringKey,
                .volumeIsInternalKey,
                .volumeIsRemovableKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
                .volumeTotalCapacityKey
            ]
            let vals = try? selectedURL.resourceValues(forKeys: keys)

            if let savedUUID = config.volumeUUID,
               let currentUUID = vals?.volumeUUIDString,
               !savedUUID.isEmpty,
               savedUUID != currentUUID {
                isConnected = false
            } else {
                volumeName = vals?.volumeName ?? volumeName
                volumeUUID = vals?.volumeUUIDString ?? volumeUUID
                if let internalVol = vals?.volumeIsInternal {
                    isExternal = !internalVol || (vals?.volumeIsRemovable == true)
                }
                availableBytes = vals?.volumeAvailableCapacityForImportantUsage
                    ?? vals?.volumeAvailableCapacity.map(Int64.init)
                totalBytes = vals?.volumeTotalCapacity.map(Int64.init)
                isWritable = fm.isWritableFile(atPath: selectedPath)
            }
        }

        let display = volumeName ?? selectedURL.lastPathComponent
        let info = BackupDriveInfo(
            selectedPath: selectedPath,
            backupRootPath: rootPath,
            displayName: display,
            volumeName: volumeName,
            volumeUUID: volumeUUID,
            isConnected: isConnected,
            isExternal: isExternal,
            isWritable: isWritable,
            availableBytes: availableBytes,
            totalBytes: totalBytes
        )
        return DriveInfoResolution(
            info: info,
            updatedSelectedPath: updatedSelected,
            updatedRootPath: updatedRoot,
            updatedBookmarkData: updatedBookmark
        )
    }

    private func installVolumeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let mountNames: [NSNotification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification
        ]
        for name in mountNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.handleVolumesChanged()
                }
            }
            mountObservers.append(token)
        }
    }

    private func handleVolumesChanged() async {
        guard hasDestination else { return }
        let wasConnected = isDriveConnected
        await refreshDriveInfoAsync()
        guard hasDestination else { return }
        let nowConnected = isDriveConnected

        if wasConnected && !nowConnected {
            LocalCopyIndex.shared.clearBackupDrive()
            if state == .backingUp {
                let previousRun = runTask
                pauseBackup(reason: .driveDisconnected)
                await previousRun?.value
                if !isDriveConnected {
                    scanForChanges(force: false, autoStartAfterScan: false)
                }
            } else {
                scanForChanges(force: false, autoStartAfterScan: false)
            }
        } else if !wasConnected && nowConnected {
            cancelOfflineCaching(nextState: .idle)
            scanForChanges(force: false, autoStartAfterScan: true)
        } else if nowConnected {
            scanForChanges(force: false, autoStartAfterScan: false)
        }
    }
}
