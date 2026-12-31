import SQLite3
import XCTest
@testable import OpenUsage

final class SQLiteReaderTests: XCTestCase {
    private let reader = SQLiteReader()

    func testPassesEachRowInOrder() throws {
        let path = try makeDatabase("INSERT INTO t (id, data) VALUES (3, NULL), (-1, X'00FF'), (2, X'')")

        var rows: [(id: Int, data: [UInt8]?)] = []
        try reader.read(path: path) { database in
            try database.forEachRow(of: "SELECT id, data FROM t ORDER BY id") { row in
                rows.append((row.int(at: 0), row.bytes(at: 1)))
            }
        }
        XCTAssertEqual(rows.map(\.id), [-1, 2, 3])
        XCTAssertEqual(rows.map(\.data), [[0x00, 0xFF], [], nil])
    }

    func testMissingDatabaseFailsAndIsNotCreated() throws {
        let path = temporaryPath()
        XCTAssertThrowsError(try count(path)) {
            XCTAssertEqual($0 as? SQLiteError, .queryFailed("unable to open database file"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testFailuresSayWhy() throws {
        let path = try makeDatabase()
        XCTAssertThrowsError(try count(path, table: "missing")) {
            XCTAssertEqual($0 as? SQLiteError, .queryFailed("no such table: missing"))
        }
        try Data(repeating: 0x20, count: 4_096).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try count(path)) {
            XCTAssertEqual($0 as? SQLiteError, .queryFailed("file is not a database"))
        }
    }

    func testCannotChangeTheDatabase() throws {
        let path = try makeDatabase("INSERT INTO t (id) VALUES (1)")
        XCTAssertThrowsError(try reader.read(path: path) { try $0.forEachRow(of: "DELETE FROM t") { _ in } })
        XCTAssertEqual(try count(path), 1)
    }

    /// Antigravity keeps its databases open while it runs, with the newest rows only in the -wal file.
    func testSeesRowsThatAnotherConnectionHasOnlyInItsLog() throws {
        let path = temporaryPath()
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, """
            PRAGMA journal_mode = WAL;
            CREATE TABLE t (id INTEGER PRIMARY KEY);
            INSERT INTO t (id) VALUES (1), (2);
            """, nil, nil, nil), SQLITE_OK)

        XCTAssertEqual(try count(path), 2)
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO t (id) VALUES (3)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try count(path), 3)
    }

    private func count(_ path: String, table: String = "t") throws -> Int {
        try reader.read(path: path) { database in
            var count = 0
            try database.forEachRow(of: "SELECT count(*) FROM \(table)") { count = $0.int(at: 0) }
            return count
        }
    }

    private func makeDatabase(_ sql: String = "") throws -> String {
        let path = temporaryPath()
        try SQLiteCLIAccessor().execute(path: path, sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, data BLOB); \(sql)")
        return path
    }

    private func temporaryPath() -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        addTeardownBlock {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        return path
    }
}
