import AppKit
import Foundation
import Observation

// MARK: - Models & Config

enum BackupPauseReason: String, Codable, Equatable, Sendable {
    case user
    case driveDisconnected
    case waitingForCharger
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
    var persistedPauseReason: BackupPauseReason? = nil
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

private enum BackupOperation: Sendable {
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

private struct BackupPlan: Sendable {
    var summary: BackupDiffSummary
    var operations: [BackupOperation]
    var manifest: BackupManifest
}

// MARK: - Backup Planner & Path Helpers

private enum BackupPaths {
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

    static func localManifestURL(destinationID: String) -> URL {
        localManifestDir.appendingPathComponent("\(Hashing.sha256Hex(destinationID)).json")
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

private enum BackupManifestStore {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder = JSONDecoder()

    static func load(backupRootPath: String, isConnected: Bool) -> BackupManifest {
        let destID = BackupPaths.destinationID(for: backupRootPath)
        let localURL = BackupPaths.localManifestURL(destinationID: destID)
        let localManifest = readManifest(at: localURL)

        guard isConnected else {
            return localManifest ?? BackupManifest(destinationID: destID)
        }

        let driveURL = URL(fileURLWithPath: backupRootPath)
            .appendingPathComponent(BackupPaths.manifestFileName)
        let driveManifest = readManifest(at: driveURL)

        switch (driveManifest, localManifest) {
        case (let d?, let l?):
            let dTime = d.lastBackupDate ?? .distantPast
            let lTime = l.lastBackupDate ?? .distantPast
            if dTime >= lTime && d.records.count >= l.records.count {
                return d
            }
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
            return merged
        case (let d?, nil):
            return d
        case (nil, let l?):
            return l
        case (nil, nil):
            return BackupManifest(destinationID: destID)
        }
    }

    static func save(_ manifest: BackupManifest, backupRootPath: String, writeToDrive: Bool) {
        guard let data = try? encoder.encode(manifest) else { return }
        let localURL = BackupPaths.localManifestURL(destinationID: manifest.destinationID)
        try? data.write(to: localURL, options: .atomic)

        if writeToDrive {
            let rootURL = URL(fileURLWithPath: backupRootPath)
            if FileManager.default.fileExists(atPath: rootURL.path) {
                let driveURL = rootURL.appendingPathComponent(BackupPaths.manifestFileName)
                try? data.write(to: driveURL, options: .atomic)
            }
        }
    }

    static func clear(backupRootPath: String) {
        let destID = BackupPaths.destinationID(for: backupRootPath)
        let localURL = BackupPaths.localManifestURL(destinationID: destID)
        try? FileManager.default.removeItem(at: localURL)
        let driveURL = URL(fileURLWithPath: backupRootPath)
            .appendingPathComponent(BackupPaths.manifestFileName)
        try? FileManager.default.removeItem(at: driveURL)
    }

    private static func readManifest(at url: URL) -> BackupManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(BackupManifest.self, from: data)
    }
}

private enum BackupPlanner {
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

    private static func isContentEqual(item: MediaItem, record: BackupRecord) -> Bool {
        let tagSame: Bool
        if item.versionTag != nil || record.versionTag != nil {
            tagSame = item.versionTag == record.versionTag
        } else {
            tagSame = Int64(item.date.timeIntervalSince1970.rounded()) == Int64(record.dateTimestamp.rounded())
        }
        let sizeSame: Bool
        if item.size <= 0 || record.size <= 0 {
            sizeSame = true
        } else {
            sizeSame = item.size == record.size
        }
        return tagSame && sizeSame
    }

    private static func verifyFileOnDisk(url: URL, expectedSize: Int64) -> Bool {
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
    static func copyItem(
        _ item: MediaItem,
        account: Account,
        to destinationURL: URL,
        driveSelectedPath: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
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

        let access = try await Providers.make(account.kind).access(for: item, account: account)
        try Task.checkCancellation()

        if access.url.isFileURL {
            let sourceURL = access.url
            let wasPlaceholder = VideoFrameService.isCloudPlaceholder(url: sourceURL)
            if wasPlaceholder {
                await CloudPlaceholderEvictor.shared.beginAccess(url: sourceURL)
            }
            do {
                try copyLocalFile(
                    from: sourceURL,
                    to: tempDestURL,
                    expectedSize: item.size,
                    driveSelectedPath: driveSelectedPath,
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
            try copyLocalFile(
                from: localStaging,
                to: tempDestURL,
                expectedSize: item.size,
                driveSelectedPath: driveSelectedPath,
                onProgress: { _, _ in }
            )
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
    }

    private static func copyLocalFile(
        from sourceURL: URL,
        to tempDestURL: URL,
        expectedSize: Int64,
        driveSelectedPath: String,
        onProgress: @Sendable (Int64, Int64) -> Void
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: driveSelectedPath) else {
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

        let chunkSize = 1_048_576
        var copied: Int64 = 0
        var lastReport = CFAbsoluteTimeGetCurrent()

        while true {
            try Task.checkCancellation()
            guard fm.fileExists(atPath: driveSelectedPath) else {
                throw BackupTransferError.driveDisconnected
            }
            let data = try reader.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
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
    }
}

private enum BackupTransferError: Error {
    case driveDisconnected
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

    @ObservationIgnored private var latestItems: [MediaItem] = []
    @ObservationIgnored private var latestAccounts: [Account] = []
    @ObservationIgnored private var libraryIsSyncing = false

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var debounceScanTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var mountObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var activeManifestSnapshot: (manifest: BackupManifest, rootPath: String)?

    init() {
        loadConfig()
        refreshDriveInfoSync()
        installVolumeObservers()
    }

    // MARK: Derived Properties

    var hasDestination: Bool {
        config.selectedFolderPath != nil && config.backupRootPath != nil
    }

    var isDriveConnected: Bool {
        driveInfo?.isConnected == true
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
        state = .idle
        saveConfig()

        refreshDriveInfoSync()
        scanForChanges(force: true)
    }

    func clearDestination() {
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
        diff = BackupDiffSummary()
        backedUpItemCount = 0
        lastBackupDate = nil
        state = .idle
        saveConfig()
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
        BackupManifestStore.clear(backupRootPath: rootPath)
        backedUpItemCount = 0
        lastBackupDate = nil
        progress = nil
        lastRunSummary = nil
        clearPersistedPause()
        state = .idle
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
                pauseBackup(reason: .waitingForCharger)
            }
        } else if onAC, case .paused(.waitingForCharger) = state {
            if isDriveConnected {
                startOrResumeBackup()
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
        if let pending = activeManifestSnapshot {
            BackupManifestStore.save(pending.manifest, backupRootPath: pending.rootPath, writeToDrive: isDriveConnected)
            activeManifestSnapshot = nil
        }
        if let rootPath = config.backupRootPath, isDriveConnected {
            BackupPaths.cleanupPartialFiles(in: URL(fileURLWithPath: rootPath))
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
              let selectedPath = config.selectedFolderPath,
              let rootPath = config.backupRootPath else { return }

        if state == .backingUp && !force { return }

        refreshDriveInfoSync()
        let connected = isDriveConnected
        let items = latestItems
        let accounts = latestAccounts
        let mirror = config.mirrorDeletions
        let includeDeletions = !libraryIsSyncing

        scanTask?.cancel()
        scanGeneration += 1
        let gen = scanGeneration
        let wasPaused = state.isPaused
        let previousState = state

        if state != .backingUp && !wasPaused {
            state = .scanning
        }

        scanTask = Task { [weak self] in
            let plan = await Task.detached(priority: .utility) {
                if connected {
                    BackupPaths.cleanupPartialFiles(in: URL(fileURLWithPath: rootPath))
                }
                return BackupPlanner.buildPlan(
                    items: items,
                    accounts: accounts,
                    backupRootPath: rootPath,
                    selectedFolderPath: selectedPath,
                    isConnected: connected,
                    mirrorDeletions: mirror,
                    includeDeletions: includeDeletions
                )
            }.value

            guard !Task.isCancelled, let self, self.scanGeneration == gen else { return }
            self.diff = plan.summary
            self.backedUpItemCount = plan.manifest.records.count
            self.lastBackupDate = plan.manifest.lastBackupDate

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
        guard hasDestination, isDriveConnected else { return }
        if state == .backingUp { return }
        if config.onlyWhileCharging && !PowerSourceMonitor.isOnExternalPower() { return }

        let shouldAuto = config.autoBackupOnChanges
            || (config.autoResumeWhenConnected && state == .paused(.driveDisconnected))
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

        guard FileManager.default.fileExists(atPath: selectedPath) else {
            setPausedState(.driveDisconnected)
            return
        }
        do {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        } catch {
            clearPersistedPause()
            state = .failed("Cannot write to backup folder: \(error.localizedDescription)")
            return
        }

        let plan = await Task.detached(priority: .userInitiated) {
            BackupPaths.cleanupPartialFiles(in: rootURL)
            return BackupPlanner.buildPlan(
                items: items,
                accounts: accounts,
                backupRootPath: rootPath,
                selectedFolderPath: selectedPath,
                isConnected: true,
                mirrorDeletions: mirrorDeletions,
                includeDeletions: includeDeletions
            )
        }.value

        guard !Task.isCancelled else { return }

        diff = plan.summary
        var manifest = plan.manifest
        backedUpItemCount = manifest.records.count
        lastBackupDate = manifest.lastBackupDate

        let ops = plan.operations
        if ops.isEmpty {
            let now = Date.now
            manifest.lastBackupDate = manifest.lastBackupDate ?? now
            await persistManifest(manifest, rootPath: rootPath, writeToDrive: true)
            progress = nil
            lastBackupDate = manifest.lastBackupDate
            state = .completed(manifest.lastBackupDate ?? now)
            return
        }

        let totalBytes = ops.reduce(Int64(0)) { $0 + $1.estimatedBytes }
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
        var copiedNew = 0
        var updatedExisting = 0
        var movedCount = 0
        var removedCount = 0
        var bytesTransferred: Int64 = 0
        var lastSaveTime = CFAbsoluteTimeGetCurrent()
        var dirtyManifest = false

        for op in ops {
            if Task.isCancelled { break }
            if !FileManager.default.fileExists(atPath: selectedPath) {
                await persistManifest(manifest, rootPath: rootPath, writeToDrive: false)
                refreshDriveInfoSync()
                setPausedState(.driveDisconnected)
                return
            }
            if config.onlyWhileCharging && !PowerSourceMonitor.isOnExternalPower() {
                await persistManifest(manifest, rootPath: rootPath, writeToDrive: true)
                setPausedState(.waitingForCharger)
                return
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

                let dstURL = rootURL.appendingPathComponent(targetRel)
                let oldURL = replacingRel.map { rootURL.appendingPathComponent($0) }
                let itemID = item.id

                do {
                    try await BackupTransfer.copyItem(
                        item,
                        account: account,
                        to: dstURL,
                        driveSelectedPath: selectedPath
                    ) { [weak self] transferred, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.state == .backingUp, var current = self.progress else { return }
                            current.currentItemBytesTransferred = transferred
                            if total > 0 { current.currentItemTotalBytes = total }
                            self.progress = current
                        }
                    }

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
                        backedUpAt: .now
                    )
                    manifest.lastBackupDate = .now
                    dirtyManifest = true

                    switch kind {
                    case .added, .missingOnDrive: copiedNew += 1
                    case .updated: updatedExisting += 1
                    }
                    let actualSize: Int64 = (try? dstURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? item.size
                    bytesTransferred += max(0, actualSize)
                    runProg.completedBytes += max(0, item.size)
                } catch is CancellationError {
                    if dirtyManifest {
                        await persistManifest(manifest, rootPath: rootPath, writeToDrive: FileManager.default.fileExists(atPath: selectedPath))
                    }
                    backedUpItemCount = manifest.records.count
                    lastBackupDate = manifest.lastBackupDate
                    return
                } catch BackupTransferError.driveDisconnected {
                    if dirtyManifest {
                        await persistManifest(manifest, rootPath: rootPath, writeToDrive: false)
                    }
                    refreshDriveInfoSync()
                    backedUpItemCount = manifest.records.count
                    lastBackupDate = manifest.lastBackupDate
                    setPausedState(.driveDisconnected)
                    return
                } catch {
                    refreshDriveInfoSync()
                    if !isDriveConnected {
                        if dirtyManifest {
                            await persistManifest(manifest, rootPath: rootPath, writeToDrive: false)
                        }
                        backedUpItemCount = manifest.records.count
                        lastBackupDate = manifest.lastBackupDate
                        setPausedState(.driveDisconnected)
                        return
                    }
                    runProg.failedCount += 1
                    appendError("\(item.name): \(error.localizedDescription)", to: &runProg.recentErrors)
                    runProg.completedBytes += max(0, item.size)
                }
                runProg.completedItems += 1
            }

            runProg.currentItemBytesTransferred = 0
            runProg.currentItemTotalBytes = 0
            progress = runProg
            backedUpItemCount = manifest.records.count
            lastBackupDate = manifest.lastBackupDate
            activeManifestSnapshot = (manifest, rootPath)

            let now = CFAbsoluteTimeGetCurrent()
            if dirtyManifest && (now - lastSaveTime >= 2.0) {
                lastSaveTime = now
                dirtyManifest = false
                let snapshot = manifest
                let driveOK = FileManager.default.fileExists(atPath: selectedPath)
                await persistManifest(snapshot, rootPath: rootPath, writeToDrive: driveOK)
            }
        }

        if dirtyManifest || runProg.completedItems > 0 {
            let driveOK = FileManager.default.fileExists(atPath: selectedPath)
            await persistManifest(manifest, rootPath: rootPath, writeToDrive: driveOK)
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
        refreshDriveInfoSync()
        clearPersistedPause()

        if runProg.failedCount > 0 && copiedNew == 0 && updatedExisting == 0 && movedCount == 0 && removedCount == 0 {
            state = .failed(runProg.recentErrors.first ?? "Backup failed.")
        } else {
            state = .completed(finishedAt)
        }

        scanForChanges(force: false, autoStartAfterScan: false)
    }

    private func persistManifest(_ manifest: BackupManifest, rootPath: String, writeToDrive: Bool) async {
        await Task.detached(priority: .utility) {
            BackupManifestStore.save(manifest, backupRootPath: rootPath, writeToDrive: writeToDrive)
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
        guard let rawSelected = config.selectedFolderPath,
              let rawRoot = config.backupRootPath else {
            driveInfo = nil
            return
        }

        let fm = FileManager.default
        var selectedPath = rawSelected
        var rootPath = rawRoot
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
                        config.selectedFolderPath = selectedPath
                        config.backupRootPath = rootPath
                        config.bookmarkData = try? resolved.bookmarkData(
                            options: [],
                            includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey],
                            relativeTo: nil
                        )
                        saveConfig()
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
        driveInfo = BackupDriveInfo(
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
                    self?.handleVolumesChanged()
                }
            }
            mountObservers.append(token)
        }
    }

    private func handleVolumesChanged() {
        guard hasDestination else { return }
        let wasConnected = isDriveConnected
        refreshDriveInfoSync()
        let nowConnected = isDriveConnected

        if wasConnected && !nowConnected {
            if state == .backingUp {
                pauseBackup(reason: .driveDisconnected)
            } else {
                scanForChanges(force: false, autoStartAfterScan: false)
            }
        } else if !wasConnected && nowConnected {
            scanForChanges(force: false, autoStartAfterScan: true)
        } else if nowConnected {
            scanForChanges(force: false, autoStartAfterScan: false)
        }
    }
}
