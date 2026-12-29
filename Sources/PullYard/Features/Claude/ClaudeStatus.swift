import AppKit
import Foundation
import SwiftUI

enum ProcessMemory {
    struct Entry {
        let ppid: pid_t
        let rss: Int
    }

    static func snapshot() -> [pid_t: Entry] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid=,rss="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) { [weak p] in
            if p?.isRunning == true { p?.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var map: [pid_t: Entry] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 3, let pid = pid_t(f[0]), let ppid = pid_t(f[1]), let rss = Int(f[2]) else { continue }
            map[pid] = Entry(ppid: ppid, rss: rss * 1024)
        }
        return map
    }

    static func treeBytes(_ root: pid_t, in snap: [pid_t: Entry]) -> Int {
        guard root > 0, let rootEntry = snap[root] else { return 0 }
        var children: [pid_t: [pid_t]] = [:]
        for (pid, e) in snap { children[e.ppid, default: []].append(pid) }
        var total = rootEntry.rss
        var stack = children[root] ?? []
        var seen: Set<pid_t> = [root]
        while let pid = stack.popLast() {
            guard seen.insert(pid).inserted, let e = snap[pid] else { continue }
            total += e.rss
            stack += children[pid] ?? []
        }
        return total
    }

    static func format(_ bytes: Int) -> String {
        let mb = Double(bytes) / 1_048_576
        return mb >= 1024 ? String(format: "%.1f ", mb / 1024) + "GB" : "\(Int(mb.rounded())) " + "MB"
    }
}

enum ProjectPalette {
    private static let colors: [Color] = [
        .sySky,
        .syViolet,
        .syCoral,
        Color(nsColor: .systemOrange),
        .syTeal,
        .syGreen,
        .syIndigo,
        .syAmber
    ]

    static func color(for path: String) -> Color {
        var h: UInt64 = 1469598103934665603
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return colors[Int(h % UInt64(colors.count))]
    }
}

enum BranchStyle {
    static func color(_ branch: String) -> Color {
        let b = branch.lowercased()
        if ["main", "master", "develop", "dev", "staging", "release"].contains(b) { return .sySlate }
        if b.hasPrefix("feat") || b.hasPrefix("feature") { return .syGreen }
        if b.hasPrefix("fix") || b.hasPrefix("hotfix") || b.hasPrefix("bug") { return .syAmber }
        if b.hasPrefix("chore") || b.hasPrefix("refactor") || b.hasPrefix("docs") { return .syTeal }
        if b.range(of: "^[a-z]+-[0-9]+", options: .regularExpression) != nil { return .syViolet }
        return .syMuted
    }
}

struct BranchTag: View {
    let name: String

    var body: some View {
        let c = BranchStyle.color(name)
        HStack(spacing: 3) {
            Image(systemName: "arrow.branch").imageScale(.small)
            Text(name).lineLimit(1).truncationMode(.middle)
        }
        .font(.syCaption)
        .foregroundStyle(c)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(c.opacity(0.12)))
    }
}

struct PRTag: View {
    let number: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "arrow.triangle.pull").imageScale(.small)
            Text(verbatim: "#\(number)")
        }
        .font(.syCaption.monospaced())
        .foregroundStyle(Color.syDim)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.syText.opacity(0.06)))
    }
}

enum ClaudeTabState {
    case working, waiting, active, sleeping, stopped

    var color: Color {
        switch self {
        case .working: return .syMuted
        case .waiting: return .syAmber
        case .active: return .syMuted
        case .sleeping: return .syDim
        case .stopped: return .syDim
        }
    }

    var icon: String {
        switch self {
        case .working: return "bolt.fill"
        case .waiting: return "hand.raised.fill"
        case .active: return "circle.fill"
        case .sleeping: return "moon.zzz.fill"
        case .stopped: return "stop.circle"
        }
    }

    var title: String {
        switch self {
        case .working: return "Working"
        case .waiting: return "Needs you"
        case .active: return "Active"
        case .sleeping: return "Sleeping"
        case .stopped: return "Stopped"
        }
    }

    var help: String {
        switch self {
        case .sleeping: return "Process stopped, memory freed. A new message resumes the session."
        case .active: return "Process is running and uses memory. Sleeps after idle time."
        default: return title
        }
    }
}

struct TabStateBadge: View {
    let state: ClaudeTabState
    var memory: Int?
    var compact = false

    var body: some View {
        HStack(spacing: 4) {
            if state == .working {
                PYLoader(size: 11, label: "Working")
            } else {
                Image(systemName: state.icon).font(.system(size: state == .active ? 6 : 9)).accessibilityLabel(state.title).accessibilityHidden(!compact)
            }
            if !compact {
                Text(state.title)
                if let memory, memory > 0, state != .sleeping {
                    Text("· " + ProcessMemory.format(memory)).foregroundStyle(Color.syMuted)
                }
            }
        }
        .font(.syCaption)
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(state.color)
        .help(state.help + (memory.map { $0 > 0 ? " — " + ProcessMemory.format($0) : "" } ?? ""))
    }
}

enum SessionIndicator {
    case none, working, done, waiting

    @MainActor init(tab: ClaudeTab) {
        switch tab.state {
        case .waiting: self = .waiting
        case .working: self = .working
        default: self = tab.unread ? .done : .none
        }
    }

    @MainActor init(closed session: ClaudeSessionInfo, now: Date = Date()) {
        if now.timeIntervalSince(session.modified) < 15 { self = .working; return }
        self = SessionSeen.shared.isUnread(session.id, modified: session.replied ?? session.modified) ? .done : .none
    }

    var help: String {
        switch self {
        case .none: return ""
        case .working: return "Agent is working"
        case .done: return "Finished, not opened yet"
        case .waiting: return "Agent is waiting for you"
        }
    }
}

enum BrandMark {
    static let violet = Color(red: 0.655, green: 0.545, blue: 0.980)
    static let sky = Color(red: 0.220, green: 0.741, blue: 0.973)
    static let hullTop = Color(red: 0.984, green: 0.443, blue: 0.522)
    static let hullBottom = Color(red: 0.839, green: 0.122, blue: 0.306)
    static var branches: AngularGradient { AngularGradient(colors: [violet, sky, violet], center: .center) }
}

struct SessionIndicatorDot: View {
    let indicator: SessionIndicator
    @State private var justFinished = false

    var body: some View {
        content
            .frame(width: 14, height: 14)
            .onChange(of: indicator) { was, now in
                let finished: Bool = was == .working && now == .done
                justFinished = finished
            }
            .help(indicator.help)
            .accessibilityLabel(indicator.help)
    }

    @ViewBuilder
    private var content: some View {
        switch indicator {
        case .none:
            Color.clear
        case .working:
            PYLoader(size: 11, label: "Working", fadeIn: false)
        case .done:
            AgentDoneDot(play: justFinished)
        case .waiting:
            ZStack {
                IndicatorLayerView(kind: .pulse).frame(width: 12, height: 12)
                Circle().fill(Color.syCoralFill)
                Text("?").font(.system(size: 8, weight: .semibold)).foregroundStyle(Color.syOnCoral)
            }
            .frame(width: 12, height: 12)
        }
    }
}

struct AgentTabGlyph: View {
    let state: ClaudeTabState
    let unread: Bool
    @State private var justFinished = false

    var body: some View {
        Group {
            if unread && state != .working && state != .waiting {
                AgentDoneDot(play: justFinished)
            } else {
                SessionStateGlyph(state: state)
            }
        }
        .frame(width: 14, height: 14)
        .onChange(of: state) { was, now in
            guard was == .working, now != .working, now != .waiting else { return }
            justFinished = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                justFinished = false
            }
        }
        .help(unread && state != .working && state != .waiting ? SessionIndicator.done.help : state.help)
    }
}

struct IndicatorLayerView: NSViewRepresentable {
    enum Kind { case spinner, pulse }
    let kind: Kind

    func makeNSView(context: Context) -> IndicatorLayerNSView { IndicatorLayerNSView(kind: kind) }
    func updateNSView(_ view: IndicatorLayerNSView, context: Context) {}
}

final class IndicatorLayerNSView: NSView {
    private let kind: IndicatorLayerView.Kind
    private let content = CALayer()
    private var pulsed = false

    init(kind: IndicatorLayerView.Kind) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(content)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        build()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        build()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        build()
    }

    private func build() {
        guard bounds.width > 0 else { return }
        content.sublayers?.forEach { $0.removeFromSuperlayer() }
        content.removeAllAnimations()
        content.frame = bounds
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch kind {
        case .spinner:
            let rect = bounds.insetBy(dx: 1, dy: 1)
            var trackColor = NSColor.syAccent.cgColor
            var arcColor = trackColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                trackColor = NSColor.syAccent.withAlphaComponent(0.2).cgColor
                arcColor = NSColor.syAccent.cgColor
            }
            let track = CAShapeLayer()
            track.path = CGPath(ellipseIn: rect, transform: nil)
            track.fillColor = nil
            track.strokeColor = trackColor
            track.lineWidth = 2
            content.addSublayer(track)
            let arc = CAShapeLayer()
            arc.frame = bounds
            arc.path = CGPath(ellipseIn: rect, transform: nil)
            arc.fillColor = nil
            arc.strokeColor = arcColor
            arc.lineWidth = 2
            arc.lineCap = .round
            arc.strokeEnd = 0.34
            let spinner = CALayer()
            spinner.frame = bounds
            spinner.addSublayer(arc)
            content.addSublayer(spinner)
            guard !reduced else { return }
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 1
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            spinner.add(spin, forKey: "spin")
        case .pulse:
            let ring = CAShapeLayer()
            ring.frame = bounds
            ring.path = CGPath(ellipseIn: bounds, transform: nil)
            var ringColor = NSColor.syCoral.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance { ringColor = NSColor.syCoral.withAlphaComponent(0.3).cgColor }
            ring.fillColor = ringColor
            content.addSublayer(ring)
            guard !reduced, !pulsed else {
                ring.opacity = 0
                return
            }
            guard window != nil else { return }
            pulsed = true
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 1.7
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = 1.4
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.3, 1)
            group.repeatCount = 3
            group.isRemovedOnCompletion = false
            ring.add(group, forKey: "pulse")
        }
    }
}

@Observable
@MainActor
final class SessionSeen {
    static let shared = SessionSeen()
    private static let key = "agents.seen"
    private static let baselineKey = "agents.seenBaseline"
    private var seen: [String: Date]
    private let baseline: Date

    private init() {
        let d = UserDefaults.standard
        if let b = d.object(forKey: Self.baselineKey) as? Date {
            baseline = b
        } else {
            baseline = Date()
            d.set(baseline, forKey: Self.baselineKey)
        }
        seen = (d.dictionary(forKey: Self.key) as? [String: Date]) ?? [:]
    }

    private var forced = Set(UserDefaults.standard.stringArray(forKey: "agents.forcedUnread") ?? [])

    func isUnread(_ id: String, modified: Date) -> Bool {
        if forced.contains(id) { return true }
        return modified > baseline && modified > (seen[id] ?? .distantPast).addingTimeInterval(2)
    }

    func markUnread(_ id: String) {
        guard !id.isEmpty else { return }
        forced.insert(id)
        UserDefaults.standard.set(Array(forced), forKey: "agents.forcedUnread")
    }

    func mark(_ id: String) {
        guard !id.isEmpty else { return }
        if forced.remove(id) != nil { UserDefaults.standard.set(Array(forced), forKey: "agents.forcedUnread") }
        if let last = seen[id], Date().timeIntervalSince(last) < 1 { return }
        seen[id] = Date()
        if seen.count > 600 {
            for (k, _) in seen.sorted(by: { $0.value < $1.value }).prefix(seen.count - 500) { seen[k] = nil }
        }
        UserDefaults.standard.set(seen, forKey: Self.key)
    }
}

enum AgentGrouping: String, CaseIterable, Identifiable {
    case folder, account, none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .folder: return "Folder"
        case .account: return "Account"
        case .none: return "None"
        }
    }
}

@Observable
@MainActor
final class AgentSessionPrefs {
    static let shared = AgentSessionPrefs()
    private(set) var pinned: [String]
    private(set) var titles: [String: String]
    private(set) var archived: Set<String>
    private(set) var projectOrder: [String]
    private(set) var detached: Set<String>
    /// PullYard-only display names for project folders, keyed by path.
    private(set) var projectNames: [String: String]
    var grouping: AgentGrouping {
        didSet { UserDefaults.standard.set(grouping.rawValue, forKey: "agents.grouping") }
    }

    private init() {
        let d = UserDefaults.standard
        pinned = d.stringArray(forKey: "agents.pinned") ?? []
        titles = (d.dictionary(forKey: "agents.titles") as? [String: String]) ?? [:]
        archived = Set(d.stringArray(forKey: "agents.archived") ?? [])
        projectOrder = d.stringArray(forKey: "agents.projectOrder") ?? []
        detached = Set(d.stringArray(forKey: "agents.detached") ?? [])
        projectNames = (d.dictionary(forKey: "agents.projectNames") as? [String: String]) ?? [:]
        grouping = AgentGrouping(rawValue: d.string(forKey: "agents.grouping") ?? "") ?? .folder
    }

    func ordered(_ projects: [ClaudeProject]) -> [ClaudeProject] {
        guard !projectOrder.isEmpty else { return projects }
        let rank = Dictionary(projectOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = projects.filter { rank[$0.id] == nil }
        let known = projects.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return fresh + known
    }

    func adopt(_ ids: [String]) {
        let known = Set(projectOrder)
        let fresh = ids.filter { !known.contains($0) }
        guard !fresh.isEmpty else { return }
        projectOrder = fresh + projectOrder
        UserDefaults.standard.set(projectOrder, forKey: "agents.projectOrder")
    }

    func place(_ id: String, before target: String, in visible: [ClaudeProject]) {
        guard id != target else { return }
        var order = ordered(visible).map(\.id)
        guard let from = order.firstIndex(of: id), let original = order.firstIndex(of: target) else { return }
        order.remove(at: from)
        guard let to = order.firstIndex(of: target) else { return }
        order.insert(id, at: from < original ? to + 1 : to)
        saveOrder(order)
    }

    func move(_ id: String, by delta: Int, in visible: [ClaudeProject]) {
        var order = ordered(visible).map(\.id)
        guard let i = order.firstIndex(of: id) else { return }
        let j = min(max(i + delta, 0), order.count - 1)
        guard i != j else { return }
        order.swapAt(i, j)
        saveOrder(order)
    }

    func sortAlphabetically(_ visible: [ClaudeProject]) {
        saveOrder(visible.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.id))
    }

    private func saveOrder(_ order: [String]) {
        projectOrder = order + projectOrder.filter { !order.contains($0) }
        UserDefaults.standard.set(projectOrder, forKey: "agents.projectOrder")
    }

    func isDetached(_ id: String) -> Bool { detached.contains(id) }

    func setDetached(_ id: String, _ value: Bool) {
        if value { detached.insert(id) } else { detached.remove(id) }
        UserDefaults.standard.set(Array(detached), forKey: "agents.detached")
    }

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    func setPinned(_ id: String, _ value: Bool) {
        guard !id.isEmpty, isPinned(id) != value else { return }
        togglePin(id)
    }

    func togglePin(_ id: String) {
        if let i = pinned.firstIndex(of: id) { pinned.remove(at: i) } else { pinned.insert(id, at: 0) }
        UserDefaults.standard.set(pinned, forKey: "agents.pinned")
    }

    func title(_ s: ClaudeSessionInfo) -> String { titles[s.id] ?? s.title }

    func rename(_ id: String, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        titles[id] = t.isEmpty ? nil : t
        UserDefaults.standard.set(titles, forKey: "agents.titles")
    }

    func projectName(_ path: String) -> String? { projectNames[path] }

    func renameProject(_ path: String, to name: String?) {
        let t = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        projectNames[path] = t.isEmpty || t == (path as NSString).lastPathComponent ? nil : t
        UserDefaults.standard.set(projectNames, forKey: "agents.projectNames")
    }

    func isArchived(_ s: ClaudeSessionInfo) -> Bool { archived.contains(s.id) || s.archived }

    func setArchived(_ id: String, _ value: Bool) {
        if value { archived.insert(id); pinned.removeAll { $0 == id } } else { archived.remove(id) }
        UserDefaults.standard.set(Array(archived), forKey: "agents.archived")
        UserDefaults.standard.set(pinned, forKey: "agents.pinned")
    }
}

/// A faint grey band that keeps sweeping across a working session's title, so a busy agent
/// reads as alive at a glance. Off when the agent is idle or Reduce Motion is on.
struct WorkingWave: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(WorkingWave.enabledKey) private var enabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Settings › Agents: "Animate working session titles".
    static let enabledKey = "agents.titleWave"
    private static let period = 2.4

    func body(content: Content) -> some View {
        if !enabled || !active || reduceMotion {
            content
        } else if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.modifier(GlassTitleWave())
        } else if active && !reduceMotion {
            content.overlay {
                TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let phase = t.truncatingRemainder(dividingBy: Self.period) / Self.period
                    // Ease the sweep so the band glides in, crosses and drifts out like a wave.
                    let eased = 0.5 - cos(phase * .pi) / 2
                    GeometryReader { g in
                        let band = max(70, g.size.width * 0.55)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: Color.syMuted.opacity(0.25), location: 0.25),
                                .init(color: Color.syMuted.opacity(0.45), location: 0.5),
                                .init(color: Color.syMuted.opacity(0.25), location: 0.75),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: band, height: g.size.height)
                        .offset(x: -band + (g.size.width + band) * eased)
                    }
                    .allowsHitTesting(false)
                }
                .mask(content)
            }
        } else {
            content
        }
    }
}

extension View {
    func workingWave(_ active: Bool) -> some View { modifier(WorkingWave(active: active)) }
}

/// The mockup's `.wave`: a dim band sweeps through the title text (text → dim → text, 2.6 s,
/// linear). Driven by a Core Animation repeat (offset animation), so SwiftUI does not rebuild
/// anything per frame.
private struct GlassTitleWave: ViewModifier {
    @State private var go = false

    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { g in
                let w = max(g.size.width, 1)
                LinearGradient(
                    stops: [
                        .init(color: .syText, location: 0),
                        .init(color: .syText, location: 0.38),
                        .init(color: .syDim, location: 0.5),
                        .init(color: .syText, location: 0.62),
                        .init(color: .syText, location: 1),
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
                .frame(width: w * 2.6)
                .offset(x: go ? 0 : -w * 1.6) // dim band moves from before the title's start to past its end
                .animation(.linear(duration: 2.6).repeatForever(autoreverses: false), value: go)
            }
            .mask(content)
            .allowsHitTesting(false)
        }
        .onAppear { go = true }
    }
}

/// The mockup's working spinner: an 11pt ring (line colour) whose top quarter is the text
/// colour, rotating via a Core Animation repeat.
struct GlassSpinner: View {
    var size: CGFloat = 11
    @State private var spin = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(Color.syLineStrong, lineWidth: 1.5)
            Circle().trim(from: 0, to: 0.25).stroke(Color.syText, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(reduceMotion ? nil : .linear(duration: 1).repeatForever(autoreverses: false), value: spin)
        }
        .frame(width: size, height: size)
        .onAppear { spin = true }
    }
}

/// The Agents sidebar icon while any agent is working: a little sailboat rocking on a moving wave.
struct AgentShipIcon: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let side = TextZoom.shared.size(21)
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            ZStack(alignment: .bottom) {
                Image(systemName: "sailboat.fill")
                    .font(.syIcon(12, weight: .regular))
                    .foregroundStyle(color)
                    .rotationEffect(.degrees(sin(t * 2.2) * 9), anchor: .bottom)
                    .offset(y: -3.5 + sin(t * 2.2 + 1.2) * 1.2)
                AgentWaveLine(phase: t * 3.2)
                    .stroke(Color.sySky.opacity(0.9), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    .frame(width: side - 3, height: 4)
                    .padding(.bottom, 1)
            }
            .frame(width: side, height: side)
        }
        .frame(width: side, height: side)
        .help("Agents are working")
        .accessibilityHidden(true)
    }
}

private struct AgentWaveLine: Shape {
    var phase: Double

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let mid = rect.midY
        let amp = rect.height / 2
        let steps = 24
        for i in 0...steps {
            let x = rect.minX + rect.width * CGFloat(i) / CGFloat(steps)
            let y = mid + amp * CGFloat(sin(Double(i) / Double(steps) * .pi * 3 - phase))
            if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
        }
        return p
    }
}
