import Foundation
import SQLite3

public enum StorageError: Error, LocalizedError, CustomStringConvertible {
    case open(String)
    case sql(String)

    public var description: String {
        switch self {
        case .open(let m): return "database open failed: \(m)"
        case .sql(let m): return "database error: \(m)"
        }
    }
    public var errorDescription: String? { description }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct ProfileRecord: Equatable, Sendable {
    public var id: String
    public var name: String
    public var kind: String      // "url" | "file"
    public var source: String    // URL or original file path
    public var sourceYAML: String
    public var createdAt: Date
    public var updatedAt: Date
    public var nodeCount: Int
    public var defaultNode: String?
    public var globalNode: String?
    public var isSelected: Bool
    public var lastError: String?

    public init(
        id: String,
        name: String,
        kind: String,
        source: String,
        sourceYAML: String,
        createdAt: Date,
        updatedAt: Date,
        nodeCount: Int,
        defaultNode: String?,
        globalNode: String?,
        isSelected: Bool,
        lastError: String?
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.source = source
        self.sourceYAML = sourceYAML
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.nodeCount = nodeCount
        self.defaultNode = defaultNode
        self.globalNode = globalNode
        self.isSelected = isSelected
        self.lastError = lastError
    }
}

/// SQLite-backed storage for profiles and small settings. One shared connection; all access is serialized.
public final class MaClashDatabase: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()

    public init(path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let db { sqlite3_close(db); self.db = nil }
            throw StorageError.open(message)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try exec("""
        PRAGMA busy_timeout=5000;
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS profiles (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            source TEXT NOT NULL,
            source_yaml TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            node_count INTEGER NOT NULL DEFAULT 0,
            default_node TEXT,
            global_node TEXT,
            is_selected INTEGER NOT NULL DEFAULT 0,
            last_error TEXT
        );
        """)
    }

    deinit { if let db { sqlite3_close(db) } }

    private func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &error)
        if rc != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "sqlite \(rc)"
            if let error { sqlite3_free(error) }
            throw StorageError.sql(message)
        }
    }

    private func fail(_ context: String) -> StorageError {
        StorageError.sql("\(context): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "no db")")
    }

    private func columnString(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL,
              let text = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: text)
    }

    // MARK: - Profiles

    public func listProfiles() throws -> [ProfileRecord] {
        lock.lock(); defer { lock.unlock() }
        let sql = "SELECT id,name,kind,source,source_yaml,created_at,updated_at,node_count,default_node,global_node,is_selected,last_error FROM profiles ORDER BY created_at ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw fail("listProfiles prepare") }
        defer { sqlite3_finalize(stmt) }
        var out: [ProfileRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ProfileRecord(
                id: columnString(stmt, 0) ?? "",
                name: columnString(stmt, 1) ?? "",
                kind: columnString(stmt, 2) ?? "file",
                source: columnString(stmt, 3) ?? "",
                sourceYAML: columnString(stmt, 4) ?? "",
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                nodeCount: Int(sqlite3_column_int64(stmt, 7)),
                defaultNode: columnString(stmt, 8),
                globalNode: columnString(stmt, 9),
                isSelected: sqlite3_column_int(stmt, 10) != 0,
                lastError: columnString(stmt, 11)
            ))
        }
        return out
    }

    public func saveProfile(_ record: ProfileRecord) throws {
        lock.lock(); defer { lock.unlock() }
        let sql = """
        INSERT INTO profiles (id,name,kind,source,source_yaml,created_at,updated_at,node_count,default_node,global_node,is_selected,last_error)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name,kind=excluded.kind,source=excluded.source,source_yaml=excluded.source_yaml,
          updated_at=excluded.updated_at,node_count=excluded.node_count,default_node=excluded.default_node,
          global_node=excluded.global_node,is_selected=excluded.is_selected,last_error=excluded.last_error
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw fail("saveProfile prepare") }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.id); bindText(stmt, 2, record.name); bindText(stmt, 3, record.kind)
        bindText(stmt, 4, record.source); bindText(stmt, 5, record.sourceYAML)
        sqlite3_bind_double(stmt, 6, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 7, record.updatedAt.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 8, Int64(record.nodeCount))
        bindOptional(stmt, 9, record.defaultNode); bindOptional(stmt, 10, record.globalNode)
        sqlite3_bind_int(stmt, 11, record.isSelected ? 1 : 0)
        bindOptional(stmt, 12, record.lastError)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw fail("saveProfile step") }
    }

    public func deleteProfile(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM profiles WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { throw fail("delete prepare") }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw fail("delete step") }
    }

    public func selectProfile(id: String?) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("UPDATE profiles SET is_selected = 0")
            if let id {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "UPDATE profiles SET is_selected = 1 WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else {
                    throw fail("selectProfile prepare")
                }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, id)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw fail("selectProfile step")
                }
            }
            try exec("COMMIT")
        } catch {
            _ = try? exec("ROLLBACK")
            throw error
        }
    }

    public func selectedProfile() throws -> ProfileRecord? { try listProfiles().first(where: { $0.isSelected }) }

    // MARK: - Settings

    public func getSetting(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM settings WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        if sqlite3_step(stmt) == SQLITE_ROW { return columnString(stmt, 0) }
        return nil
    }

    public func setSetting(_ key: String, _ value: String) throws {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", -1, &stmt, nil) == SQLITE_OK else { throw fail("setSetting prepare") }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key); bindText(stmt, 2, value)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw fail("setSetting step") }
    }

    public func deleteSetting(_ key: String) throws {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM settings WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else { throw fail("deleteSetting prepare") }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw fail("deleteSetting step") }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }
    private func bindOptional(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { bindText(stmt, index, value) } else { sqlite3_bind_null(stmt, index) }
    }
}

/// Typed small settings the UI reads/writes. Defaults are the product defaults.
public final class SettingsStore: @unchecked Sendable {
    private let db: MaClashDatabase
    public init(database: MaClashDatabase) { self.db = database }

    public var mixedPort: Int {
        get {
            let value = Int(db.getSetting("mixedPort") ?? "") ?? 7890
            return (1...65535).contains(value) ? value : 7890
        }
        set { try? db.setSetting("mixedPort", String(newValue)) }
    }
    public var mode: String {
        get { db.getSetting("mode") ?? "rule" }
        set { try? db.setSetting("mode", newValue) }
    }
    public var defaultNode: String? {
        get {
            guard let raw = db.getSetting("defaultNode"), !raw.isEmpty else { return nil }
            return raw
        }
        set {
            if let newValue, !newValue.isEmpty {
                try? db.setSetting("defaultNode", newValue)
            } else {
                try? db.deleteSetting("defaultNode")
            }
        }
    }
    public var systemProxyEnabled: Bool {
        get { db.getSetting("systemProxyEnabled") == "1" }
        set { try? db.setSetting("systemProxyEnabled", newValue ? "1" : "0") }
    }
}
