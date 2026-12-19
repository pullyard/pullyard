import AVFoundation
import AppKit
import SwiftUI

struct Sailing: Equatable {
    let ref: ItemRef
    let url: String
    let title: String
    let base: String
    let openedAt: Date?
    let mergedAt: Date
    let autoMerge: Bool
    var mine = true

    func headline(prefix: String) -> String {
        let number = "\(prefix)\(ref.number)"
        if autoMerge { return "Auto-merge landed \(number)" }
        return base.isEmpty ? "\(number) sailed" : "\(number) sailed into \(base)"
    }

    var detail: String {
        guard let age = Self.harborAge(from: openedAt, to: mergedAt) else { return title }
        return "\(title) · \(age)"
    }

    static func harborAge(from: Date?, to: Date) -> String? {
        guard let from else { return nil }
        let seconds = max(0, to.timeIntervalSince(from))
        if seconds < 3600 { return "under an hour in harbor" }
        if seconds < 86_400 { return plural(Int(seconds / 3600), "hour", "hours") + " in harbor" }
        return plural(Int(seconds / 86_400), "day", "days") + " in harbor"
    }
}

struct HarborEntry: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case newReview, approved, changesRequested, green, ready, sailed, fixLanded
    }

    let id: String
    let kind: Kind
    let url: String
    let repo: String
    let number: Int
    let at: Date

    var ref: ItemRef? { RepoRef(full: repo).map { ItemRef(repo: $0, number: number) } }
}

struct HarborFragment: Identifiable, Equatable {
    let id: String
    let text: String
    let ref: ItemRef?
}

enum HarborSummary {
    static func fragments(_ entries: [HarborEntry], since: Date, prefix: String) -> [HarborFragment] {
        let recent = entries.filter { $0.at >= since }
        var latest: [String: HarborEntry] = [:]
        var order: [String] = []
        var newReviews = Set<String>()
        for entry in recent {
            if entry.kind == .newReview {
                newReviews.insert(entry.url)
                continue
            }
            if latest[entry.url] == nil { order.append(entry.url) }
            if let current = latest[entry.url], rank(current.kind) > rank(entry.kind) { continue }
            latest[entry.url] = entry
        }
        var out: [HarborFragment] = order.compactMap { url in
            guard let e = latest[url] else { return nil }
            return HarborFragment(id: e.id, text: "\(prefix)\(e.number) \(phrase(e.kind))", ref: e.ref)
        }
        if !newReviews.isEmpty {
            out.append(HarborFragment(id: "new-reviews", text: plural(newReviews.count, "new review", "new reviews"), ref: nil))
        }
        return out
    }

    static func rank(_ kind: HarborEntry.Kind) -> Int {
        switch kind {
        case .sailed: return 6
        case .fixLanded: return 5
        case .ready: return 4
        case .approved, .changesRequested: return 3
        case .green: return 2
        case .newReview: return 0
        }
    }

    static func phrase(_ kind: HarborEntry.Kind) -> String {
        switch kind {
        case .approved: return "approved"
        case .changesRequested: return "changes requested"
        case .green: return "green again"
        case .ready: return "ready to merge"
        case .sailed: return "sailed"
        case .fixLanded: return "fix landed"
        case .newReview: return "new review"
        }
    }
}

struct DayTally: Codable, Equatable {
    var day: String
    var keys: [String]

    static func today(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    func count(on day: String = DayTally.today()) -> Int { self.day == day ? keys.count : 0 }

    mutating func add(_ key: String, on day: String = DayTally.today()) -> Bool {
        if self.day != day {
            self.day = day
            keys = []
        }
        guard !keys.contains(key) else { return false }
        keys.append(key)
        return true
    }
}

@Observable
@MainActor
final class Harbor {
    static let shared = Harbor()
    static let logKey = "harbor.log"
    static let sailedKey = "harbor.sailed"
    static let clearedKey = "harbor.cleared"
    static let awayThreshold: TimeInterval = 15 * 60

    private(set) var entries: [HarborEntry] = Harbor.load(logKey) ?? []
    private(set) var sailed: DayTally = Harbor.load(sailedKey) ?? DayTally(day: "", keys: [])
    private(set) var cleared: DayTally = Harbor.load(clearedKey) ?? DayTally(day: "", keys: [])
    private(set) var week: WeekLedger = Harbor.load(WeekLedger.storageKey) ?? WeekLedger()
    private(set) var awaySince: Date?
    private(set) var clearSerial = 0
    @ObservationIgnored private var leftAt: Date?
    @ObservationIgnored private var returnedAt: Date?
    @ObservationIgnored private var pending: [(Sailing, rung: Bool)] = []
    @ObservationIgnored private var celebrated: Set<String> = []
    @ObservationIgnored private var observing = false

    var sailedToday: Int { sailed.count() }
    var clearedToday: Int { cleared.count() }
    var weekRecap: WeekRecap { week.recap() }

    func ledger(_ kind: WeekLedger.Kind, key: String, at: Date = Date()) {
        guard week.record(kind, key: key, at: at) else { return }
        Self.save(week, WeekLedger.storageKey)
    }

    func reviewed(_ ref: ItemRef) {
        ledger(.review, key: "\(ref.title)|\(Int(Date().timeIntervalSince1970))")
        FirstRunProgress.markReviewedOrMerged()
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }

    func start() {
        guard !observing else { return }
        observing = true
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Harbor.shared.left() }
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Harbor.shared.returned() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Harbor.shared.left() }
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if NSApp.isActive { Harbor.shared.returned() } }
        }
    }

    func left() {
        if leftAt == nil { leftAt = Date() }
        if let returnedAt, Date().timeIntervalSince(returnedAt) > 5 * 60 {
            awaySince = nil
            self.returnedAt = nil
        }
    }

    func returned() {
        if let leftAt, Date().timeIntervalSince(leftAt) >= Self.awayThreshold {
            awaySince = leftAt
            returnedAt = Date()
        }
        leftAt = nil
        flushPending()
    }

    func showAway(since: Date) {
        awaySince = since
        returnedAt = Date()
    }

    func fragments(prefix: String) -> [HarborFragment] {
        guard let awaySince else { return [] }
        return HarborSummary.fragments(entries, since: awaySince, prefix: prefix)
    }

    func log(_ event: ActivityEvent) {
        let kind: HarborEntry.Kind
        switch event {
        case .reviewRequested: kind = .newReview
        case .approved: kind = .approved
        case .changesRequested: kind = .changesRequested
        case .ciGreen: kind = .green
        case .readyToMerge: kind = .ready
        case .ciFailed: return
        }
        append(kind, url: event.item.id, ref: event.item.ref, key: event.key)
    }

    func append(_ kind: HarborEntry.Kind, url: String, ref: ItemRef, key: String, at: Date = Date()) {
        guard !entries.contains(where: { $0.id == key }) else { return }
        entries.append(HarborEntry(id: key, kind: kind, url: url, repo: ref.repo.full, number: ref.number, at: at))
        if entries.count > 40 { entries.removeFirst(entries.count - 40) }
        Self.save(entries, Self.logKey)
    }

    func recordSailing(_ sailing: Sailing) -> Bool {
        guard !celebrated.contains(sailing.url) else { return false }
        celebrated.insert(sailing.url)
        guard sailing.mine else { return true }
        ledger(.merged, key: sailing.url, at: sailing.mergedAt)
        if Calendar.current.isDateInToday(sailing.mergedAt), sailed.add(sailing.url) { Self.save(sailed, Self.sailedKey) }
        append(.sailed, url: sailing.url, ref: sailing.ref, key: "sailed|\(sailing.url)", at: sailing.mergedAt)
        return true
    }

    func celebrate(_ sailing: Sailing, remote: Bool, notify: Bool, account: String?, action: ToastAction? = nil) {
        guard let app = ActivityNotifier.shared.app else { return }
        let prefix = app.provider.numberPrefix
        if NSApp.isActive, app.mainWindowVisible {
            present(sailing, action: action)
            HarborBell.ring()
            return
        }
        if notify {
            let target = ActivityTarget(url: sailing.url, repo: sailing.ref.repo.full, number: sailing.ref.number, account: account)
            ActivityNotifier.shared.postMoment(identifier: "merged|\(sailing.url)", title: sailing.headline(prefix: prefix), body: "\(sailing.ref.repo.name) · \(sailing.detail)", target: target, passive: false)
            HarborBell.ring()
        }
        pending.append((sailing, notify))
    }

    func sailedHere(_ sailing: Sailing, action: ToastAction?) {
        ledger(.merged, key: sailing.url, at: sailing.mergedAt)
        FirstRunProgress.markReviewedOrMerged()
        guard recordSailing(sailing) else { return }
        present(sailing, action: action)
        if sailing.mine { HarborBell.ring() }
    }

    private func present(_ sailing: Sailing, action: ToastAction?) {
        guard let app = ActivityNotifier.shared.app else { return }
        let fallback = app.nextReviewAction(after: sailing.ref) ?? ToastAction(title: "Open") { [weak app] in app?.open(.pr(sailing.ref)) }
        app.showToast(sailing.headline(prefix: app.provider.numberPrefix), kind: .sailed, detail: sailing.detail, action: action ?? fallback)
        if sailing.mine { StarAsk.offer(after: app) }
    }

    private func flushPending() {
        guard let last = pending.last else { return }
        pending = []
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            self.present(last.0, action: nil)
            if !last.rung { HarborBell.ring() }
        }
    }

    func fixLanded(_ ref: ItemRef, url: String, oid: String) {
        append(.fixLanded, url: url, ref: ref, key: "fix|\(ref.title)|\(oid)")
        ledger(.fixLanded, key: "\(ref.title)|\(oid)")
        FirstRunProgress.markAgentFix()
    }

    func reviewSubmitted(_ ref: ItemRef, app: AppModel) -> Bool {
        if cleared.add("\(ref.title)|\(Int(Date().timeIntervalSince1970))") { Self.save(cleared, Self.clearedKey) }
        let queue = app.reviewRequests
        guard app.reviewRequestCount >= 1, !queue.isEmpty, queue.allSatisfy({ $0.ref == ref }), app.reviewRequestCount <= queue.count else { return false }
        app.reviewRequests = []
        app.reviewRequestCount = 0
        clearSerial += 1
        return true
    }

    func debugClear() {
        if cleared.add("debug|\(Date().timeIntervalSince1970)") { Self.save(cleared, Self.clearedKey) }
        clearSerial += 1
    }
}

@MainActor
enum HarborBell {
    static let key = "sound.bell"

    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    private static var engine: AVAudioEngine?
    private static var player: AVAudioPlayerNode?
    private static var buffer: AVAudioPCMBuffer?
    private static var stopTask: Task<Void, Never>?

    static func ring() {
        guard enabled else { return }
        play()
    }

    static func play() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let engine = self.engine ?? AVAudioEngine()
        let player = self.player ?? AVAudioPlayerNode()
        if self.engine == nil {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            self.engine = engine
            self.player = player
        }
        guard let buffer = buffer ?? makeBuffer(format) else { return }
        self.buffer = buffer
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            return
        }
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [])
        player.play()
        stopTask?.cancel()
        stopTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self.player?.stop()
            self.engine?.stop()
        }
    }

    nonisolated static func samples(rate: Double = 44_100, duration: Double = 0.32) -> [Float] {
        let count = Int(rate * duration)
        let fundamental = 1046.5
        let partials: [(ratio: Double, amp: Double, decay: Double)] = [(1, 1, 9), (2.0, 0.42, 14), (2.76, 0.26, 19), (4.07, 0.1, 26)]
        let attack = 0.008
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / rate
            let rise = min(1, t / attack)
            let tail = min(1, max(0, (duration - t) / 0.04))
            var v = 0.0
            for p in partials {
                v += p.amp * exp(-p.decay * t) * sin(2 * .pi * fundamental * p.ratio * t)
            }
            out[i] = Float(v * rise * tail * 0.11)
        }
        return out
    }

    private static func makeBuffer(_ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let data = samples(rate: format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count)), let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(data.count)
        data.withUnsafeBufferPointer { src in
            channel.update(from: src.baseAddress!, count: data.count)
        }
        return buffer
    }
}

enum NotificationPresentation {
    case banner
    case suppress
    case toast(String, ToastAction?)
}

@MainActor
enum NotificationRouter {
    static let tabKey = "py.tab"

    static func decide(_ info: [AnyHashable: Any]) -> NotificationPresentation {
        guard NSApp.isActive, let app = ActivityNotifier.shared.app, app.mainWindowVisible else { return .banner }
        let tier = NotifyTier(rawValue: info[ActivityNotifier.tierKey] as? String ?? "") ?? .high
        let target = ActivityTarget(userInfo: info)
        if let ref = target?.ref, app.isFront(ref) { return .suppress }
        switch tier {
        case .moment:
            return .suppress
        case .high:
            return .banner
        case .low:
            let text = info[ActivityNotifier.toastKey] as? String ?? ""
            if let target {
                return .toast(text, ToastAction(title: "Open") { [weak app] in app?.open(target) })
            }
            if let raw = info[tabKey] as? String, let tab = UUID(uuidString: raw) {
                return .toast(text, ToastAction(title: "Open") { NotificationCenter.default.post(name: .openAgentTab, object: tab) })
            }
            return .toast(text, nil)
        }
    }

    static func toast(_ text: String, action: ToastAction?) {
        ActivityNotifier.shared.app?.showToast(text, kind: .notice, action: action)
    }
}

extension AppModel {
    func announceReview(_ event: String, ref: ItemRef, number: String) {
        switch event {
        case "APPROVE", "REQUEST_CHANGES":
            Harbor.shared.reviewed(ref)
            let verb = event == "APPROVE" ? "Approved \(number)" : "Requested changes on \(number)"
            if Harbor.shared.reviewSubmitted(ref, app: self) {
                showToast("\(verb) · Queue clear", kind: .queueClear)
            } else {
                showToast(verb, kind: event == "APPROVE" ? .approved : nil, action: nextReviewAction(after: ref))
            }
        default:
            Harbor.shared.reviewed(ref)
            showToast("Review submitted on \(number)")
        }
    }
}
