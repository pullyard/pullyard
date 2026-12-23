import AppKit
import UserNotifications

extension Notification.Name {
    static let openActivity = Notification.Name("PullYard.openActivity")
}

enum NotifyKind: String, CaseIterable, Identifiable {
    case reviewRequest, readyToMerge, ciFailed, reviewDecision, merged, agentInput, agentFinished

    var id: String { rawValue }
    var key: String { "notify." + rawValue }

    var title: String {
        switch self {
        case .reviewRequest: return "New review requests"
        case .readyToMerge: return "My pull requests ready to merge"
        case .ciFailed: return "Checks on my pull requests failed, and green again"
        case .reviewDecision: return "My pull requests approved or changes requested"
        case .merged: return "My pull requests merged"
        case .agentInput: return "Agent needs permission or an answer"
        case .agentFinished: return "Agent finished, or its fix passed checks"
        }
    }

    var isAgent: Bool { self == .agentInput || self == .agentFinished }

    var enabled: Bool {
        let defaults = UserDefaults.standard
        if let value = defaults.object(forKey: key) as? Bool { return value }
        if isAgent, let legacy = defaults.object(forKey: AgentNotifier.enabledKey) as? Bool { return legacy }
        return true
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
    }
}

struct ActivityItem: Equatable {
    let id: String
    let ref: ItemRef
    let title: String
    let updatedAt: Date
    let ciState: String?
    let reviewDecision: String?
    var nodeID: String? = nil
    var headOid: String? = nil
    var mergeable: String? = nil
    var isDraft = false
    var autoMerge = false
    var approver: String? = nil
    var createdAt: Date? = nil
    var base: String? = nil

    var isReady: Bool {
        !isDraft && reviewDecision == "APPROVED" && ciState == "SUCCESS" && mergeable != "CONFLICTING"
    }
}

extension ActivityItem {
    init(_ item: SearchItem) {
        self.init(id: item.id, ref: item.ref, title: item.title, updatedAt: item.updatedAt, ciState: item.ciState, reviewDecision: item.reviewDecision,
                  nodeID: item.nodeID, headOid: item.headRefOid, mergeable: item.mergeable, isDraft: item.isDraft ?? false,
                  autoMerge: item.autoMergeRequest != nil, approver: item.lastApproval?.nodes.first?.author?.login,
                  createdAt: item.createdAt, base: item.baseRefName)
    }
}

enum NotifyTier: String {
    case low, high, moment
}

enum ActivityEvent: Equatable {
    case reviewRequested(ActivityItem)
    case ciFailed(ActivityItem)
    case ciGreen(ActivityItem)
    case approved(ActivityItem)
    case changesRequested(ActivityItem)
    case readyToMerge(ActivityItem)

    var item: ActivityItem {
        switch self {
        case .reviewRequested(let i), .ciFailed(let i), .ciGreen(let i), .approved(let i), .changesRequested(let i), .readyToMerge(let i): return i
        }
    }

    var kind: NotifyKind {
        switch self {
        case .reviewRequested: return .reviewRequest
        case .ciFailed, .ciGreen: return .ciFailed
        case .approved, .changesRequested: return .reviewDecision
        case .readyToMerge: return .readyToMerge
        }
    }

    var key: String {
        "\(tag)|\(item.id)|\(Int(item.updatedAt.timeIntervalSince1970))"
    }

    var tag: String {
        switch self {
        case .reviewRequested: return "rr"
        case .ciFailed: return "ci"
        case .ciGreen: return "green"
        case .approved: return "approved"
        case .changesRequested: return "changes"
        case .readyToMerge: return "ready"
        }
    }

    var headline: String {
        switch self {
        case .reviewRequested: return "Review requested"
        case .ciFailed: return "Checks failed"
        case .ciGreen: return "Checks green again"
        case .approved: return "Approved"
        case .changesRequested: return "Changes requested"
        case .readyToMerge: return "Ready to merge"
        }
    }

    var body: String {
        let item = item
        switch self {
        case .readyToMerge:
            return (item.approver.map { "Approved by @\($0)" } ?? "Approved") + " · checks green"
        case .approved:
            return item.approver.map { "Approved by @\($0) · \(item.title)" } ?? item.title
        default:
            return item.title
        }
    }

    var tier: NotifyTier {
        switch self {
        case .reviewRequested, .ciFailed, .changesRequested: return .high
        case .ciGreen, .approved, .readyToMerge: return .low
        }
    }

    var passive: Bool {
        switch self {
        case .ciGreen: return true
        default: return false
        }
    }

    var category: String {
        switch self {
        case .readyToMerge: return NotifyCategory.ready
        case .ciFailed: return NotifyCategory.ciFailed
        case .reviewRequested: return NotifyCategory.review
        default: return NotifyCategory.open
        }
    }
}

enum NotifyCategory {
    static let ready = "py.ready"
    static let ciFailed = "py.ciFailed"
    static let review = "py.review"
    static let agentInput = "py.agentInput"
    static let open = "py.open"
    static let merge = "merge"
    static let fix = "fix"
    static let openAction = "open"
}

struct ActivityTracker {
    static let failing: Set<String> = ["FAILURE", "ERROR"]

    private var reviewsPrimed = false
    private var minePrimed = false
    private var reviewIDs: Set<String> = []
    private var reviewTotal = 0
    private var mine: [String: ActivityItem] = [:]
    private(set) var departed: [ActivityItem] = []

    mutating func update(reviews: [ActivityItem]?, reviewTotal total: Int, mine current: [ActivityItem]?) -> [ActivityEvent] {
        var events: [ActivityEvent] = []
        departed = []
        if let reviews {
            if reviewsPrimed {
                let fresh = reviews.filter { !reviewIDs.contains($0.id) }
                if total > reviews.count {
                    events += fresh.prefix(max(0, total - reviewTotal)).map(ActivityEvent.reviewRequested)
                } else {
                    events += fresh.map(ActivityEvent.reviewRequested)
                }
            }
            reviewIDs = Set(reviews.map(\.id))
            reviewTotal = total
            reviewsPrimed = true
        }
        if let current {
            if minePrimed {
                for item in current {
                    guard let before = mine[item.id] else { continue }
                    let failingNow = item.ciState.map(Self.failing.contains) ?? false
                    let failedBefore = Self.failing.contains(before.ciState ?? "")
                    if item.isReady, !before.isReady {
                        events.append(.readyToMerge(item))
                        continue
                    }
                    if failingNow, !failedBefore {
                        events.append(.ciFailed(item))
                    } else if item.ciState == "SUCCESS", failedBefore {
                        events.append(.ciGreen(item))
                    }
                    if item.reviewDecision != before.reviewDecision {
                        switch item.reviewDecision {
                        case "APPROVED": events.append(.approved(item))
                        case "CHANGES_REQUESTED": events.append(.changesRequested(item))
                        default: break
                        }
                    }
                }
                let ids = Set(current.map(\.id))
                departed = mine.values.filter { !ids.contains($0.id) }.sorted { $0.id < $1.id }
            }
            mine = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            minePrimed = true
        }
        return events
    }
}

struct RecentEvents {
    private(set) var keys: [String]
    let limit: Int

    init(keys: [String] = [], limit: Int = 300) {
        self.keys = Array(keys.suffix(limit))
        self.limit = limit
    }

    func contains(_ key: String) -> Bool { keys.contains(key) }

    mutating func insert(_ key: String) -> Bool {
        guard !keys.contains(key) else { return false }
        keys.append(key)
        if keys.count > limit { keys.removeFirst(keys.count - limit) }
        return true
    }
}

enum ActivityIntent: String {
    case merge, fixChecks, fixComments
}

struct ActivityTarget: Sendable {
    static let urlKey = "activity.url"
    static let repoKey = "activity.repo"
    static let numberKey = "activity.number"
    static let accountKey = "activity.account"

    let url: String
    let repo: String
    let number: Int
    let account: String?
    var intent: ActivityIntent?

    init(url: String, repo: String, number: Int, account: String?, intent: ActivityIntent? = nil) {
        self.url = url
        self.repo = repo
        self.number = number
        self.account = account
        self.intent = intent
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let url = userInfo[Self.urlKey] as? String, let repo = userInfo[Self.repoKey] as? String, let number = userInfo[Self.numberKey] as? Int else { return nil }
        self.init(url: url, repo: repo, number: number, account: userInfo[Self.accountKey] as? String)
    }

    var userInfo: [String: Any] {
        var info: [String: Any] = [Self.urlKey: url, Self.repoKey: repo, Self.numberKey: number]
        if let account { info[Self.accountKey] = account }
        return info
    }

    var ref: ItemRef? { RepoRef(full: repo).map { ItemRef(repo: $0, number: number) } }
}

@MainActor
enum SystemNotifications {
    static func deliver(identifier: String, content: UNMutableNotificationContent) {
        // The notification centre crashes a process without an app bundle, such as the tests.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UpdateNotifier.shared.install()
        if NSApp.isActive {
            switch NotificationRouter.decide(content.userInfo) {
            case .banner: break
            case .suppress: return
            case .toast(let text, let action):
                NotificationRouter.toast(text, action: action)
                return
            }
        }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }

    static func requestAccess() async -> Bool {
        UpdateNotifier.shared.install()
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    static func status() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func categories() -> Set<UNNotificationCategory> {
        let merge = UNNotificationAction(identifier: NotifyCategory.merge, title: "Merge…", options: [.foreground])
        let fix = UNNotificationAction(identifier: NotifyCategory.fix, title: "Fix with agent…", options: [.foreground])
        let open = UNNotificationAction(identifier: NotifyCategory.openAction, title: "Open", options: [.foreground])
        return [
            UNNotificationCategory(identifier: NotifyCategory.ready, actions: [merge, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotifyCategory.ciFailed, actions: [fix, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotifyCategory.review, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotifyCategory.agentInput, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotifyCategory.open, actions: [open], intentIdentifiers: []),
        ]
    }
}

@MainActor
final class ActivityNotifier {
    static let shared = ActivityNotifier()
    static let recentKey = "notify.recent"
    static let prefix = "activity-"
    static let tierKey = "py.tier"
    static let toastKey = "py.toast"

    weak var app: AppModel?
    private var tracker = ActivityTracker()
    private var scope: String?
    private var recent = RecentEvents(keys: UserDefaults.standard.stringArray(forKey: recentKey) ?? [])

    func reset() {
        tracker = ActivityTracker()
        scope = nil
    }

    func observe(account: String?, reviews: [SearchItem]?, reviewTotal: Int, mine: [SearchItem]?) {
        if scope != account {
            tracker = ActivityTracker()
            scope = account
        }
        let mineItems = mine?.filter(\.isPR).map(ActivityItem.init)
        let events = tracker.update(reviews: reviews?.filter(\.isPR).map(ActivityItem.init), reviewTotal: reviewTotal, mine: mineItems)
        let departed = tracker.departed
        var changed = false
        for event in events {
            Harbor.shared.log(event)
            guard event.kind.enabled, recent.insert(event.key) else { continue }
            changed = true
            post(event, account: account)
        }
        if changed { UserDefaults.standard.set(recent.keys, forKey: Self.recentKey) }
        if let mineItems, let app {
            for item in mineItems {
                app.claude.evaluateFix(item.ref, head: item.headOid, ci: item.ciState, failed: nil)
            }
        }
        let candidates = departed.filter { $0.nodeID != nil }
        if !candidates.isEmpty, let api = app?.api {
            Task { await confirmMerges(candidates, api: api, account: account) }
        }
    }

    private func confirmMerges(_ candidates: [ActivityItem], api: GitHubAPI, account: String?) async {
        guard let nodes = try? await api.pullRequestStates(ids: candidates.compactMap(\.nodeID)), scope == account else { return }
        for node in nodes where node.merged == true {
            guard let item = candidates.first(where: { $0.nodeID == node.id || $0.id == node.url }) else { continue }
            if let mergedAt = node.mergedAt, Date().timeIntervalSince(mergedAt) > 6 * 3600 { continue }
            let sailing = Sailing(ref: item.ref, url: item.id, title: node.title ?? item.title, base: node.baseRefName ?? item.base ?? "", openedAt: node.createdAt ?? item.createdAt, mergedAt: node.mergedAt ?? Date(), autoMerge: item.autoMerge)
            guard Harbor.shared.recordSailing(sailing) else { continue }
            let notify = NotifyKind.merged.enabled && recent.insert("merged|\(item.id)")
            if notify { UserDefaults.standard.set(recent.keys, forKey: Self.recentKey) }
            Harbor.shared.celebrate(sailing, remote: true, notify: notify, account: account)
        }
    }

    func label(_ ref: ItemRef) -> String {
        "\(ref.repo.name)\(app?.provider.numberPrefix ?? "#")\(ref.number)"
    }

    private func post(_ event: ActivityEvent, account: String?) {
        let item = event.item
        let content = UNMutableNotificationContent()
        content.title = event.headline + " · " + label(item.ref)
        content.body = event.body
        content.sound = event.passive ? nil : .default
        if event.passive { content.interruptionLevel = .passive }
        content.threadIdentifier = item.ref.repo.full
        content.categoryIdentifier = event.category
        var info = ActivityTarget(url: item.id, repo: item.ref.repo.full, number: item.ref.number, account: account).userInfo
        info[Self.tierKey] = event.tier.rawValue
        info[Self.toastKey] = content.title
        content.userInfo = info
        SystemNotifications.deliver(identifier: Self.prefix + event.key, content: content)
    }

    func postMoment(identifier: String, title: String, body: String, target: ActivityTarget, passive: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = HarborBell.enabled ? nil : .default
        if passive { content.interruptionLevel = .passive }
        content.threadIdentifier = target.repo
        content.categoryIdentifier = NotifyCategory.open
        var info = target.userInfo
        info[Self.tierKey] = NotifyTier.moment.rawValue
        info[Self.toastKey] = title
        content.userInfo = info
        SystemNotifications.deliver(identifier: Self.prefix + identifier, content: content)
    }
}

@MainActor
enum DockBadge {
    static let enabledKey = "dock.badge"
    static let agentsKey = "dock.badge.agents"

    private static var reviews = 0
    private static var agents = 0

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var includesAgents: Bool { UserDefaults.standard.object(forKey: agentsKey) as? Bool ?? true }

    static func set(reviews count: Int) {
        reviews = count
        apply()
    }

    static func set(agents count: Int) {
        agents = count
        apply()
    }

    nonisolated static func count(reviews: Int, agents: Int, enabled: Bool, includesAgents: Bool) -> Int {
        guard enabled else { return 0 }
        return max(0, reviews) + (includesAgents ? max(0, agents) : 0)
    }

    static func apply() {
        guard let app = NSApp as NSApplication? else { return }
        let total = count(reviews: reviews, agents: agents, enabled: enabled, includesAgents: includesAgents)
        let label = total > 0 ? "\(total)" : nil
        if app.dockTile.badgeLabel != label { app.dockTile.badgeLabel = label }
    }
}
