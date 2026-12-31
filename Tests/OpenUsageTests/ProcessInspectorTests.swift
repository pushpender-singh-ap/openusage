import Darwin
import XCTest
@testable import OpenUsage

final class ProcessInspectorTests: XCTestCase {
    private let inspector = SystemProcessInspector()

    func testListsRunningProcessesWithTheirArguments() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        process.environment = ["OPENUSAGE_TEST": "the environment is not an argument"]
        try process.run()
        defer { process.terminate() }

        let running = try inspector.runningProcesses()
        XCTAssertEqual(running.first { $0.pid == process.processIdentifier }?.command, "/bin/sleep 60")
        XCTAssertEqual(running.map(\.pid), running.map(\.pid).sorted())
    }

    func testFindsOnlyThePortsAProcessListensOn() throws {
        let listening = try openSocket()
        let idle = try openSocket()
        defer { [listening, idle].forEach { close($0.descriptor) } }
        XCTAssertEqual(listen(listening.descriptor, 1), 0)

        let ports = try inspector.listeningPorts(of: getpid())
        XCTAssertTrue(ports.contains(listening.port))
        XCTAssertFalse(ports.contains(idle.port))
    }

    func testProcessThatHasQuitListensOnNothing() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(try inspector.listeningPorts(of: process.processIdentifier), [])
    }

    /// A TCP socket on a free port of 127.0.0.1.
    private func openSocket() throws -> (descriptor: Int32, port: Int) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard descriptor >= 0, status else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return (descriptor, Int(UInt16(bigEndian: address.sin_port)))
    }
}
