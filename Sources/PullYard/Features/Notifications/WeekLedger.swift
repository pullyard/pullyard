import Foundation

struct WeekLedger: Codable, Equatable {
    enum Kind: String, Codable {
        case review, merged, fixLanded
    }

    struct Entry: Codable, Equatable {
        let kind: Kind
        let key: String
        let at: Date
    }

    static let storageKey = "harbor.week"
    static let keepDays = 15

    var entries: [Entry] = []

    mutating func record(_ kind: Kind, key: String, at: Date = Date()) -> Bool {
        guard !entries.contains(where: { $0.kind == kind && $0.key == key }) else { return false }
        entries.append(Entry(kind: kind, key: key, at: at))
        prune(now: at)
        return true
    }

    mutating func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
        entries.removeAll { $0.at < cutoff }
    }

    func recap(now: Date = Date(), calendar: Calendar = .current) -> WeekRecap {
        guard let week = calendar.dateInterval(of: .weekOfYear, for: now) else { return WeekRecap() }
        let inWeek = entries.filter { week.contains($0.at) }
        return WeekRecap(
            reviews: inWeek.filter { $0.kind == .review }.count,
            fixesLanded: Set(inWeek.filter { $0.kind == .fixLanded }.map(\.key)).count,
            merged: Set(inWeek.filter { $0.kind == .merged }.map(\.key)).count
        )
    }
}

struct WeekRecap: Equatable {
    var reviews = 0
    var fixesLanded = 0
    var merged = 0

    var isEmpty: Bool { reviews == 0 && fixesLanded == 0 && merged == 0 }

    var parts: [String] {
        var out: [String] = []
        if reviews > 0 { out.append(plural(reviews, "review", "reviews")) }
        if fixesLanded > 0 { out.append(plural(fixesLanded, "agent fix landed", "agent fixes landed")) }
        if merged > 0 { out.append("\(merged) merged") }
        return out
    }

    var line: String? {
        isEmpty ? nil : (["This week"] + parts).joined(separator: " · ")
    }
}

enum FirstRunProgress {
    static let reviewedKey = "firstRun.reviewedOrMerged"
    static let agentFixKey = "firstRun.agentFix"

    static var reviewedOrMerged: Bool { UserDefaults.standard.bool(forKey: reviewedKey) }
    static var agentFix: Bool { UserDefaults.standard.bool(forKey: agentFixKey) }

    static func markReviewedOrMerged() {
        if !reviewedOrMerged { UserDefaults.standard.set(true, forKey: reviewedKey) }
    }

    static func markAgentFix() {
        if !agentFix { UserDefaults.standard.set(true, forKey: agentFixKey) }
    }
}
