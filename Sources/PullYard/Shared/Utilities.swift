import AppKit
import ImageIO
import SwiftUI

enum GitHubURL {
    private static let reserved: Set<String> = ["orgs", "settings", "notifications", "users", "marketplace", "features", "pulls", "issues", "search", "login", "logout", "apps", "sponsors", "topics", "explore", "new", "codespaces", "organizations", "enterprise", "about", "pricing", "collections", "trending"]

    static func parse(_ raw: String, allowShort: Bool = true) -> Route? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(" ") else { return nil }
        if allowShort, !s.contains("://"), let hash = s.firstIndex(of: "#") {
            let repoPart = String(s[..<hash])
            let num = Int(s[s.index(after: hash)...])
            if let num, let repo = RepoRef(full: repoPart), !repo.name.contains("/") {
                return .pr(ItemRef(repo: repo, number: num))
            }
            return nil
        }
        guard let url = URL(string: s.hasPrefix("http") ? s : "https://" + s), let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        if host == "github.com" || host == "www.github.com" {
            guard parts.count >= 2, !reserved.contains(parts[0].lowercased()) else { return nil }
            let repo = RepoRef(owner: parts[0], name: parts[1])
            if parts.count >= 4 {
                if let n = Int(parts[3]) {
                    if parts[2] == "pull" { return .pr(ItemRef(repo: repo, number: n)) }
                    if parts[2] == "issues" { return .issue(ItemRef(repo: repo, number: n)) }
                }
                if parts[2] == "commit" { return .commit(repo, parts[3]) }
                return nil
            }
            if parts.count == 2 { return .repo(repo) }
            if parts.count == 3, parts[2] == "pulls" || parts[2] == "issues" { return .repo(repo) }
            return nil
        }
        if host == "api.github.com", parts.count >= 5, parts[0] == "repos", let n = Int(parts[4]) {
            let repo = RepoRef(owner: parts[1], name: parts[2])
            if parts[3] == "pulls" { return .pr(ItemRef(repo: repo, number: n)) }
            if parts[3] == "issues" { return .issue(ItemRef(repo: repo, number: n)) }
        }
        return nil
    }
}

enum Fmt {
    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = .app
        f.unitsStyle = .short
        return f
    }()

    static let full: DateFormatter = {
        let f = DateFormatter()
        f.locale = .app
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static let ageFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.maximumUnitCount = 1
        f.allowedUnits = [.day, .hour, .minute]
        return f
    }()

    static func age(_ date: Date) -> String {
        let seconds = max(60, Date().timeIntervalSince(date))
        return ageFormatter.string(from: seconds) ?? ""
    }

    static func rel(_ date: Date?) -> String {
        guard let date else { return "" }
        if abs(date.timeIntervalSinceNow) < 45 { return "just now" }
        return relative.localizedString(for: date, relativeTo: Date())
    }
}

enum Support {
    static let pizzaURL = "https://checkout.dodopayments.com/buy/pdt_0NpmyolvMAwxrA4eQBgpO?quantity=1"
}

func openInBrowser(_ s: String?) {
    guard let s, let u = URL(string: s) else { return }
    LinkBrowser.open(u)
}

extension Notification.Name {
    static let didCopyToPasteboard = Notification.Name("pullyard.didCopyToPasteboard")
}

func copyToPasteboard(_ s: String, announce: Bool = true) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
    if announce { NotificationCenter.default.post(name: .didCopyToPasteboard, object: nil) }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row {
        var items: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
        var y: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let next = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty, next > width {
                rows.append(current)
                current = Row(items: [index], width: size.width, height: size.height, y: current.y + current.height + lineSpacing)
            } else {
                current.items.append(index)
                current.width = next
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        let v = UInt64(s, radix: 16) ?? 0x888888
        self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }

    static var ghGreen: Color { .syGreen }
    static var ghPurple: Color { .syViolet }
    static var ghRed: Color { .syRed }
    static var ghYellow: Color { .syAmber }
}

enum VisualState {
    case open, draft, merged, closed, issueOpen, completed, notPlanned

    static func pr(state: String, draft: Bool) -> VisualState {
        switch state {
        case "MERGED": return .merged
        case "CLOSED": return .closed
        default: return draft ? .draft : .open
        }
    }

    static func issue(state: String, reason: String?) -> VisualState {
        guard state == "CLOSED" else { return .issueOpen }
        return reason == "NOT_PLANNED" ? .notPlanned : .completed
    }

    var color: Color {
        switch self {
        case .open, .issueOpen: return .ghGreen
        case .draft, .notPlanned: return .sySlate
        case .merged, .completed: return .ghPurple
        case .closed: return .ghRed
        }
    }

    var fill: Color {
        switch self {
        case .open, .issueOpen: return .syGreenFill
        case .draft, .notPlanned: return .sySlateFill
        case .merged, .completed: return .syVioletFill
        case .closed: return .syRedFill
        }
    }

    var icon: String {
        switch self {
        case .open: return "arrow.triangle.pull"
        case .draft: return "pencil.circle"
        case .merged: return "arrow.triangle.merge"
        case .closed: return "xmark.circle"
        case .issueOpen: return "smallcircle.filled.circle"
        case .completed: return "checkmark.circle"
        case .notPlanned: return "slash.circle"
        }
    }

    var compactIcon: String {
        switch self {
        case .draft: return "pencil"
        case .closed: return "xmark"
        case .completed: return "checkmark"
        case .notPlanned: return "minus"
        default: return icon
        }
    }

    var title: String {
        switch self {
        case .open, .issueOpen: return "Open"
        case .draft: return "Draft"
        case .merged: return "Merged"
        case .closed: return "Closed"
        case .completed: return "Completed"
        case .notPlanned: return "Not planned"
        }
    }
}

@MainActor
enum AvatarImages {
    private static let cache: NSCache<NSURL, NSImage> = {
        let c = NSCache<NSURL, NSImage>()
        c.countLimit = 800
        return c
    }()
    private static var inFlight: [URL: Task<CGImage?, Never>] = [:]
    private static var failed: [URL: Date] = [:]

    static func cached(_ url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }

    static func load(_ url: URL, pixels: Int) async -> NSImage? {
        if let hit = cached(url) { return hit }
        if let at = failed[url], Date().timeIntervalSince(at) < 300 { return nil }
        let task = inFlight[url] ?? Task.detached(priority: .utility) { () -> CGImage? in
            guard let (data, response) = try? await URLSession.shared.data(from: url) else { return nil }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(pixels, 16),
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        inFlight[url] = task
        let cg = await task.value
        inFlight[url] = nil
        guard let cg else {
            failed[url] = Date()
            return nil
        }
        if let hit = cached(url) { return hit }
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2, height: CGFloat(cg.height) / 2))
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

struct Avatar: View {
    let url: String?
    var size: CGFloat = 20
    var ring = false
    @State private var loaded: Loaded?

    private struct Loaded {
        let url: URL
        let image: NSImage
    }

    var body: some View {
        let resolved = resolved
        Group {
            if let image = image(for: resolved) {
                Image(nsImage: image).resizable().interpolation(.medium)
            } else {
                Circle().fill(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { if ring { Circle().strokeBorder(Color.syLineStrong, lineWidth: 0.5) } }
        .task(id: resolved) {
            guard let resolved, AvatarImages.cached(resolved) == nil else { return }
            if let image = await AvatarImages.load(resolved, pixels: Int(size * 2)) {
                loaded = Loaded(url: resolved, image: image)
            }
        }
    }

    private func image(for url: URL?) -> NSImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return AvatarImages.cached(url)
    }

    private var resolved: URL? {
        guard let url, var c = URLComponents(string: url) else { return nil }
        let px = Int(size * 2)
        var items = c.queryItems?.filter { $0.name != "s" } ?? []
        items.append(URLQueryItem(name: "s", value: "\(px)"))
        c.queryItems = items
        return c.url
    }
}

struct StateBadge: View {
    let state: VisualState
    var compact = false

    var body: some View {
        if compact {
            Image(systemName: state.compactIcon)
                .font(.syIcon(11))
                .foregroundStyle(state.color)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 22, height: 22)
                .background(Circle().fill(state.color.opacity(Tint.tile)))
                .animation(Motion.settle, value: state.title)
                .help(state.title)
                .accessibilityLabel(state.title)
        } else {
            Label(state.title, systemImage: state.icon)
                .font(.syCallout.weight(.medium))
                .foregroundStyle(state.color)
                .contentTransition(.symbolEffect(.replace))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 9)
                .padding(.vertical, 2)
                .background(Capsule().fill(state.color.opacity(0.12)))
                .animation(Motion.settle, value: state.title)
        }
    }
}

struct StateChip: View {
    let state: VisualState

    var body: some View {
        ChipView(text: state.title, color: state.color)
            .fixedSize()
            .animation(Motion.settle, value: state.title)
    }
}

struct LabelChip: View {
    let label: LabelInfo

    var body: some View {
        let c = Color(hex: label.color)
        Text(label.name)
            .font(.syCaption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(c.opacity(0.22)))
            .overlay(Capsule().stroke(c.opacity(0.7), lineWidth: 0.5))
    }
}

struct CIIcon: View {
    let state: String?

    var body: some View {
        switch state {
        case "SUCCESS": Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.ghGreen).help("Checks passed").accessibilityLabel("Checks passed")
        case "FAILURE", "ERROR": Image(systemName: "xmark.circle.fill").foregroundStyle(Color.ghRed).help("Checks failed").accessibilityLabel("Checks failed")
        case "PENDING", "EXPECTED": LiveDashedCircle(color: .ghYellow).help("Checks running").accessibilityLabel("Checks running")
        default: EmptyView()
        }
    }
}

struct StatusChip: View {
    let text: String
    var icon: String?
    var color: Color = .syMuted
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            if icon == "circle.dashed" {
                LiveDashedCircle(color: color).font(.syIcon(10)).accessibilityHidden(true)
            } else if let icon {
                Image(systemName: icon).font(.syIcon(10)).foregroundStyle(color).contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
            }
            Text(text).lineLimit(1).monospacedDigit().contentTransition(.numericText()).foregroundStyle(icon == nil ? color : (hovering || contrast == .increased ? Color.syText : Color.syMuted))
        }
        .font(.sy(size: 11, weight: .medium))
        .padding(.horizontal, icon == nil ? 6 : 2)
        .frame(height: TextZoom.shared.size(18))
        .background { if icon == nil { RoundedRectangle(cornerRadius: 5, style: .continuous).fill(color.opacity(scheme == .dark ? 0.10 : 0.08)) } }
        .fixedSize()
        .onScrollSafeHover { hovering = $0 }
    }
}

struct CIChip: View {
    let state: String?

    var body: some View {
        switch state {
        case "SUCCESS": StatusChip(text: "Passing", icon: "checkmark.circle.fill", color: .ghGreen).help("All checks passed")
        case "FAILURE", "ERROR": StatusChip(text: "Failing", icon: "xmark.circle.fill", color: .ghRed).help("Some checks failed")
        case "PENDING", "EXPECTED": StatusChip(text: "Running", icon: "circle.dashed", color: .syAmberInk).help("Checks are running")
        default: EmptyView()
        }
    }
}

struct ReviewChip: View {
    let decision: String?

    var body: some View {
        switch decision {
        case "APPROVED": StatusChip(text: "Approved", icon: "checkmark.seal.fill", color: .ghGreen)
        case "CHANGES_REQUESTED": StatusChip(text: "Changes requested", icon: "exclamationmark.bubble.fill", color: .ghRed)
        case "REVIEW_REQUIRED": Image(systemName: "eye").font(.syCaption).foregroundStyle(Color.syMuted).help("Review required").accessibilityLabel("Review required")
        default: EmptyView()
        }
    }
}

struct OutcomeIcon: View {
    let outcome: CheckOutcome

    var body: some View {
        switch outcome {
        case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.ghGreen).accessibilityLabel("Passed")
        case .failure: Image(systemName: "xmark.circle.fill").foregroundStyle(Color.ghRed).accessibilityLabel("Failed")
        case .pending: LiveDashedCircle(color: .ghYellow).accessibilityLabel("Running")
        case .neutral: Image(systemName: "minus.circle.fill").foregroundStyle(Color.syMuted).accessibilityLabel("Neutral")
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(Color.syDim).accessibilityLabel("Skipped")
        }
    }
}

struct DiffStat: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: 4) {
            Text("+\(additions)").foregroundStyle(Color.ghGreen)
            Text("−\(deletions)").foregroundStyle(Color.ghRed)
        }
        .font(.syCaption.monospacedDigit())
        .fixedSize()
    }
}

struct ErrorStateView: View {
    var title = "Couldn’t load this"
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        let reason = RefreshFailure(message, rateLimitedUntil: nil).reason
        VStack(spacing: 10) {
            IconTile(systemImage: "exclamationmark.triangle.fill", color: .syAmber, size: 44)
            Text(title)
                .font(.sy(size: 15, weight: .semibold))
                .foregroundStyle(Color.syText)
                .multilineTextAlignment(.center)
            Text(reason ?? message)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .foregroundStyle(Color.syMuted)
                .frame(maxWidth: 420)
            if reason != nil {
                Text(message)
                    .font(.syCaption)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .foregroundStyle(Color.syDim)
                    .frame(maxWidth: 420)
            }
            if let retry { Button("Retry", action: retry).padding(.top, 4) }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help(APIError.technicalDetail(for: message) ?? "")
    }
}

struct LoadingView: View {
    var body: some View {
        PYLoader(style: .block, size: 48)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MarkdownText: View {
    let text: String

    var body: some View {
        Text(attributed).textSelection(.enabled)
    }

    private var attributed: AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

struct ComposerBox: View {
    @Binding var text: String
    var placeholder: String
    var minHeight: CGFloat = 60

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.syBody)
                .scrollContentBackground(.hidden)
                .padding(4)
                .accessibilityLabel(placeholder)
            if text.isEmpty {
                Text(placeholder).foregroundStyle(Color.syDim).padding(.horizontal, 9).padding(.vertical, 4).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(minHeight: minHeight)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.sySunken))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.syLine))
    }
}

struct DrawnLogoMark: View {
    var key: String
    var size: CGFloat
    var duration: Double
    var colored: Bool
    private static var drawn: Set<String> = []
    @State private var start = Date()
    @State private var done: Bool

    init(key: String = "", size: CGFloat = 56, duration: Double = 1.4, colored: Bool = false) {
        self.key = key
        self.size = size
        self.duration = duration
        self.colored = colored
        _done = State(initialValue: Motion.reduced || Self.drawn.contains(key))
    }

    var body: some View {
        TimelineView(.animation(paused: done)) { context in
            let progress = done ? 1 : Motion.easeInOut(context.date.timeIntervalSince(start) / duration)
            if colored {
                PullYardLogoMark(progress: progress, size: size)
            } else {
                ShipLineMark(progress: progress, size: size)
            }
        }
        .task {
            guard !done else { return }
            guard Self.drawn.insert(key).inserted else {
                done = true
                return
            }
            start = Date()
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            done = true
        }
    }
}

struct ListEmptyNote: View {
    var title = "Nothing here"
    var message: String?
    var filter = ""
    var compact = false
    var clear: (() -> Void)?
    var actionTitle: String?
    var action: (() -> Void)?

    private var filtering: Bool { !filter.isEmpty }

    var body: some View {
        if compact { inline } else { centered }
    }

    private var inline: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(filtering ? "No matches for “\(filter)”" : title).font(.syCallout).foregroundStyle(Color.syMuted)
            if !filtering, let message {
                Text(message).font(.syCaption).foregroundStyle(Color.syDim)
            }
            if filtering, let clear {
                Button("Clear filter", action: clear).buttonStyle(.link).font(.syCaption)
            }
        }
        .padding(.vertical, 4)
    }

    private var centered: some View {
        VStack(spacing: 12) {
            if filtering {
                IconTile(systemImage: "magnifyingglass", color: .syMuted, size: 44)
            } else {
                DrawnLogoMark(key: title, size: 40)
            }
            VStack(spacing: 4) {
                Text(filtering ? "No matches for “\(filter)”" : title)
                    .font(.syBody.weight(.semibold))
                    .foregroundStyle(Color.syText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let detail = filtering ? "Try a different search." : message {
                    Text(detail).font(.syCallout).foregroundStyle(Color.syMuted)
                }
            }
            .multilineTextAlignment(.center)
            if filtering, let clear {
                Button("Clear filter", action: clear).buttonStyle(.bordered).controlSize(.small)
            } else if !filtering, let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.bordered).controlSize(.small)
            }
        }
        .frame(maxWidth: 300)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .transition(.opacity)
    }
}

struct ListErrorNote: View {
    let message: String
    var centered = false
    var retry: (() async -> Void)?

    var body: some View {
        if centered {
            VStack(spacing: 12) {
                IconTile(systemImage: "exclamationmark.triangle.fill", color: .syRed, size: 44)
                VStack(spacing: 4) {
                    let reason = RefreshFailure(message, rateLimitedUntil: nil).reason
                    Text("Couldn’t load this list").font(.syBody.weight(.semibold)).foregroundStyle(Color.syText)
                    Text(reason ?? message).font(.syCallout).foregroundStyle(Color.syMuted).textSelection(.enabled)
                    if reason != nil {
                        Text(message).font(.syCaption).foregroundStyle(Color.syDim).textSelection(.enabled)
                    }
                }
                .help(APIError.technicalDetail(for: message) ?? "")
                .multilineTextAlignment(.center)
                if let retry {
                    Button("Retry") { Task { await retry() } }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            .frame(maxWidth: 320)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .transition(.opacity)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.syRed).accessibilityHidden(true)
                Text(message).font(.syCaption).foregroundStyle(Color.syRed).textSelection(.enabled)
                Spacer(minLength: 4)
                if let retry {
                    Button("Retry") { Task { await retry() } }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

struct CommentSendButton: View {
    let text: String
    let busy: Bool
    let action: () -> Void

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { PYLoader(size: 16) }
                Text(busy ? "Sending…" : "Comment")
            }
        }
        .keyboardShortcut(.return, modifiers: .command)
        .buttonStyle(.borderedProminent)
        .tint(empty && !busy ? Color.sySlate : nil)
        .disabled(empty || busy)
        .help(empty ? "Write a comment to send it" : "Send comment (⌘↩)")
    }
}

func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let u = error as? URLError, u.code == .cancelled { return true }
    let ns = error as NSError
    return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
}

struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private struct DeckActiveKey: LayoutValueKey { static let defaultValue = false }
private struct DeckIDKey: LayoutValueKey { static let defaultValue: AnyHashable? = nil }

extension View {
    func deckPage<ID: Hashable>(_ id: ID, active: Bool) -> some View {
        layoutValue(key: DeckIDKey.self, value: AnyHashable(id)).layoutValue(key: DeckActiveKey.self, value: active)
    }
}

// Stacks pages that stay alive while hidden. The deck always takes exactly the proposed size and
// never asks pages for theirs, so a hidden page can't stretch the window; a hidden page keeps the
// size it last had on screen, so resizing the visible one doesn't re-lay-out the others.
struct PageDeck: Layout {
    func makeCache(subviews: Subviews) -> [AnyHashable: CGSize] { [:] }
    func updateCache(_ cache: inout [AnyHashable: CGSize], subviews: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [AnyHashable: CGSize]) -> CGSize {
        if let w = proposal.width, let h = proposal.height, w.isFinite, h.isFinite { return CGSize(width: w, height: h) }
        let active = subviews.first { $0[DeckActiveKey.self] } ?? subviews.first
        let fit = active?.sizeThatFits(proposal) ?? .zero
        let w = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? fit.width
        let h = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? fit.height
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [AnyHashable: CGSize]) {
        for subview in subviews {
            let id = subview[DeckIDKey.self]
            var size = bounds.size
            if subview[DeckActiveKey.self] {
                if let id { cache[id] = size }
            } else if let id, let kept = cache[id] {
                size = kept
            } else if let id {
                cache[id] = size
            }
            subview.place(at: bounds.origin, proposal: ProposedViewSize(size))
        }
    }
}
