import XCTest
@testable import OpenUsage

final class CredentialSystemClientIntegrityTests: XCTestCase {
    func testReadTextIfPresentReturnsNilOnlyForMissingFile() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.missing.\(UUID().uuidString)")
        XCTAssertNil(try LocalTextFileAccessor().readTextIfPresent(missing.path))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.directory.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try LocalTextFileAccessor().readTextIfPresent(directory.path))
    }

    func testSQLiteQueryDoesNotLaunchForMissingDatabase() throws {
        let runner = CredentialCountingProcessRunner()
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.missing.\(UUID().uuidString).sqlite")

        XCTAssertNil(
            try SQLiteCLIAccessor(processRunner: runner)
                .queryValue(path: path.path, sql: "SELECT value FROM ItemTable LIMIT 1")
        )
        XCTAssertEqual(runner.callCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testSQLiteQueryOpensExistingDatabaseReadOnly() throws {
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.existing.\(UUID().uuidString).sqlite")
        try Data().write(to: database)
        defer { try? FileManager.default.removeItem(at: database) }
        let runner = CredentialCountingProcessRunner()

        XCTAssertNil(
            try SQLiteCLIAccessor(processRunner: runner)
                .queryValue(path: database.path, sql: "SELECT value FROM ItemTable LIMIT 1")
        )
        XCTAssertEqual(runner.callCount, 1)
        XCTAssertTrue(runner.lastArguments.contains("-readonly"))
    }

    func testSQLiteQueryRetriesWALOpenFailureWithQueryOnlyConnection() throws {
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.wal.\(UUID().uuidString).sqlite")
        try Data().write(to: database)
        defer { try? FileManager.default.removeItem(at: database) }
        let runner = CredentialCountingProcessRunner()
        runner.readOnlyOpenFails = true

        XCTAssertNil(
            try SQLiteCLIAccessor(processRunner: runner)
                .queryValue(path: database.path, sql: "SELECT value FROM ItemTable LIMIT 1")
        )
        XCTAssertEqual(runner.callCount, 2)
        XCTAssertFalse(runner.lastArguments.contains("-readonly"))
        XCTAssertTrue(runner.lastArguments.contains("PRAGMA query_only = ON"))
    }
}

private final class CredentialCountingProcessRunner: ProcessRunning, @unchecked Sendable {
    private(set) var callCount = 0
    private(set) var lastArguments: [String] = []
    /// Fails every `-readonly` invocation the way sqlite3 does on a WAL database with an unreadable -shm.
    var readOnlyOpenFails = false

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        callCount += 1
        lastArguments = arguments
        if readOnlyOpenFails, arguments.contains("-readonly") {
            return ProcessResult(exitCode: 1, stdout: "", stderr: "Error: unable to open database file (14)")
        }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}
