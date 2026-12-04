import AppKit
import SwiftUI

enum FeedbackKind {
    case problem, feature
}

enum FeedbackLinks {
    static let newIssue = "https://github.com/pullyard/pullyard/issues/new"

    static var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func url(_ kind: FeedbackKind, appVersion: String, macOS: String, forge: String) -> URL? {
        let footer = "---\nPullYard \(appVersion) · macOS \(macOS) · \(forge)"
        let body: String
        let label: String
        switch kind {
        case .problem:
            label = "bug"
            body = "**What happened**\n\n\n**What you expected**\n\n\n**Steps to reproduce**\n1. \n\n\(footer)"
        case .feature:
            label = "enhancement"
            body = "**What would help**\n\n\n**Why it matters to you**\n\n\n\(footer)"
        }
        var c = URLComponents(string: newIssue)
        c?.queryItems = [URLQueryItem(name: "labels", value: label), URLQueryItem(name: "body", value: body)]
        return c?.url
    }

    @MainActor
    static func open(_ kind: FeedbackKind, provider: GitProvider) {
        guard let url = url(kind, appVersion: Updater.shared.currentDisplayVersion, macOS: macOSVersion, forge: provider.title) else { return }
        NSWorkspace.shared.open(url)
    }
}

struct WhatsNewNotes: Codable, Equatable, Identifiable {
    var id: String { version }
    let version: String
    let notes: String
}

@Observable
@MainActor
final class WhatsNew {
    static let shared = WhatsNew()
    static let lastVersionKey = "whatsNew.lastVersion"
    static let notesKey = "whatsNew.notes"

    var pending: WhatsNewNotes?

    private init() {}

    static func stash(_ release: Release) {
        guard !release.isDev else { return }
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty, let data = try? JSONEncoder().encode(WhatsNewNotes(version: release.version, notes: notes)) else { return }
        UserDefaults.standard.set(data, forKey: notesKey)
    }

    nonisolated static func shouldShow(current: String, lastSeen: String?, stashed: WhatsNewNotes?) -> WhatsNewNotes? {
        guard let lastSeen, lastSeen != current, let stashed, stashed.version == current, !stashed.notes.isEmpty else { return nil }
        return stashed
    }

    func checkOnLaunch() {
        let defaults = UserDefaults.standard
        let current = Updater.shared.currentVersion
        guard Updater.shared.currentDevBuild == nil else { return }
        let lastSeen = defaults.string(forKey: Self.lastVersionKey)
        let stashed = defaults.data(forKey: Self.notesKey).flatMap { try? JSONDecoder().decode(WhatsNewNotes.self, from: $0) }
        defaults.set(current, forKey: Self.lastVersionKey)
        guard let notes = Self.shouldShow(current: current, lastSeen: lastSeen, stashed: stashed) else { return }
        defaults.removeObject(forKey: Self.notesKey)
        pending = notes
    }

    nonisolated static func lines(_ notes: String) -> [String] {
        notes.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("#") { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line = "• " + line.dropFirst(2) }
            return line.isEmpty ? nil : line
        }
    }
}

struct WhatsNewSheet: View {
    let notes: WhatsNewNotes
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ShipLineMark(size: 26, color: .syMuted)
                Text("What’s new in \(notes.version)")
                    .font(.syTitle3.weight(.semibold))
                    .foregroundStyle(Color.syText)
            }
            PYScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(WhatsNew.lines(notes.notes).enumerated()), id: \.offset) { _, line in
                        Text((try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line))
                            .font(line.hasPrefix("•") ? .syBody : .syCallout.weight(.semibold))
                            .foregroundStyle(line.hasPrefix("•") ? Color.syText : Color.syMuted)
                            .padding(.top, line.hasPrefix("•") ? 0 : 4)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 360)
            HStack {
                Button("Full changelog") { openInBrowser(Updater.changelogURL(notes.version)) }
                    .buttonStyle(.link)
                Spacer()
                Button("Continue") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.syAccentFill)
            }
        }
        .padding(22)
        .frame(width: 480)
        .surface(.panel)
    }
}
