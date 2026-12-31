import Foundation
import SQLite3

/// One BLOB opened for reading in place, a range at a time. A query can only return a whole value, so
/// looking at a few bytes of a very large one would mean loading all of it.
struct SQLiteBlob {
    let count: Int
    private let connection: SQLiteConnection
    private let handle: OpaquePointer

    /// Opens `column` of the row with `rowID`, passes it to `body`, and closes it again. The blob must
    /// not be used after `body` returns.
    static func read<Result>(
        from connection: SQLiteConnection,
        table: String,
        column: String,
        rowID: Int64,
        _ body: (SQLiteBlob) throws -> Result
    ) throws -> Result {
        var handle: OpaquePointer?
        guard sqlite3_blob_open(connection.handle, "main", table, column, rowID, 0, &handle) == SQLITE_OK,
              let handle
        else { throw connection.error }
        defer { sqlite3_blob_close(handle) }
        return try body(SQLiteBlob(count: Int(sqlite3_blob_bytes(handle)), connection: connection, handle: handle))
    }

    func bytes(in range: Range<Int>) throws -> [UInt8] {
        guard !range.isEmpty else { return [] }
        var status = SQLITE_OK
        let bytes = [UInt8](unsafeUninitializedCapacity: range.count) { buffer, initializedCount in
            status = sqlite3_blob_read(handle, buffer.baseAddress, Int32(range.count), Int32(range.lowerBound))
            initializedCount = status == SQLITE_OK ? range.count : 0
        }
        guard status == SQLITE_OK else { throw connection.error }
        return bytes
    }
}
