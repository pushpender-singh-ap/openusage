import Darwin
import Foundation

struct RunningProcess: Sendable, Equatable {
    var pid: Int32
    /// Its executable and arguments, joined by spaces.
    var command: String
}

protocol ProcessInspecting: Sendable {
    /// The user's own processes, in the order of their process IDs.
    func runningProcesses() throws -> [RunningProcess]
    /// The TCP ports a process is listening on, in ascending order.
    func listeningPorts(of pid: Int32) throws -> [Int]
}

/// Asks the kernel directly. `ps` and `lsof` give the same answers, but starting them takes far longer.
struct SystemProcessInspector: ProcessInspecting {
    func runningProcesses() throws -> [RunningProcess] {
        var buffer = [UInt8](repeating: 0, count: Int(ARG_MAX))
        return try processIDs().sorted().compactMap { pid in
            command(of: pid, buffer: &buffer).map { RunningProcess(pid: pid, command: $0) }
        }
    }

    func listeningPorts(of pid: Int32) throws -> [Int] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else {
            if errno == ESRCH { return [] } // It has just quit.
            throw Self.currentError()
        }
        // It can open more files before the second call, so leave some room.
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / MemoryLayout<proc_fdinfo>.stride + 32)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * MemoryLayout<proc_fdinfo>.stride))

        var ports: Set<Int> = []
        for file in files.prefix(Int(max(0, used)) / MemoryLayout<proc_fdinfo>.stride)
        where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  socket.psi.soi_kind == SOCKINFO_TCP,
                  socket.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN
            else { continue }
            let port = socket.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport
            ports.insert(Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: port))))
        }
        return ports.sorted()
    }

    private func processIDs() throws -> [Int32] {
        let kind = UInt32(PROC_UID_ONLY)
        let needed = proc_listpids(kind, geteuid(), nil, 0)
        guard needed > 0 else { throw Self.currentError() }
        // More processes can start before the second call, so leave some room.
        var pids = [Int32](repeating: 0, count: Int(needed) / MemoryLayout<Int32>.stride + 32)
        let used = proc_listpids(kind, geteuid(), &pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        guard used > 0 else { throw Self.currentError() }
        return Array(pids.prefix(Int(used) / MemoryLayout<Int32>.stride))
    }

    /// Nil for a process that has just quit. The kernel returns the number of arguments, the executable's
    /// path, some padding, and then each argument followed by a zero byte. The process's environment comes
    /// next and is not looked at.
    private func command(of pid: Int32, buffer: inout [UInt8]) -> String? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&name, UInt32(name.count), &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        return buffer[MemoryLayout<Int32>.size..<size]
            .drop { $0 != 0 }
            .drop { $0 == 0 }
            .split(separator: 0, maxSplits: count, omittingEmptySubsequences: false)
            .prefix(count)
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: " ")
    }

    private static func currentError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
