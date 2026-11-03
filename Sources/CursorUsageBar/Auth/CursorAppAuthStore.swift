import Foundation
import SQLite3

// Modelled on CodexBar's `CursorAppAuthStore`
// (steipete/CodexBar, Sources/CodexBarCore/Providers/Cursor/CursorAppAuth.swift).

/// Reads `cursorAuth/accessToken` from Cursor's VS Code state database, read-only.
struct CursorAppAuthStore {
    static var defaultDBPath: String {
        "\(NSHomeDirectory())/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
    }

    let dbPath: String

    init(dbPath: String = CursorAppAuthStore.defaultDBPath) {
        self.dbPath = dbPath
    }

    /// The stored value (possibly encrypted), or nil if Cursor has no saved login.
    func accessToken() throws -> String? {
        guard FileManager.default.fileExists(atPath: dbPath) else { throw CursorAuthError.databaseNotFound }
        do {
            return try accessToken(immutable: false)
        } catch let failure as SQLiteReadFailure {
            // An idle WAL database can keep WAL mode in its header after both sidecars are gone, which
            // makes a plain read-only open fail. Immutable mode reads the main file without recreating
            // sidecars. Never use it while a WAL exists: that would ignore live, uncheckpointed state.
            guard failure.code == SQLITE_CANTOPEN, walSidecarsAreMissing else {
                throw CursorAuthError.database(failure.message)
            }
            do {
                return try accessToken(immutable: true)
            } catch let fallback as SQLiteReadFailure {
                throw CursorAuthError.database(fallback.message)
            }
        }
    }

    private func accessToken(immutable: Bool) throws -> String? {
        var db: OpaquePointer?
        let url = URL(fileURLWithPath: dbPath, isDirectory: false).absoluteURL
        let filename = immutable ? "\(url.absoluteString)?immutable=1" : dbPath
        let flags = immutable ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI : SQLITE_OPEN_READONLY
        let openResult = sqlite3_open_v2(filename, &db, flags, nil)
        guard openResult == SQLITE_OK else {
            let failure = Self.failure(db: db, resultCode: openResult)
            sqlite3_close(db)
            throw failure
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)

        var stmt: OpaquePointer?
        let query = "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken' LIMIT 1;"
        let prepareResult = sqlite3_prepare_v2(db, query, -1, &stmt, nil)
        guard prepareResult == SQLITE_OK else { throw Self.failure(db: db, resultCode: prepareResult) }
        defer { sqlite3_finalize(stmt) }

        let stepResult = sqlite3_step(stmt)
        guard stepResult == SQLITE_ROW else {
            if stepResult == SQLITE_DONE { return nil }
            throw Self.failure(db: db, resultCode: stepResult)
        }
        return Self.decodeValue(stmt: stmt, index: 0)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n\r\t"))
    }

    /// VS Code state values are usually TEXT, but can be stored as a BLOB (UTF-8 or UTF-16LE).
    static func decodeValue(stmt: OpaquePointer?, index: Int32) -> String? {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_TEXT:
            guard let c = sqlite3_column_text(stmt, index) else { return nil }
            return String(cString: c)
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
            return decodeBlob(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, index))))
        default:
            return nil
        }
    }

    static func decodeBlob(_ data: Data) -> String? {
        // ASCII UTF-16LE is also valid UTF-8 with NULs, so check for it before the UTF-8 fallback.
        if data.count.isMultiple(of: 2),
           stride(from: 0, to: data.count, by: 2).allSatisfy({ (1..<128).contains(data[$0]) && data[$0 + 1] == 0 }),
           let decoded = String(data: data, encoding: .utf16LittleEndian),
           !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return decoded
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16LittleEndian)
    }

    private var walSidecarsAreMissing: Bool {
        !FileManager.default.fileExists(atPath: dbPath + "-wal") && !FileManager.default.fileExists(atPath: dbPath + "-shm")
    }

    private static func failure(db: OpaquePointer?, resultCode: Int32) -> SQLiteReadFailure {
        SQLiteReadFailure(code: db.map(sqlite3_errcode) ?? resultCode,
                          message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error")
    }

    private struct SQLiteReadFailure: Error {
        let code: Int32
        let message: String
    }
}
