import Foundation
import SQLite3

public enum QueueItemStatus: String, Codable, Sendable {
    case pending = "PENDING"
    case inProgress = "IN_PROGRESS"
    case quarantined = "QUARANTINED"
}

public struct SyncQueueItem: Equatable, Identifiable, Sendable {
    public let id: Int64
    public let profileId: String
    public let relPath: String
    public let action: String
    public let status: QueueItemStatus
    public let retries: Int
    public let lastError: String?
    public let createdAt: TimeInterval
    public let updatedAt: TimeInterval
}

public struct SyncBaselineRecord: Equatable, Sendable {
    public let profileId: String
    public let relPath: String
    public let lastSyncedHash: String?
    public let lastSyncedMtime: TimeInterval
    public let lastSyncedSize: Int64
    public let updatedAt: TimeInterval
}

public struct StubRecord: Equatable, Identifiable, Sendable {
    public var id: String { "\(profileId)::\(relPath)" }
    public let profileId: String
    public let relPath: String
    public let state: String // DEHYDRATED, HYDRATED, CONFLICT
    public let remoteId: String?
    public let sizeBytes: Int64
    public let checksum: String?
    public let originalMtime: TimeInterval
    public let dehydratedAt: TimeInterval
}

public struct AuditLogEntry: Equatable, Identifiable, Sendable {
    public let id: Int64
    public let timestamp: TimeInterval
    public let profileId: String?
    public let level: String
    public let action: String
    public let message: String
}

public enum StateDBError: Error, LocalizedError {
    case openFailed(String)
    case execFailed(String)
    case prepareFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let m): return "SQLite open failed: \(m)"
        case .execFailed(let m): return "SQLite exec failed: \(m)"
        case .prepareFailed(let m): return "SQLite prepare failed: \(m)"
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class StateDB {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.safesyncmac.statedb", qos: .utility)
    public static let maxAuditLogRows = 1000
    public static let maxRetriesBeforeQuarantine = 3

    public init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(handle)
            throw StateDBError.openFailed(msg)
        }
        self.db = handle
        try configurePragmasAndSchema()
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    private func configurePragmasAndSchema() throws {
        try queue.sync {
            try execLocked("PRAGMA auto_vacuum=INCREMENTAL;")
            try execLocked("PRAGMA journal_mode=WAL;")
            try execLocked("PRAGMA synchronous=FULL;")
            try execLocked("PRAGMA cache_size=-2000;")
            try execLocked("PRAGMA busy_timeout=5000;")

            try execLocked("""
            CREATE TABLE IF NOT EXISTS sync_queue (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                profile_id TEXT NOT NULL,
                rel_path TEXT NOT NULL,
                action TEXT NOT NULL,
                status TEXT NOT NULL,
                retries INTEGER NOT NULL DEFAULT 0,
                last_error TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE(profile_id, rel_path)
            );
            """)

            try execLocked("""
            CREATE TABLE IF NOT EXISTS sync_baseline (
                profile_id TEXT NOT NULL,
                rel_path TEXT NOT NULL,
                last_synced_hash TEXT,
                last_synced_mtime REAL NOT NULL,
                last_synced_size INTEGER NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY(profile_id, rel_path)
            );
            """)

            try execLocked("""
            CREATE TABLE IF NOT EXISTS stubs (
                profile_id TEXT NOT NULL,
                rel_path TEXT NOT NULL,
                state TEXT NOT NULL,
                remote_id TEXT,
                size_bytes INTEGER NOT NULL,
                checksum TEXT,
                original_mtime REAL NOT NULL,
                dehydrated_at REAL NOT NULL,
                PRIMARY KEY(profile_id, rel_path)
            );
            """)

            try execLocked("""
            CREATE TABLE IF NOT EXISTS audit_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp REAL NOT NULL,
                profile_id TEXT,
                level TEXT NOT NULL,
                action TEXT NOT NULL,
                message TEXT NOT NULL
            );
            """)
        }
    }

    private func execLocked(_ sql: String) throws {
        guard let db = db else { throw StateDBError.execFailed("Database closed") }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw StateDBError.execFailed("\(msg) [SQL: \(sql)]")
        }
    }

    public func queryPragma(_ pragma: String) -> String? {
        queue.sync {
            guard let db = db else { return nil }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "PRAGMA \(pragma);", -1, &stmt, nil) == SQLITE_OK else { return nil }
            if sqlite3_step(stmt) == SQLITE_ROW {
                if let text = sqlite3_column_text(stmt, 0) {
                    return String(cString: text)
                }
            }
            return nil
        }
    }

    // MARK: - Sync Queue

    public func enqueueItem(profileId: String, relPath: String, action: String) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let now = Date().timeIntervalSince1970
            let sql = """
            INSERT INTO sync_queue (profile_id, rel_path, action, status, retries, last_error, created_at, updated_at)
            VALUES (?, ?, ?, 'PENDING', 0, NULL, ?, ?)
            ON CONFLICT(profile_id, rel_path) DO UPDATE SET
                action = excluded.action,
                status = CASE WHEN sync_queue.status = 'QUARANTINED' THEN 'QUARANTINED' ELSE 'PENDING' END,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, action, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_bind_double(stmt, 5, now)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func pendingItems(for profileId: String? = nil) -> [SyncQueueItem] {
        fetchQueueItems(status: .pending, profileId: profileId)
    }

    public func quarantinedItems(for profileId: String? = nil) -> [SyncQueueItem] {
        fetchQueueItems(status: .quarantined, profileId: profileId)
    }

    public func allQueueItems(for profileId: String? = nil) -> [SyncQueueItem] {
        fetchQueueItems(status: nil, profileId: profileId)
    }

    private func fetchQueueItems(status: QueueItemStatus?, profileId: String?) -> [SyncQueueItem] {
        queue.sync {
            guard let db = db else { return [] }
            var clauses: [String] = []
            if status != nil { clauses.append("status = ?") }
            if profileId != nil { clauses.append("profile_id = ?") }
            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT id, profile_id, rel_path, action, status, retries, last_error, created_at, updated_at FROM sync_queue \(whereClause) ORDER BY created_at ASC;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            var bindIdx: Int32 = 1
            if let s = status {
                sqlite3_bind_text(stmt, bindIdx, s.rawValue, -1, SQLITE_TRANSIENT)
                bindIdx += 1
            }
            if let pid = profileId {
                sqlite3_bind_text(stmt, bindIdx, pid, -1, SQLITE_TRANSIENT)
            }
            var result: [SyncQueueItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let pid = String(cString: sqlite3_column_text(stmt, 1))
                let path = String(cString: sqlite3_column_text(stmt, 2))
                let action = String(cString: sqlite3_column_text(stmt, 3))
                let stStr = String(cString: sqlite3_column_text(stmt, 4))
                let retries = Int(sqlite3_column_int(stmt, 5))
                let lastErr = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
                let created = sqlite3_column_double(stmt, 7)
                let updated = sqlite3_column_double(stmt, 8)
                result.append(SyncQueueItem(
                    id: id,
                    profileId: pid,
                    relPath: path,
                    action: action,
                    status: QueueItemStatus(rawValue: stStr) ?? .pending,
                    retries: retries,
                    lastError: lastErr,
                    createdAt: created,
                    updatedAt: updated
                ))
            }
            return result
        }
    }

    public func markQueueItemCompleted(profileId: String, relPath: String) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let sql = "DELETE FROM sync_queue WHERE profile_id = ? AND rel_path = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    @discardableResult
    public func recordQueueFailure(profileId: String, relPath: String, error: String) throws -> QueueItemStatus {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let now = Date().timeIntervalSince1970
            let sql = """
            UPDATE sync_queue
            SET retries = retries + 1,
                status = CASE WHEN retries + 1 >= ? THEN 'QUARANTINED' ELSE 'PENDING' END,
                last_error = ?,
                updated_at = ?
            WHERE profile_id = ? AND rel_path = ?;
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_int(stmt, 1, Int32(StateDB.maxRetriesBeforeQuarantine))
            sqlite3_bind_text(stmt, 2, error, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_bind_text(stmt, 4, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, relPath, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }

            var qStmt: OpaquePointer?
            defer { sqlite3_finalize(qStmt) }
            if sqlite3_prepare_v2(db, "SELECT status FROM sync_queue WHERE profile_id = ? AND rel_path = ?;", -1, &qStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(qStmt, 1, profileId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(qStmt, 2, relPath, -1, SQLITE_TRANSIENT)
                if sqlite3_step(qStmt) == SQLITE_ROW, let txt = sqlite3_column_text(qStmt, 0) {
                    return QueueItemStatus(rawValue: String(cString: txt)) ?? .pending
                }
            }
            return .pending
        }
    }

    public func retryQuarantinedItem(profileId: String, relPath: String) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let now = Date().timeIntervalSince1970
            let sql = "UPDATE sync_queue SET retries = 0, status = 'PENDING', last_error = NULL, updated_at = ? WHERE profile_id = ? AND rel_path = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_double(stmt, 1, now)
            sqlite3_bind_text(stmt, 2, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, relPath, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    // MARK: - Sync Baseline

    public func upsertBaseline(
        profileId: String,
        relPath: String,
        hash: String?,
        mtime: TimeInterval,
        size: Int64
    ) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let now = Date().timeIntervalSince1970
            let sql = """
            INSERT INTO sync_baseline (profile_id, rel_path, last_synced_hash, last_synced_mtime, last_synced_size, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(profile_id, rel_path) DO UPDATE SET
                last_synced_hash = excluded.last_synced_hash,
                last_synced_mtime = excluded.last_synced_mtime,
                last_synced_size = excluded.last_synced_size,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT)
            if let h = hash {
                sqlite3_bind_text(stmt, 3, h, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_double(stmt, 4, mtime)
            sqlite3_bind_int64(stmt, 5, size)
            sqlite3_bind_double(stmt, 6, now)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func deleteBaseline(profileId: String, relPath: String) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let sql = "DELETE FROM sync_baseline WHERE profile_id = ? AND rel_path = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func baseline(profileId: String, relPath: String) -> SyncBaselineRecord? {
        queue.sync {
            guard let db = db else { return nil }
            let sql = "SELECT profile_id, rel_path, last_synced_hash, last_synced_mtime, last_synced_size, updated_at FROM sync_baseline WHERE profile_id = ? AND rel_path = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return SyncBaselineRecord(
                    profileId: String(cString: sqlite3_column_text(stmt, 0)),
                    relPath: String(cString: sqlite3_column_text(stmt, 1)),
                    lastSyncedHash: sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                    lastSyncedMtime: sqlite3_column_double(stmt, 3),
                    lastSyncedSize: sqlite3_column_int64(stmt, 4),
                    updatedAt: sqlite3_column_double(stmt, 5)
                )
            }
            return nil
        }
    }

    public func allBaselines(for profileId: String) -> [SyncBaselineRecord] {
        queue.sync {
            guard let db = db else { return [] }
            let sql = "SELECT profile_id, rel_path, last_synced_hash, last_synced_mtime, last_synced_size, updated_at FROM sync_baseline WHERE profile_id = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            var out: [SyncBaselineRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(SyncBaselineRecord(
                    profileId: String(cString: sqlite3_column_text(stmt, 0)),
                    relPath: String(cString: sqlite3_column_text(stmt, 1)),
                    lastSyncedHash: sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                    lastSyncedMtime: sqlite3_column_double(stmt, 3),
                    lastSyncedSize: sqlite3_column_int64(stmt, 4),
                    updatedAt: sqlite3_column_double(stmt, 5)
                ))
            }
            return out
        }
    }

    // MARK: - Stubs

    public func upsertStub(_ record: StubRecord) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let sql = """
            INSERT INTO stubs (profile_id, rel_path, state, remote_id, size_bytes, checksum, original_mtime, dehydrated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(profile_id, rel_path) DO UPDATE SET
                state = excluded.state,
                remote_id = excluded.remote_id,
                size_bytes = excluded.size_bytes,
                checksum = excluded.checksum,
                original_mtime = excluded.original_mtime,
                dehydrated_at = excluded.dehydrated_at;
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, record.profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, record.relPath, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, record.state, -1, SQLITE_TRANSIENT)
            if let rid = record.remoteId {
                sqlite3_bind_text(stmt, 4, rid, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_int64(stmt, 5, record.sizeBytes)
            if let cs = record.checksum {
                sqlite3_bind_text(stmt, 6, cs, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 6)
            }
            sqlite3_bind_double(stmt, 7, record.originalMtime)
            sqlite3_bind_double(stmt, 8, record.dehydratedAt)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func deleteStubRecord(profileId: String, relPath: String) throws {
        try queue.sync {
            guard let db = db else { throw StateDBError.execFailed("Database closed") }
            let sql = "DELETE FROM stubs WHERE profile_id = ? AND rel_path = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StateDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, profileId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, relPath, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw StateDBError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func dehydratedPaths(for profileId: String) -> [String] {
        stubs(for: profileId, state: "DEHYDRATED").map { $0.relPath }
    }

    public func stubs(for profileId: String? = nil, state: String? = nil) -> [StubRecord] {
        queue.sync {
            guard let db = db else { return [] }
            var clauses: [String] = []
            if profileId != nil { clauses.append("profile_id = ?") }
            if state != nil { clauses.append("state = ?") }
            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT profile_id, rel_path, state, remote_id, size_bytes, checksum, original_mtime, dehydrated_at FROM stubs \(whereClause) ORDER BY dehydrated_at DESC;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            var idx: Int32 = 1
            if let pid = profileId {
                sqlite3_bind_text(stmt, idx, pid, -1, SQLITE_TRANSIENT)
                idx += 1
            }
            if let st = state {
                sqlite3_bind_text(stmt, idx, st, -1, SQLITE_TRANSIENT)
            }
            var out: [StubRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(StubRecord(
                    profileId: String(cString: sqlite3_column_text(stmt, 0)),
                    relPath: String(cString: sqlite3_column_text(stmt, 1)),
                    state: String(cString: sqlite3_column_text(stmt, 2)),
                    remoteId: sqlite3_column_text(stmt, 3).map { String(cString: $0) },
                    sizeBytes: sqlite3_column_int64(stmt, 4),
                    checksum: sqlite3_column_text(stmt, 5).map { String(cString: $0) },
                    originalMtime: sqlite3_column_double(stmt, 6),
                    dehydratedAt: sqlite3_column_double(stmt, 7)
                ))
            }
            return out
        }
    }

    // MARK: - Audit Log (capped at 1,000 rows + incremental_vacuum)

    public func appendAuditLog(profileId: String?, level: String, action: String, message: String) {
        queue.sync {
            guard let db = db else { return }
            let now = Date().timeIntervalSince1970
            let insertSQL = "INSERT INTO audit_log (timestamp, profile_id, level, action, message) VALUES (?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, now)
                if let pid = profileId {
                    sqlite3_bind_text(stmt, 2, pid, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 2)
                }
                sqlite3_bind_text(stmt, 3, level, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, action, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, message, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)

            // Cap audit_log at maxAuditLogRows
            let pruneSQL = """
            DELETE FROM audit_log
            WHERE id NOT IN (
                SELECT id FROM audit_log ORDER BY id DESC LIMIT \(StateDB.maxAuditLogRows)
            );
            """
            if sqlite3_exec(db, pruneSQL, nil, nil, nil) == SQLITE_OK {
                if sqlite3_changes(db) > 0 {
                    _ = sqlite3_exec(db, "PRAGMA incremental_vacuum;", nil, nil, nil)
                }
            }
        }
    }

    public func auditLogCount() -> Int {
        queue.sync {
            guard let db = db else { return 0 }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM audit_log;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int(stmt, 0))
            }
            return 0
        }
    }

    public func recentAuditLogs(limit: Int = 100) -> [AuditLogEntry] {
        queue.sync {
            guard let db = db else { return [] }
            let sql = "SELECT id, timestamp, profile_id, level, action, message FROM audit_log ORDER BY id DESC LIMIT ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            var out: [AuditLogEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(AuditLogEntry(
                    id: sqlite3_column_int64(stmt, 0),
                    timestamp: sqlite3_column_double(stmt, 1),
                    profileId: sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                    level: String(cString: sqlite3_column_text(stmt, 3)),
                    action: String(cString: sqlite3_column_text(stmt, 4)),
                    message: String(cString: sqlite3_column_text(stmt, 5))
                ))
            }
            return out
        }
    }
}
