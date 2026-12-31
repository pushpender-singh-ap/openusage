import XCTest
@testable import OpenUsage

final class SQLiteBlobTests: XCTestCase {
    func testReadsRangesOfABlob() throws {
        let path = try makeDatabase(sql: "INSERT INTO t (id, data) VALUES (7, X'00112233445566')")

        let ranges = try SQLiteBlob.read(path: path, table: "t", column: "data", rowID: 7) { blob in
            XCTAssertEqual(blob.count, 7)
            return [try blob.bytes(in: 2..<5), try blob.bytes(in: 0..<1), try blob.bytes(in: 7..<7)]
        }
        XCTAssertEqual(ranges, [[0x22, 0x33, 0x44], [0x00], []])
    }

    func testMissingRowFails() throws {
        let path = try makeDatabase(sql: "")

        XCTAssertThrowsError(
            try SQLiteBlob.read(path: path, table: "t", column: "data", rowID: 7) { $0.count }
        ) { error in
            XCTAssertEqual(error as? SQLiteError, .queryFailed("no such rowid: 7"))
        }
    }

    func testMissingDatabaseIsNotCreated() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path

        XCTAssertThrowsError(try SQLiteBlob.read(path: path, table: "t", column: "data", rowID: 7) { $0.count })
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    private func makeDatabase(sql: String) throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        try SQLiteCLIAccessor().execute(path: path, sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, data BLOB); \(sql)")
        return path
    }
}
