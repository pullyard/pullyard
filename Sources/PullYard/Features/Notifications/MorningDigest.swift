import AppKit
import SwiftUI

@MainActor
final class MorningDigest {
    static let shared = MorningDigest()
    static let enabledKey = "digest.morning.enabled"
    static let minutesKey = "digest.morning.minutes"
    static let lastDayKey = "digest.morning.lastDay"
    static let defaultMinutes = 9 * 60
    static let window: TimeInterval = 3 * 3600

    enum Decision: Equatable {
        case wait, skipToday, post
    }

    private var task: Task<Void, Never>?

    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var minutes: Int { UserDefaults.standard.object(forKey: minutesKey) as? Int ?? defaultMinutes }

    nonisolated static func decide(now: Date, minutes: Int, lastDay: String?, active: Bool, count: Int, calendar: Calendar = .current) -> Decision {
        let today = DayTally.today(now)
        guard lastDay != today else { return .wait }
        guard let fire = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: now), now >= fire else { return .wait }
        if now.timeIntervalSince(fire) > window { return .skipToday }
        if active { return .skipToday }
        return count > 0 ? .post : .skipToday
    }

    nonisolated static func title(count: Int, oldest: Date?) -> String {
        let base = plural(count, "review waits", "reviews wait") + " for you"
        guard let oldest else { return base }
        return base + ", oldest \(Fmt.age(oldest))"
    }

    func start(app: AppModel) {
        guard task == nil else { return }
        task = Task { [weak app] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let app else { return }
                self.tick(app)
            }
        }
    }

    private func tick(_ app: AppModel) {
        guard Self.enabled, app.phase == .loggedIn else { return }
        guard let synced = app.lastBadgeRefresh, Date().timeIntervalSince(synced) < 15 * 60 else { return }
        let defaults = UserDefaults.standard
        let decision = Self.decide(now: Date(), minutes: Self.minutes, lastDay: defaults.string(forKey: Self.lastDayKey), active: NSApp.isActive, count: app.reviewRequestCount)
        switch decision {
        case .wait:
            return
        case .skipToday:
            defaults.set(DayTally.today(), forKey: Self.lastDayKey)
        case .post:
            defaults.set(DayTally.today(), forKey: Self.lastDayKey)
            let oldest = app.reviewRequests.min { $0.createdAt < $1.createdAt }
            let title = Self.title(count: app.reviewRequestCount, oldest: oldest?.createdAt)
            guard let oldest else { return }
            let body = "\(oldest.repo.name)\(app.provider.numberPrefix)\(oldest.number) · \(oldest.title)"
            let target = ActivityTarget(url: oldest.url, repo: oldest.repository.nameWithOwner, number: oldest.number, account: app.cacheAccount)
            ActivityNotifier.shared.postMoment(identifier: "morning|\(DayTally.today())", title: title, body: body, target: target, passive: true)
        }
    }
}

struct MorningDigestSettings: View {
    @AppStorage(MorningDigest.enabledKey) private var enabled = false
    @AppStorage(MorningDigest.minutesKey) private var minutes = MorningDigest.defaultMinutes

    private var time: Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
        }, set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            minutes = (c.hour ?? 9) * 60 + (c.minute ?? 0)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Morning summary of review requests", isOn: $enabled)
                .onChange(of: enabled) { _, on in
                    if on { Task { _ = await SystemNotifications.requestAccess() } }
                }
            if enabled {
                DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.field)
            }
            Text("Once a day, only when reviews wait for you, and never while PullYard is in front.")
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
        }
    }
}
