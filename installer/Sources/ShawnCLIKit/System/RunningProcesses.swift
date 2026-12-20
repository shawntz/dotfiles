import Darwin
import Foundation

/// One line of `ps`.
struct ProcessEntry: Equatable, Sendable {
    var pid: Int32
    var parent: Int32
    /// The whole command line.
    var command: String
}

/// Looks at and signals processes `shawn` did not necessarily start. Tests substitute a fake.
protocol ProcessInspecting: Sendable {
    /// Every process of this user.
    func all() async -> [ProcessEntry]
    /// The memory the process is charged for, as Activity Monitor shows it. Nil when it is gone or not ours.
    func memory(of pid: Int32) -> Int64?
    func isRunning(_ pid: Int32) -> Bool
    /// False when there was nothing to signal.
    func signal(_ pid: Int32, _ number: Int32) -> Bool
    /// Whether something on this Mac accepts connections on `port`.
    func isListening(port: Int) -> Bool
}

struct SystemProcesses: ProcessInspecting {
    let launcher: any ProcessLaunching

    func all() async -> [ProcessEntry] {
        // -ww: no line is cut short. A model's name can be at the end of a long one.
        let result = await launcher.capture(ProcessRequest("/bin/ps", ["-xww", "-o", "pid=,ppid=,command="], environment: ["LC_ALL": "C"], timeout: 10))
        return Self.parse(result.stdout)
    }

    static func parse(_ text: String) -> [ProcessEntry] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), let parent = Int32(parts[1]) else { return nil }
            return ProcessEntry(pid: pid, parent: parent, command: parts[2].trimmingCharacters(in: .whitespaces))
        }
    }

    func memory(of pid: Int32) -> Int64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? Int64(usage.ri_phys_footprint) : nil
    }

    func isRunning(_ pid: Int32) -> Bool {
        // A child that has ended stays a zombie until somebody collects it, and kill(2) still finds it.
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    func signal(_ pid: Int32, _ number: Int32) -> Bool {
        pid > 1 && kill(pid, number) == 0
    }

    func isListening(port: Int) -> Bool {
        guard let port = in_port_t(exactly: port) else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}
