import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLiteError: Error {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
}

/// Minimal zero-dependency SQLite3 wrapper with WAL mode and transactional helpers.
final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let db { sqlite3_close(db) }
            throw SQLiteError.openFailed(msg)
        }
        self.handle = db
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA synchronous = NORMAL;")
        try execute("PRAGMA busy_timeout = 5000;")
    }

    deinit {
        if let handle {
            sqlite3_close(handle)
        }
    }

    private func lastErrorMessage() -> String {
        guard let handle else { return "Database closed" }
        return String(cString: sqlite3_errmsg(handle))
    }

    func execute(_ sql: String) throws {
        guard let handle else { throw SQLiteError.stepFailed("Database closed") }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? lastErrorMessage()
            sqlite3_free(errPtr)
            throw SQLiteError.stepFailed(msg)
        }
    }

    func inTransaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try body()
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        guard let handle else { throw SQLiteError.prepareFailed("Database closed") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteError.prepareFailed(lastErrorMessage())
        }
        return stmt
    }

    func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        value.withCString { cstr in
            _ = sqlite3_bind_text(stmt, index, cstr, -1, sqliteTransient)
        }
    }

    func bindBlob(_ stmt: OpaquePointer, index: Int32, data: Data) {
        if data.isEmpty {
            _ = sqlite3_bind_blob(stmt, index, nil, 0, sqliteTransient)
        } else {
            data.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), sqliteTransient)
            }
        }
    }

    func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    func columnBlob(_ stmt: OpaquePointer, index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: ptr, count: count)
    }

    func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw SQLiteError.stepFailed(lastErrorMessage())
        }
    }
}

// MARK: - Catalog SQLite Store

struct CatalogDelta: Sendable {
    var upsertedItems: [MediaItem] = []
    var deletedItemIDs: [String] = []
    var fullRewriteItems: [MediaItem]? = nil
}

enum CatalogStore {
    static var defaultSQLiteURL: URL { AppPaths.support.appendingPathComponent("catalog.sqlite") }
    static var defaultLegacyJSONURL: URL { AppPaths.support.appendingPathComponent("catalog.json") }

    private struct MetaPayload: Codable {
        var accounts: [Account]
        var cursors: [String: String]
        var favorites: [String]
        var userAlbums: [UserAlbum]?
        var ignoredFolders: [IgnoredFolder]?
    }

    private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS meta (
        key TEXT PRIMARY KEY,
        value BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS items (
        id TEXT PRIMARY KEY,
        payload BLOB NOT NULL
    );
    """

    static func read(
        sqliteURL: URL = defaultSQLiteURL,
        legacyJSONURL: URL = defaultLegacyJSONURL
    ) -> PersistedCatalog? {
        let fm = FileManager.default
        if fm.fileExists(atPath: sqliteURL.path),
           let loaded = readFromSQLite(url: sqliteURL) {
            return loaded
        }

        if fm.fileExists(atPath: legacyJSONURL.path),
           let data = try? Data(contentsOf: legacyJSONURL),
           let legacy = try? JSONDecoder().decode(PersistedCatalog.self, from: data) {
            try? writeFull(legacy, sqliteURL: sqliteURL)
            return legacy
        }
        return nil
    }

    static func writeFull(
        _ catalog: PersistedCatalog,
        sqliteURL: URL = defaultSQLiteURL
    ) throws {
        let delta = CatalogDelta(fullRewriteItems: catalog.items)
        try writeIncremental(
            accounts: catalog.accounts,
            cursors: catalog.cursors,
            favorites: catalog.favorites,
            userAlbums: catalog.userAlbums,
            ignoredFolders: catalog.ignoredFolders,
            delta: delta,
            sqliteURL: sqliteURL
        )
    }

    static func writeIncremental(
        accounts: [Account],
        cursors: [String: String],
        favorites: [String],
        userAlbums: [UserAlbum]?,
        ignoredFolders: [IgnoredFolder]?,
        delta: CatalogDelta,
        sqliteURL: URL = defaultSQLiteURL
    ) throws {
        let db = try SQLiteDatabase(url: sqliteURL)
        try db.execute(schemaSQL)

        let encoder = JSONEncoder()
        let meta = MetaPayload(
            accounts: accounts,
            cursors: cursors,
            favorites: favorites,
            userAlbums: userAlbums,
            ignoredFolders: ignoredFolders
        )
        let metaData = try encoder.encode(meta)

        try db.inTransaction {
            let metaStmt = try db.prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?);")
            defer { sqlite3_finalize(metaStmt) }
            db.bindText(metaStmt, index: 1, value: "catalog_meta")
            db.bindBlob(metaStmt, index: 2, data: metaData)
            try db.stepDone(metaStmt)

            if let fullItems = delta.fullRewriteItems {
                try db.execute("DELETE FROM items;")
                let insertStmt = try db.prepare("INSERT OR REPLACE INTO items (id, payload) VALUES (?, ?);")
                defer { sqlite3_finalize(insertStmt) }
                for item in fullItems {
                    let itemData = try encoder.encode(item)
                    sqlite3_reset(insertStmt)
                    sqlite3_clear_bindings(insertStmt)
                    db.bindText(insertStmt, index: 1, value: item.id)
                    db.bindBlob(insertStmt, index: 2, data: itemData)
                    try db.stepDone(insertStmt)
                }
            } else {
                if !delta.deletedItemIDs.isEmpty {
                    let delStmt = try db.prepare("DELETE FROM items WHERE id = ?;")
                    defer { sqlite3_finalize(delStmt) }
                    for id in delta.deletedItemIDs {
                        sqlite3_reset(delStmt)
                        sqlite3_clear_bindings(delStmt)
                        db.bindText(delStmt, index: 1, value: id)
                        try db.stepDone(delStmt)
                    }
                }
                if !delta.upsertedItems.isEmpty {
                    let upsertStmt = try db.prepare("INSERT OR REPLACE INTO items (id, payload) VALUES (?, ?);")
                    defer { sqlite3_finalize(upsertStmt) }
                    for item in delta.upsertedItems {
                        let itemData = try encoder.encode(item)
                        sqlite3_reset(upsertStmt)
                        sqlite3_clear_bindings(upsertStmt)
                        db.bindText(upsertStmt, index: 1, value: item.id)
                        db.bindBlob(upsertStmt, index: 2, data: itemData)
                        try db.stepDone(upsertStmt)
                    }
                }
            }
        }
    }

    private static func readFromSQLite(url: URL) -> PersistedCatalog? {
        guard let db = try? SQLiteDatabase(url: url) else { return nil }
        let decoder = JSONDecoder()

        guard let metaStmt = try? db.prepare("SELECT value FROM meta WHERE key = ? LIMIT 1;") else {
            return nil
        }
        defer { sqlite3_finalize(metaStmt) }
        db.bindText(metaStmt, index: 1, value: "catalog_meta")
        guard sqlite3_step(metaStmt) == SQLITE_ROW else {
            return nil
        }
        let metaData = db.columnBlob(metaStmt, index: 0)
        guard let meta = try? decoder.decode(MetaPayload.self, from: metaData) else {
            return nil
        }

        var items: [MediaItem] = []
        if let itemsStmt = try? db.prepare("SELECT payload FROM items;") {
            defer { sqlite3_finalize(itemsStmt) }
            while sqlite3_step(itemsStmt) == SQLITE_ROW {
                let data = db.columnBlob(itemsStmt, index: 0)
                if let item = try? decoder.decode(MediaItem.self, from: data) {
                    items.append(item)
                }
            }
        }

        return PersistedCatalog(
            accounts: meta.accounts,
            items: items,
            cursors: meta.cursors,
            favorites: meta.favorites,
            userAlbums: meta.userAlbums,
            ignoredFolders: meta.ignoredFolders
        )
    }
}

// MARK: - Backup Manifest SQLite Store

enum BackupManifestSQLite {
    private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS manifest_meta (
        key TEXT PRIMARY KEY,
        value BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS records (
        item_id TEXT PRIMARY KEY,
        payload BLOB NOT NULL
    );
    """

    private struct ManifestHeader: Codable {
        var version: Int
        var destinationID: String
        var lastScanDate: Date?
        var lastBackupDate: Date?
    }

    static func read(sqliteURL: URL) -> BackupManifest? {
        guard FileManager.default.fileExists(atPath: sqliteURL.path),
              let db = try? SQLiteDatabase(url: sqliteURL) else {
            return nil
        }
        let decoder = JSONDecoder()

        guard let headerStmt = try? db.prepare("SELECT value FROM manifest_meta WHERE key = ? LIMIT 1;") else {
            return nil
        }
        defer { sqlite3_finalize(headerStmt) }
        db.bindText(headerStmt, index: 1, value: "header")
        guard sqlite3_step(headerStmt) == SQLITE_ROW else {
            return nil
        }
        let headerData = db.columnBlob(headerStmt, index: 0)
        guard let header = try? decoder.decode(ManifestHeader.self, from: headerData) else {
            return nil
        }

        var records: [String: BackupRecord] = [:]
        if let recStmt = try? db.prepare("SELECT item_id, payload FROM records;") {
            defer { sqlite3_finalize(recStmt) }
            while sqlite3_step(recStmt) == SQLITE_ROW {
                guard let id = db.columnText(recStmt, index: 0) else { continue }
                let payload = db.columnBlob(recStmt, index: 1)
                if let rec = try? decoder.decode(BackupRecord.self, from: payload) {
                    records[id] = rec
                }
            }
        }

        return BackupManifest(
            version: header.version,
            destinationID: header.destinationID,
            lastScanDate: header.lastScanDate,
            lastBackupDate: header.lastBackupDate,
            records: records
        )
    }

    static func writeIncremental(
        _ manifest: BackupManifest,
        upsertedIDs: Set<String> = [],
        deletedIDs: Set<String> = [],
        fullRewrite: Bool = true,
        sqliteURL: URL
    ) throws {
        let db = try SQLiteDatabase(url: sqliteURL)
        try db.execute(schemaSQL)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let header = ManifestHeader(
            version: manifest.version,
            destinationID: manifest.destinationID,
            lastScanDate: manifest.lastScanDate,
            lastBackupDate: manifest.lastBackupDate
        )
        let headerData = try encoder.encode(header)

        try db.inTransaction {
            let metaStmt = try db.prepare("INSERT OR REPLACE INTO manifest_meta (key, value) VALUES (?, ?);")
            defer { sqlite3_finalize(metaStmt) }
            db.bindText(metaStmt, index: 1, value: "header")
            db.bindBlob(metaStmt, index: 2, data: headerData)
            try db.stepDone(metaStmt)

            if fullRewrite {
                try db.execute("DELETE FROM records;")
                let recStmt = try db.prepare("INSERT OR REPLACE INTO records (item_id, payload) VALUES (?, ?);")
                defer { sqlite3_finalize(recStmt) }
                for (itemID, rec) in manifest.records {
                    let payload = try encoder.encode(rec)
                    sqlite3_reset(recStmt)
                    sqlite3_clear_bindings(recStmt)
                    db.bindText(recStmt, index: 1, value: itemID)
                    db.bindBlob(recStmt, index: 2, data: payload)
                    try db.stepDone(recStmt)
                }
            } else {
                if !deletedIDs.isEmpty {
                    let delStmt = try db.prepare("DELETE FROM records WHERE item_id = ?;")
                    defer { sqlite3_finalize(delStmt) }
                    for itemID in deletedIDs {
                        sqlite3_reset(delStmt)
                        sqlite3_clear_bindings(delStmt)
                        db.bindText(delStmt, index: 1, value: itemID)
                        try db.stepDone(delStmt)
                    }
                }
                if !upsertedIDs.isEmpty {
                    let upsertStmt = try db.prepare("INSERT OR REPLACE INTO records (item_id, payload) VALUES (?, ?);")
                    defer { sqlite3_finalize(upsertStmt) }
                    for itemID in upsertedIDs {
                        guard let rec = manifest.records[itemID] else { continue }
                        let payload = try encoder.encode(rec)
                        sqlite3_reset(upsertStmt)
                        sqlite3_clear_bindings(upsertStmt)
                        db.bindText(upsertStmt, index: 1, value: itemID)
                        db.bindBlob(upsertStmt, index: 2, data: payload)
                        try db.stepDone(upsertStmt)
                    }
                }
            }
        }
    }
}
