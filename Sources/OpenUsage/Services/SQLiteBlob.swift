import Foundation
import SQLite3

/// One BLOB opened for reading in place, a range at a time. The `sqlite3` tool behind
/// `SQLiteCLIAccessor` can only return a whole value, so looking at a few bytes of a very large one
/// would mean loading all of it.
struct SQLiteBlob {
    let count: Int
    private let connection: OpaquePointer
    private let handle: OpaquePointer

    /// Opens `column` of the row with `rowID`, passes it to `body`, and closes it again. The blob must
    /// not be used after `body` returns.
    static func read<Result>(
        path: String,
        table: String,
        column: String,
        rowID: Int64,
        _ body: (SQLiteBlob) throws -> Result
    ) throws -> Result {
        let blob: SQLiteBlob
        do {
            blob = try SQLiteBlob(path: path, table: table, column: column, rowID: rowID, mode: .readOnly)
        } catch {
            // As in `SQLiteCLIAccessor`: a WAL-mode database whose -shm file cannot be opened read-only
            // needs a connection that may set it up. A genuine error fails the same way again.
            blob = try SQLiteBlob(path: path, table: table, column: column, rowID: rowID, mode: .queryOnly)
        }
        defer {
            sqlite3_blob_close(blob.handle)
            sqlite3_close(blob.connection)
        }
        return try body(blob)
    }

    func bytes(in range: Range<Int>) throws -> [UInt8] {
        guard !range.isEmpty else { return [] }
        var status = SQLITE_OK
        let bytes = [UInt8](unsafeUninitializedCapacity: range.count) { buffer, initializedCount in
            status = sqlite3_blob_read(handle, buffer.baseAddress, Int32(range.count), Int32(range.lowerBound))
            initializedCount = status == SQLITE_OK ? range.count : 0
        }
        guard status == SQLITE_OK else { throw Self.error(from: connection) }
        return bytes
    }

    private enum OpenMode {
        case readOnly, queryOnly
    }

    private init(path: String, table: String, column: String, rowID: Int64, mode: OpenMode) throws {
        var connection: OpaquePointer?
        var handle: OpaquePointer?
        let flags = mode == .readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        var status = sqlite3_open_v2(expandHome(path), &connection, flags, nil)
        if status == SQLITE_OK {
            status = sqlite3_busy_timeout(connection, 1_000)
        }
        if status == SQLITE_OK {
            // In KiB. The default cache holds 2,000 pages, which can take 64 MB for a single blob.
            var pragmas = "PRAGMA cache_size = -2000;"
            if mode == .queryOnly { pragmas += "PRAGMA query_only = ON;" }
            status = sqlite3_exec(connection, pragmas, nil, nil, nil)
        }
        if status == SQLITE_OK {
            status = sqlite3_blob_open(connection, "main", table, column, rowID, 0, &handle)
        }
        guard status == SQLITE_OK, let connection, let handle else {
            let error = Self.error(from: connection)
            sqlite3_close(connection)
            throw error
        }
        self.connection = connection
        self.handle = handle
        count = Int(sqlite3_blob_bytes(handle))
    }

    private static func error(from connection: OpaquePointer?) -> SQLiteError {
        .queryFailed(connection.map { String(cString: sqlite3_errmsg($0)) } ?? "")
    }
}
