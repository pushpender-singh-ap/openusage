import Foundation
import SQLite3

protocol SQLiteReading: Sendable {
    /// Opens the database at `path`, passes the connection to `body`, and closes it again. `body` can run
    /// twice, and must not keep the connection.
    func read<Result>(path: String, _ body: (SQLiteConnection) throws -> Result) throws -> Result
}

/// Reads other apps' databases inside this process, without changing them. `SQLiteCLIAccessor` starts the
/// `sqlite3` tool for every query, which takes far longer than a small query itself.
struct SQLiteReader: SQLiteReading {
    private enum OpenMode {
        case readOnly, queryOnly
    }

    func read<Result>(path: String, _ body: (SQLiteConnection) throws -> Result) throws -> Result {
        do {
            return try read(path: path, mode: .readOnly, body)
        } catch is SQLiteError {
            // As in `SQLiteCLIAccessor`: a WAL-mode database whose -shm file cannot be opened read-only
            // needs a connection that may set it up. A genuine error fails the same way again.
            return try read(path: path, mode: .queryOnly, body)
        }
    }

    private func read<Result>(
        path: String, mode: OpenMode, _ body: (SQLiteConnection) throws -> Result
    ) throws -> Result {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        let flags = mode == .readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let status = sqlite3_open_v2(expandHome(path), &handle, flags, nil)
        guard let handle else { throw SQLiteError.queryFailed(String(cString: sqlite3_errstr(status))) }

        let connection = SQLiteConnection(handle: handle)
        // In KiB. The default cache holds 2,000 pages, which can take 64 MB for a single large value.
        var pragmas = "PRAGMA cache_size = -2000;"
        if mode == .queryOnly { pragmas += "PRAGMA query_only = ON;" }
        guard status == SQLITE_OK,
              sqlite3_busy_timeout(handle, 1_000) == SQLITE_OK,
              sqlite3_exec(handle, pragmas, nil, nil, nil) == SQLITE_OK
        else { throw connection.error }
        return try body(connection)
    }
}

struct SQLiteConnection {
    let handle: OpaquePointer

    /// Passes the rows of a query to `body` one at a time, so that they are never all in memory.
    func forEachRow(of sql: String, _ body: (SQLiteRow) throws -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try body(SQLiteRow(statement: statement))
            case SQLITE_DONE: return
            default: throw error
            }
        }
    }

    /// Describes the last call on this connection that failed.
    var error: SQLiteError { .queryFailed(String(cString: sqlite3_errmsg(handle))) }
}

/// The row that a query is on. It must not be kept, because the next row takes its place.
struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func int(at column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }

    /// Nil for a null value.
    func bytes(at column: Int32) -> [UInt8]? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let start = sqlite3_column_blob(statement, column) // Nil for an empty value.
        return [UInt8](UnsafeRawBufferPointer(start: start, count: Int(sqlite3_column_bytes(statement, column))))
    }
}
