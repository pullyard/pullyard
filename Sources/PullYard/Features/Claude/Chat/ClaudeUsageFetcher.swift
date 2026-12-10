import CryptoKit
import Foundation
import Security

@MainActor
enum ClaudeUsageFetcher {
    private static var lastAttempt: [String: Date] = [:]
    private static var inFlight: Set<String> = []
    static let minInterval: TimeInterval = 120

    static func refresh(configDir: String?, force: Bool = false) {
        let key = ClaudeUsageStore.key(configDir)
        if ClaudeProfiles.shared.profile(configDir: configDir)?.endpoint != nil { return }
        guard !inFlight.contains(key) else { return }
        if !force, let last = lastAttempt[key], Date().timeIntervalSince(last) < minInterval { return }
        lastAttempt[key] = Date()
        inFlight.insert(key)
        Task.detached(priority: .utility) {
            let windows = await fetch(configDir: configDir)
            await MainActor.run {
                inFlight.remove(key)
                guard let windows else { return }
                let store = ClaudeUsageStore.shared
                let note = store.byAccount[key]?.overageNote
                let reached = windows.contains { $0.utilization >= 1 }
                store.record(windows: windows, overageNote: reached ? "Limit reached" : (note == "Limit reached" ? nil : note), configDir: configDir)
            }
        }
    }

    nonisolated static func fetch(configDir: String?) async -> [RateWindow]? {
        guard let token = accessToken(configDir: configDir),
              let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parse(data)
    }

    nonisolated static func parse(_ data: Data) -> [RateWindow]? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let windows = body.compactMap { key, value -> RateWindow? in
            guard key == "five_hour" || key.hasPrefix("seven_day"),
                  let w = value as? [String: Any],
                  let pct = (w["utilization"] as? NSNumber)?.doubleValue else { return nil }
            let resets = (w["resets_at"] as? String).flatMap { iso.date(from: $0) ?? plain.date(from: $0) }
            return RateWindow(key: key, utilization: pct / 100, resetsAt: resets)
        }
        return windows.isEmpty ? nil : windows
    }

    nonisolated private static func accessToken(configDir: String?) -> String? {
        if let data = keychainCredentials(configDir: configDir), let token = token(in: data) { return token }
        let dir = configDir ?? (NSHomeDirectory() + "/.claude")
        if let data = FileManager.default.contents(atPath: dir + "/.credentials.json"), let token = token(in: data) { return token }
        return nil
    }

    nonisolated private static func token(in data: Data) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = body["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        if let expires = (oauth["expiresAt"] as? NSNumber)?.doubleValue, expires / 1000 < Date().timeIntervalSince1970 { return nil }
        return token
    }

    nonisolated private static func keychainCredentials(configDir: String?) -> Data? {
        var service = "Claude Code-credentials"
        if let configDir {
            let digest = SHA256.hash(data: Data(configDir.utf8)).map { String(format: "%02x", $0) }.joined()
            service += "-" + digest.prefix(8)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Data(trimmed.utf8)
    }
}
