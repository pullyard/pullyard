import Foundation
import Observation

enum WhatsNewKind: String, Equatable, Sendable {
    case new, improved, fixed, security, note
}

struct WhatsNewItem: Equatable, Identifiable, Sendable {
    let id: Int
    let headline: String?
    let text: AttributedString
}

struct WhatsNewGroup: Equatable, Identifiable, Sendable {
    let id: Int
    let kind: WhatsNewKind
    let title: String
    let items: [WhatsNewItem]
}

struct WhatsNewRelease: Equatable, Identifiable, Sendable {
    var id: String { version }
    let version: String
    let date: String?
    let title: String
    let lede: String
    let groups: [WhatsNewGroup]

    var itemCount: Int { groups.reduce(0) { $0 + $1.items.count } }
}

enum WhatsNewChangelog {
    static let url = URL(string: "https://pullyard.app/changelog.html")!

    nonisolated static func versions(_ html: String) -> [String] {
        matches(#"<article class="release" id="v([^"]+)">"#, in: html).map { $0[0] }
    }

    nonisolated static func latest(_ html: String, upTo version: String, platform: String = "mac") -> WhatsNewRelease? {
        for candidate in versions(html) where Updater.compare(candidate, version) != .orderedDescending {
            if let release = parse(html, version: candidate, platform: platform) { return release }
        }
        return nil
    }

    nonisolated static func parse(_ html: String, version: String, platform: String = "mac") -> WhatsNewRelease? {
        let id = NSRegularExpression.escapedPattern(for: version)
        guard let article = matches(#"<article class="release" id="v\#(id)">(.*?)</article>"#, in: html).first?[0] else { return nil }
        let title = matches(#"<h2>(.*?)</h2>"#, in: article).first.map { plain($0[0]) } ?? ""
        let lede = matches(#"<p class="lede">(.*?)</p>"#, in: article).first.map { plain($0[0]) } ?? ""
        let date = matches(#"<time[^>]*>(.*?)</time>"#, in: article).first.map { plain($0[0]) }
        var groups: [WhatsNewGroup] = []
        var nextItem = 0
        for group in matches(#"<div class="group g-([a-z]+)">\s*<h3>(.*?)</h3>(.*?)</div>"#, in: article) {
            var items: [WhatsNewItem] = []
            for li in matches(#"<li([^>]*)>(.*?)</li>"#, in: group[2]) {
                if let os = matches(#"data-os="([^"]*)""#, in: li[0]).first?[0], !os.split(separator: " ").contains(Substring(platform)) { continue }
                let (headline, text) = item(li[1])
                items.append(WhatsNewItem(id: nextItem, headline: headline, text: text))
                nextItem += 1
            }
            guard !items.isEmpty else { continue }
            groups.append(WhatsNewGroup(id: groups.count, kind: WhatsNewKind(rawValue: group[0]) ?? .note, title: plain(group[1]), items: items))
        }
        guard !groups.isEmpty else { return nil }
        return WhatsNewRelease(version: version, date: date, title: title.isEmpty ? "PullYard \(version)" : title, lede: lede, groups: groups)
    }

    nonisolated static func item(_ html: String) -> (String?, AttributedString) {
        if let split = matches(#"^\s*<b>(.*?)</b>\s*(.*)$"#, in: html).first {
            let head = plain(split[0])
            let rest = inline(split[1])
            if let last = head.last, ".:!?".contains(last), !rest.characters.isEmpty {
                return (last == "." ? String(head.dropLast()) : head, rest)
            }
        }
        return (nil, inline(html))
    }

    nonisolated static func inline(_ html: String) -> AttributedString {
        var s = replace(#"</?(b|strong)>"#, in: html, with: "**")
        s = replace(#"</?code>"#, in: s, with: "`")
        s = collapse(decode(replace(#"<[^>]+>"#, in: s, with: "")))
        return (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }

    nonisolated static func plain(_ html: String) -> String {
        collapse(decode(replace(#"<[^>]+>"#, in: html, with: "")))
    }

    nonisolated static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let named: [String: String] = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
            "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“", "mdash": "—", "ndash": "–",
            "hellip": "…", "rarr": "→", "larr": "←", "times": "×", "middot": "·"
        ]
        guard let re = try? NSRegularExpression(pattern: "&(#[xX]?[0-9a-fA-F]+|[a-zA-Z]+);") else { return s }
        var out = s
        let ns = s as NSString
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
            let name = ns.substring(with: m.range(at: 1))
            var value: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                value = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                value = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                value = named[name]
            }
            guard let value, let range = Range(m.range, in: out) else { continue }
            out.replaceSubrange(range, with: value)
        }
        return out
    }

    private nonisolated static func collapse(_ s: String) -> String {
        replace(#"\s+"#, in: s, with: " ").trimmingCharacters(in: .whitespaces)
    }

    private nonisolated static func replace(_ pattern: String, in s: String, with template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
    }

    private nonisolated static func matches(_ pattern: String, in s: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (1..<m.numberOfRanges).map { i in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
        }
    }
}

@Observable
@MainActor
final class WhatsNew {
    static let shared = WhatsNew()
    static let lastVersionKey = "whatsNew.lastVersion"

    var pending: WhatsNewRelease?

    private init() {}

    nonisolated static func isUpdate(current: String, lastSeen: String?) -> Bool {
        guard let lastSeen, lastSeen != current else { return false }
        return Updater.compare(current, lastSeen) == .orderedDescending
    }

    func checkOnLaunch() async {
        let defaults = UserDefaults.standard
        let current = Updater.shared.currentVersion
        guard Updater.shared.currentDevBuild == nil else { return }
        let lastSeen = defaults.string(forKey: Self.lastVersionKey)
        guard Self.isUpdate(current: current, lastSeen: lastSeen) else {
            defaults.set(current, forKey: Self.lastVersionKey)
            return
        }
        let (notes, settled) = await Self.load(version: current, exact: true)
        if settled { defaults.set(current, forKey: Self.lastVersionKey) }
        if let notes { pending = notes }
    }

    func showCurrent() {
        Task {
            let (notes, _) = await Self.load(version: Updater.shared.currentVersion, exact: false)
            if let notes { pending = notes }
        }
    }

    func showPreview() {
        pending = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.pending = WhatsNewPreview.release
        }
    }

    nonisolated static func load(version: String, exact: Bool) async -> (WhatsNewRelease?, settled: Bool) {
        let pick: (String) -> WhatsNewRelease? = { html in
            exact ? WhatsNewChangelog.parse(html, version: version) : WhatsNewChangelog.latest(html, upTo: version)
        }
        if let url = Bundle.main.url(forResource: "changelog", withExtension: "html"),
           let html = try? String(contentsOf: url, encoding: .utf8),
           let notes = pick(html) {
            return (notes, true)
        }
        var req = URLRequest(url: WhatsNewChangelog.url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return (nil, false) }
        return (pick(html), true)
    }
}
