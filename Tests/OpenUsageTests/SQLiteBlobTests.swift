import XCTest
@testable import OpenUsage

final class SQLiteBlobTests: XCTestCase {
    func testReadsRangesOfABlob() throws {
        let path = try makeDatabase(sql: "INSERT INTO t (id, data) VALUES (7, X'00112233445566')")

        let ranges = try readBlob(path: path) { blob in
            XCTAssertEqual(blob.count, 7)
            return [try blob.bytes(in: 2..<5), try blob.bytes(in: 0..<1), try blob.bytes(in: 7..<7)]
        }
        XCTAssertEqual(ranges, [[0x22, 0x33, 0x44], [0x00], []])
    }

    func testMissingRowFails() throws {
        let path = try makeDatabase(sql: "")

        XCTAssertThrowsError(try readBlob(path: path) { $0.count }) { error in
            XCTAssertEqual(error as? SQLiteError, .queryFailed("no such rowid: 7"))
        }
    }

    private func readBlob<Result>(path: String, _ body: (SQLiteBlob) throws -> Result) throws -> Result {
        try SQLiteReader().read(path: path) {
            try SQLiteBlob.read(from: $0, table: "t", column: "data", rowID: 7, body)
        }
    }

    private func makeDatabase(sql: String) throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        try SQLiteCLIAccessor().execute(path: path, sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, data BLOB); \(sql)")
        return path
    }
}
