import Darwin
import Foundation

/// Finds and ends an agent's processes. A pid alone can be reused, so it always goes with its start time.
enum PipelineProcess {
    struct Child: Sendable {
        let pid: pid_t
        let started: Date
    }

    static func started(_ pid: pid_t) -> Date? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }

    static func isSame(_ pid: pid_t, started date: Date) -> Bool {
        started(pid).map { abs($0.timeIntervalSince(date)) < 0.01 } ?? false
    }

    static func descendants(of root: pid_t) -> [Child] {
        guard root > 0 else { return [] }
        var children: [pid_t: [pid_t]] = [:]
        for (pid, entry) in ProcessMemory.snapshot() { children[entry.ppid, default: []].append(pid) }
        var out: [Child] = []
        var stack = children[root] ?? []
        while let pid = stack.popLast() {
            if let date = started(pid) { out.append(Child(pid: pid, started: date)) }
            stack += children[pid] ?? []
        }
        return out
    }

    static func end(_ list: [Child]) async {
        var left = list.filter { isSame($0.pid, started: $0.started) }
        guard !left.isEmpty else { return }
        for c in left { kill(c.pid, SIGTERM) }
        for _ in 0..<20 where !left.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
            left.removeAll { !isSame($0.pid, started: $0.started) }
        }
        for c in left { kill(c.pid, SIGKILL) }
    }

    /// An agent that outlived a crash of the app.
    static func endOrphan(_ pid: pid_t, started date: Date) async {
        guard isSame(pid, started: date) else { return }
        let children = await Task.detached { descendants(of: pid) }.value
        await end([Child(pid: pid, started: date)] + children)
    }

    /// Standard output of a short command; empty when it fails to start.
    static func output(_ path: String, _ args: [String], timeout: TimeInterval = 15) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [(path as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak p] in
            if p?.isRunning == true { p?.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
