import Foundation
import XCTest
@testable import CloudGallery

final class CloudGalleryTests: XCTestCase {
    private func makeTempDir(_ label: String = #function) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudGalleryTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeItem(
        id: String,
        accountID: String = "acct1",
        name: String = "IMG_0001.HEIC",
        kind: MediaKind = .photo,
        date: Date = Date(timeIntervalSince1970: 1_700_000_000),
        size: Int64 = 1024,
        width: Int? = 4032,
        height: Int? = 3024,
        folder: String = "Camera Roll",
        versionTag: String? = "v1",
        latitude: Double? = nil,
        longitude: Double? = nil,
        duration: Double? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        locationName: String? = nil
    ) -> MediaItem {
        MediaItem(
            id: "\(accountID)#\(id)",
            accountID: accountID,
            remoteID: id,
            name: name,
            kind: kind,
            date: date,
            size: size,
            width: width,
            height: height,
            folder: folder,
            versionTag: versionTag,
            latitude: latitude,
            longitude: longitude,
            duration: duration,
            cameraMake: cameraMake,
            cameraModel: cameraModel,
            locationName: locationName
        )
    }

    // MARK: - DateParsing & Concurrency

    func testDateParsingISOAndEXIF() async {
        XCTAssertNotNil(DateParsing.iso("2024-05-12T10:15:30.123Z"))
        XCTAssertNotNil(DateParsing.iso("2024-05-12T10:15:30Z"))
        XCTAssertNil(DateParsing.iso("not-a-date"))

        let exif = DateParsing.exifDate("2024:05:12 10:15:30")
        XCTAssertNotNil(exif)
        XCTAssertNil(DateParsing.exifDate("2024-05-12"))

        // Concurrent parsing sanity test under Swift 6 task group
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<32 {
                group.addTask {
                    let ok1 = DateParsing.iso(i.isMultiple(of: 2) ? "2024-06-01T12:00:00Z" : "2024-06-01T12:00:00.500Z") != nil
                    let ok2 = DateParsing.exifDate("2024:06:01 12:00:00") != nil
                    return ok1 && ok2
                }
            }
            for await ok in group {
                XCTAssertTrue(ok)
            }
        }
    }

    // MARK: - SearchQuery

    func testSearchQueryParseAndMatch() {
        let q = SearchQuery.parse("type:photo is:favorite has:camera camera:iphone size:>1mb ext:heic vacation")
        XCTAssertEqual(q.kind, .photo)
        XCTAssertTrue(q.favorite)
        XCTAssertTrue(q.hasCamera)
        XCTAssertEqual(q.camera, "iphone")
        XCTAssertEqual(q.minSize, 1_000_000)
        XCTAssertEqual(q.ext, "heic")
        XCTAssertEqual(q.words, ["vacation"])

        let matching = makeItem(
            id: "1",
            name: "vacation_01.heic",
            size: 2_500_000,
            folder: "Trips",
            cameraMake: "Apple",
            cameraModel: "iPhone 15 Pro"
        )
        XCTAssertTrue(q.matches(matching, isLive: false, isFavorite: true))
        XCTAssertFalse(q.matches(matching, isLive: false, isFavorite: false))

        let tooSmall = makeItem(
            id: "2",
            name: "vacation_02.heic",
            size: 500_000,
            cameraModel: "iPhone 15 Pro"
        )
        XCTAssertFalse(q.matches(tooSmall, isLive: false, isFavorite: true))
    }

    // MARK: - LivePhotoPairing & DuplicateKeepRule

    func testLivePhotoPairingAndDuplicateRules() {
        let still = makeItem(id: "s1", name: "IMG_1001.HEIC", kind: .photo, size: 3_000_000, folder: "2024")
        let clip = makeItem(id: "v1", name: "IMG_1001.MOV", kind: .video, size: 4_000_000, folder: "2024")
        let longVideo = makeItem(id: "v2", name: "IMG_1002.MOV", kind: .video, size: 100_000_000, folder: "2024")
        let still2 = makeItem(id: "s2", name: "IMG_1002.HEIC", kind: .photo, size: 3_000_000, folder: "2024")

        let paired = LivePhotoPairing.pair([still, clip, still2, longVideo])
        XCTAssertEqual(paired.map[still.id]?.id, clip.id)
        XCTAssertTrue(paired.hidden.contains(clip.id))
        XCTAssertNil(paired.map[still2.id])
        XCTAssertFalse(paired.hidden.contains(longVideo.id))

        let hiRes = makeItem(id: "hi", size: 5_000_000, width: 4000, height: 3000, folder: "A/B/C")
        let loRes = makeItem(id: "lo", size: 1_000_000, width: 1000, height: 750, folder: "A")
        XCTAssertTrue(DuplicateKeepRule.bestQuality.compare(hiRes, loRes))
        XCTAssertTrue(DuplicateKeepRule.shortestPath.compare(loRes, hiRes))
        XCTAssertTrue(DuplicateKeepRule.smallestFile.compare(loRes, hiRes))
        XCTAssertTrue(DuplicateKeepRule.largestFile.compare(hiRes, loRes))
    }

    // MARK: - SQLite Catalog Persistence & Migration

    func testCatalogSQLiteMigrationAndIncrementalUpdates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sqliteURL = dir.appendingPathComponent("catalog.sqlite")
        let legacyURL = dir.appendingPathComponent("catalog.json")

        let acct = Account(id: "acct1", kind: .local, displayName: "Local", detail: nil, rootPath: dir.path, addedAt: .now)
        let item1 = makeItem(id: "1", name: "One.jpg")
        let item2 = makeItem(id: "2", name: "Two.jpg")
        let legacyCatalog = PersistedCatalog(
            accounts: [acct],
            items: [item1, item2],
            cursors: ["acct1": "c1"],
            favorites: [item1.id],
            userAlbums: nil,
            ignoredFolders: nil
        )
        let data = try JSONEncoder().encode(legacyCatalog)
        try data.write(to: legacyURL)

        let migrated = CatalogStore.read(sqliteURL: sqliteURL, legacyJSONURL: legacyURL)
        XCTAssertNotNil(migrated)
        XCTAssertEqual(Set(migrated?.items.map(\.id) ?? []), [item1.id, item2.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: sqliteURL.path))

        let item3 = makeItem(id: "3", name: "Three.jpg")
        try CatalogStore.writeIncremental(
            accounts: [acct],
            cursors: ["acct1": "c2"],
            favorites: [item1.id, item3.id],
            userAlbums: nil,
            ignoredFolders: nil,
            delta: CatalogDelta(upsertedItems: [item3], deletedItemIDs: [item2.id]),
            sqliteURL: sqliteURL
        )

        let updated = CatalogStore.read(sqliteURL: sqliteURL, legacyJSONURL: legacyURL)
        XCTAssertEqual(Set(updated?.items.map(\.id) ?? []), [item1.id, item3.id])
        XCTAssertEqual(updated?.cursors["acct1"], "c2")
    }

    // MARK: - Backup Planner, SQLite Manifest & Offline Cache Pruning

    func testBackupPlannerIncrementalAndOfflineCachePruning() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let selectedDir = dir.appendingPathComponent("Drive", isDirectory: true)
        let backupRoot = selectedDir.appendingPathComponent(BackupPaths.defaultFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)

        let acct = Account(id: "acct1", kind: .oneDrive, displayName: "OneDrive", detail: nil, rootPath: nil, addedAt: .now)
        let item1 = makeItem(id: "1", name: "A.heic", size: 500, folder: "Trips", versionTag: "v1")
        let item2 = makeItem(id: "2", name: "B.heic", size: 600, folder: "Trips", versionTag: "v1")

        // Write dummy backed up file for item1 + manifest on drive
        let rel1 = "OneDrive/Trips/A.heic"
        let file1URL = backupRoot.appendingPathComponent(rel1)
        try FileManager.default.createDirectory(at: file1URL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 500).write(to: file1URL)

        let destID = BackupPaths.destinationID(for: backupRoot.path)
        let record1 = BackupRecord(
            itemID: item1.id,
            accountID: acct.id,
            relativePath: rel1,
            sourceName: item1.name,
            sourceFolder: item1.folder,
            size: 500,
            versionTag: "v1",
            dateTimestamp: item1.date.timeIntervalSince1970,
            backedUpAt: .now,
            sha256: "abc"
        )
        let initialManifest = BackupManifest(destinationID: destID, lastScanDate: .now, lastBackupDate: .now, records: [item1.id: record1])
        BackupManifestStore.save(initialManifest, backupRootPath: backupRoot.path, writeToDrive: true)
        defer { BackupManifestStore.clear(backupRootPath: backupRoot.path) }

        let plan = BackupPlanner.buildPlan(
            items: [item1, item2],
            accounts: [acct],
            backupRootPath: backupRoot.path,
            selectedFolderPath: selectedDir.path,
            isConnected: true,
            mirrorDeletions: false,
            includeDeletions: true
        )
        XCTAssertEqual(plan.summary.upToDateCount, 1)
        XCTAssertEqual(plan.summary.newCount, 1)
        XCTAssertEqual(plan.operations.count, 1)

        // Test offline cache commit + eviction under tight limit
        let cacheRoot = dir.appendingPathComponent("cache", isDirectory: true)
        let cacheStore = OfflineBackupCacheStore(rootDir: cacheRoot)

        let part1 = await cacheStore.stagingPartURL(for: item1, destinationID: destID)
        try Data(repeating: 0x11, count: 500).write(to: part1)
        let stats1 = await cacheStore.commitStagedFile(from: part1, for: item1, destinationID: destID)
        XCTAssertEqual(stats1.count, 1)
        XCTAssertEqual(stats1.bytes, 500)

        let part2 = await cacheStore.stagingPartURL(for: item2, destinationID: destID)
        try Data(repeating: 0x22, count: 600).write(to: part2)
        let stats2 = await cacheStore.commitStagedFile(from: part2, for: item2, destinationID: destID)
        XCTAssertEqual(stats2.count, 2)
        XCTAssertEqual(stats2.bytes, 1100)

        let pruned = await cacheStore.reconcileAndPrune(
            destinationID: destID,
            validPendingItems: [item1.id: item1, item2.id: item2],
            limitBytes: 700
        )
        XCTAssertLessThanOrEqual(pruned.bytes, 700)
        XCTAssertEqual(pruned.count, 1)
    }

    // MARK: - BackupActivityLog

    func testBackupActivityLogAppendReadAndRotate() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = BackupActivityLog(directory: dir, maxBytes: 16 * 1024)
        for i in 0..<250 {
            await log.append(category: "test", message: String(repeating: "entry-\(i)-", count: 8))
        }
        let recent = await log.readRecent(maxLines: 50)
        let lines = recent.split(separator: "\n")
        XCTAssertEqual(lines.count, 50)
        XCTAssertTrue(lines.last?.contains("entry-249-") == true)

        await log.clear()
        let empty = await log.readRecent()
        XCTAssertEqual(empty, "")
    }

    // MARK: - Section-Aware Vertical Navigation

    @MainActor
    func testSectionAwareVerticalNavigation() {
        let store = LibraryStore()
        // Section 1 has 5 items -> in a 3-column grid:
        // row 0: [s1_0, s1_1, s1_2]
        // row 1: [s1_3, s1_4]
        // Section 2 has 2 items ->
        // row 0: [s2_0, s2_1]
        let s1 = (0..<5).map { makeItem(id: "s1_\($0)", name: "s1_\($0).jpg") }
        let s2 = (0..<2).map { makeItem(id: "s2_\($0)", name: "s2_\($0).jpg") }
        let sec1 = MediaSection(id: "2024-5", title: "May 2024", items: s1)
        let sec2 = MediaSection(id: "2024-4", title: "April 2024", items: s2)
        store.setSectionsForTesting([sec1, sec2])

        // From col 2 in row 0 of section 1 -> down should clamp to s1_4 (last item of row 1 in section 1)
        store.select(s1[2])
        store.moveCursorVertically(direction: 1, columns: 3, extend: false)
        XCTAssertEqual(store.cursorID, s1[4].id)

        // From col 1 in row 1 of section 1 (s1_4) -> down into section 2 should land on s2_1 (col 1)
        store.moveCursorVertically(direction: 1, columns: 3, extend: false)
        XCTAssertEqual(store.cursorID, s2[1].id)

        // Up from s2_1 should return to col 1 of section 1's last row (s1_4)
        store.moveCursorVertically(direction: -1, columns: 3, extend: false)
        XCTAssertEqual(store.cursorID, s1[4].id)
    }
}
