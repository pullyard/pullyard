import Darwin
import Foundation

/// A Unix socket next to the stack notes that lets the `pullyard-mcp` helper ask the running
/// PullYard app for live data (Jira) without ever seeing a token. One JSON line in, one JSON
/// line out, one connection per call. The socket is mode 0600, so only this macOS user reaches it.
public enum AgentSocket {
    /// Lets a development build run next to the installed app without taking over its socket.
    public static let pathOverrideKey = "PULLYARD_AGENT_SOCKET"

    public static var path: String {
        if let custom = ProcessInfo.processInfo.environment[pathOverrideKey], custom.hasPrefix("/") { return custom }
        return StackNotesFile.defaultFile.deletingLastPathComponent().appendingPathComponent("agent.sock").path
    }

    static let maxMessage = 4 << 20

    public static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    /// Sends one request to the app and waits for its reply. Nil when the app isn't running
    /// or doesn't answer within `timeout` seconds.
    public static func call(_ message: [String: Any], path: String = AgentSocket.path, timeout: Int = 90) -> [String: Any]? {
        guard var addr = address(path), let payload = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        configure(fd, timeout: timeout)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0, writeAll(fd, payload + Data("\n".utf8)), let line = readLine(fd) else { return nil }
        return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    public static func isServed(_ path: String) -> Bool {
        guard var addr = address(path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    public static func configure(_ fd: Int32, timeout: Int) {
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = write(fd, base + sent, raw.count - sent)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
    }

    /// Reads up to the first newline. Nil on timeout, close before a newline, or an oversized message.
    public static func readLine(_ fd: Int32) -> Data? {
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count <= maxMessage {
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            if let nl = buffer[0..<n].firstIndex(of: 0x0A) {
                out.append(contentsOf: buffer[0..<nl])
                return out
            }
            out.append(contentsOf: buffer[0..<n])
        }
        return nil
    }
}
