import AppKit
import SwiftUI

struct CIFixRequest: Identifiable {
    let id = UUID()
    var focus: String?
    var log: String?
}

enum FixOutcome: Codable, Equatable {
    case landed(oid: String, at: Date)
    case failed(oid: String, count: Int?)

    var oid: String {
        switch self {
        case .landed(let oid, _), .failed(let oid, _): return oid
        }
    }
}

struct CIFixLaunch: Codable, Equatable {
    var tabID: UUID?
    let target: ClaudeTarget
    let headOid: String
    let at: Date
    var sessionId: String? = nil
    var outcome: FixOutcome? = nil

    func judged(head: String, ci: String, failed: Int?, now: Date = Date()) -> CIFixLaunch? {
        guard !head.isEmpty, !headOid.isEmpty, head != headOid else { return nil }
        if case .landed = outcome { return nil }
        var next = self
        if ci == "SUCCESS" {
            next.outcome = .landed(oid: head, at: now)
        } else if ActivityTracker.failing.contains(ci) {
            if case .failed(let oid, let count)? = outcome, oid == head, failed == nil || failed == count { return nil }
            let known: Int? = {
                if case .failed(let oid, let count)? = outcome, oid == head { return failed ?? count }
                return failed
            }()
            next.outcome = .failed(oid: head, count: known)
        } else {
            return nil
        }
        return next
    }
}

extension ClaudeTarget: Codable {}

enum AgentFixStore {
    static func key(_ kind: String) -> String { "agentFix.\(kind)" }

    static func load(_ kind: String) -> [ItemRef: CIFixLaunch] {
        guard let data = UserDefaults.standard.data(forKey: key(kind)),
              let raw = try? JSONDecoder().decode([String: CIFixLaunch].self, from: data) else { return [:] }
        let cutoff = Date().addingTimeInterval(-3 * 86_400)
        var out: [ItemRef: CIFixLaunch] = [:]
        for (name, launch) in raw where launch.at > cutoff {
            guard let hash = name.lastIndex(of: "#"), let repo = RepoRef(full: String(name[..<hash])), let number = Int(name[name.index(after: hash)...]) else { continue }
            out[ItemRef(repo: repo, number: number)] = launch
        }
        return out
    }

    static func save(_ kind: String, _ launches: [ItemRef: CIFixLaunch]) {
        let raw = Dictionary(launches.map { ($0.key.title, $0.value) }, uniquingKeysWith: { a, _ in a })
        if let data = try? JSONEncoder().encode(raw) { UserDefaults.standard.set(data, forKey: key(kind)) }
    }
}

extension ClaudeWorkspace {
    func fixLaunch(for ref: ItemRef) -> CIFixLaunch? {
        [ciFixes[ref], prFixes[ref]].compactMap { $0 }.max { $0.at < $1.at }
    }

    func fixTab(_ launch: CIFixLaunch) -> ClaudeTab? {
        if let id = launch.tabID, let tab = tabs.first(where: { $0.id == id }) { return tab }
        if let sid = launch.sessionId, !sid.isEmpty { return tabs.first { $0.sessionId == sid } }
        return nil
    }

    func evaluateFix(_ ref: ItemRef, head: String?, ci: String?, failed: Int?) {
        guard let head, let ci else { return }
        var landed: String?
        if let launch = ciFixes[ref] {
            let next = adopt(launch.judged(head: head, ci: ci, failed: failed) ?? launch)
            if next != launch {
                if next.outcome != nil { FirstRunProgress.markAgentFix() }
                if case .landed(let oid, _)? = next.outcome { landed = oid }
                ciFixes[ref] = next
            }
        }
        if let launch = prFixes[ref] {
            let next = adopt(launch.judged(head: head, ci: ci, failed: failed) ?? launch)
            if next != launch {
                if next.outcome != nil { FirstRunProgress.markAgentFix() }
                if case .landed(let oid, _)? = next.outcome { landed = oid }
                prFixes[ref] = next
            }
        }
        if let landed { fairWinds(ref, oid: landed) }
    }

    private func adopt(_ launch: CIFixLaunch) -> CIFixLaunch {
        guard launch.sessionId?.isEmpty ?? true, let tab = fixTab(launch), !tab.sessionId.isEmpty else { return launch }
        var next = launch
        next.sessionId = tab.sessionId
        return next
    }

    private func fairWinds(_ ref: ItemRef, oid: String) {
        guard let app = ActivityNotifier.shared.app else { return }
        let label = ActivityNotifier.shared.label(ref)
        let title = "Agent’s fix is green · \(label)"
        let body = "Checks passed on \(oid.prefix(7))"
        let url = (app.myPRs + app.reviewRequests).first { $0.ref == ref }?.url ?? "https://github.com/\(ref.repo.full)/pull/\(ref.number)"
        Harbor.shared.fixLanded(ref, url: url, oid: oid)
        if NSApp.isActive, app.mainWindowVisible {
            if !app.isFront(ref) {
                app.showToast(title, kind: .fixLanded, detail: body, action: ToastAction(title: "Open") { [weak app] in app?.open(.pr(ref)) })
            }
            StarAsk.offer(after: app)
            HarborBell.ring()
            return
        }
        guard NotifyKind.agentFinished.enabled else { return }
        let target = ActivityTarget(url: url, repo: ref.repo.full, number: ref.number, account: app.cacheAccount)
        ActivityNotifier.shared.postMoment(identifier: "fix|\(ref.title)|\(oid)", title: title, body: body, target: target, passive: false)
        HarborBell.ring()
    }
}

struct AgentTurnSummary: Equatable {
    var pushed = false
    var opened: Int?

    static func scan(_ items: [ChatItem]) -> AgentTurnSummary {
        var out = AgentTurnSummary()
        let start = items.lastIndex { if case .user = $0 { return true } else { return false } } ?? -1
        for item in items[(start + 1)...] {
            guard case .tool(let call) = item, call.name == "Bash", call.status == .done,
                  let command = call.input["command"] as? String else { continue }
            if command.contains("gh pr create"), let number = pullNumber(call.resultText) { out.opened = number }
            if command.contains("git push") { out.pushed = true }
        }
        return out
    }

    static func pullNumber(_ text: String?) -> Int? {
        guard let text, let range = text.range(of: #"/pull/(\d+)"#, options: .regularExpression) else { return nil }
        return Int(text[range].dropFirst("/pull/".count))
    }
}
