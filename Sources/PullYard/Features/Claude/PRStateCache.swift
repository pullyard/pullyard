import Foundation
import Observation

@Observable
@MainActor
final class PRStateCache {
    static let shared = PRStateCache()

    private static let storeKey = "claude.prStates"
    private static let openTTL: TimeInterval = 300
    private static let closedTTL: TimeInterval = 1800
    private static let batchSize = 40

    private(set) var states: [String: VisualState]
    @ObservationIgnored private var fetchedAt: [String: Date] = [:]
    @ObservationIgnored private var wanted: Set<String> = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?

    private init() {
        let stored = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
        states = stored.compactMapValues(Self.decode)
    }

    func state(for url: String?) -> VisualState? {
        url.flatMap { states[$0] }
    }

    func want(_ url: String, api: GitHubAPI?) {
        guard let api, isStale(url) else { return }
        wanted.insert(url)
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            await self?.flush(api: api)
        }
    }

    private func isStale(_ url: String) -> Bool {
        guard let at = fetchedAt[url] else { return true }
        switch states[url] {
        case .merged?: return false
        case .closed?: return Date().timeIntervalSince(at) > Self.closedTTL
        default: return Date().timeIntervalSince(at) > Self.openTTL
        }
    }

    private func flush(api: GitHubAPI) async {
        let urls = Array(wanted)
        wanted.removeAll()
        flushTask = nil
        let now = Date()
        for url in urls { fetchedAt[url] = now }
        for start in stride(from: 0, to: urls.count, by: Self.batchSize) {
            let batch = Array(urls[start..<min(start + Self.batchSize, urls.count)])
            guard let found = try? await api.pullRequestStates(urls: batch) else {
                for url in batch { fetchedAt[url] = nil }
                continue
            }
            var next = states
            for (url, state) in found where next[url] != state { next[url] = state }
            if next != states { states = next }
        }
        UserDefaults.standard.set(states.mapValues(Self.encode), forKey: Self.storeKey)
    }

    private static func encode(_ state: VisualState) -> String {
        switch state {
        case .draft: return "draft"
        case .merged: return "merged"
        case .closed: return "closed"
        default: return "open"
        }
    }

    private static func decode(_ raw: String) -> VisualState? {
        switch raw {
        case "open": return .open
        case "draft": return .draft
        case "merged": return .merged
        case "closed": return .closed
        default: return nil
        }
    }
}
