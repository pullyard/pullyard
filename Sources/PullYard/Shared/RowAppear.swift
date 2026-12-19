import SwiftUI

enum RowAppearMode {
    case cascade, refresh, append, silent
}

enum RowEntrance {
    case cascade(delay: Double)
    case insert
    case highlight
}

struct RowDelta: Equatable {
    let added: Int
    let changed: Int
    let at: Date

    var summary: String {
        var parts: [String] = []
        if added > 0 { parts.append("\(added) new") }
        if changed > 0 { parts.append("\(changed) changed") }
        return parts.isEmpty ? "No changes" : parts.joined(separator: " · ")
    }
}

@Observable
@MainActor
final class RowAppearTracker {
    private static var registry: [String: RowAppearTracker] = [:]
    private static let cascadeLimit = 8
    private static let stagger = 0.03

    private(set) var epoch = 0
    private(set) var lastDelta: RowDelta?
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var signatures: [String: String] = [:]
    @ObservationIgnored private var changed: [String: Date] = [:]
    @ObservationIgnored private var cascade: [String: Int] = [:]
    @ObservationIgnored private var fresh: [String: Date] = [:]
    @ObservationIgnored private var cascadeStart = Date.distantPast

    init() {}

    static func shared(_ key: String) -> RowAppearTracker {
        if let t = registry[key] { return t }
        let t = RowAppearTracker()
        registry[key] = t
        return t
    }

    static func resetAll() {
        registry.values.forEach { $0.reset() }
        registry = [:]
    }

    var isEmpty: Bool { seen.isEmpty }

    func seed<S: Sequence>(_ ids: S) where S.Element == String {
        ingest(ids, mode: seen.isEmpty ? .silent : .refresh)
    }

    func ingest<S: Sequence>(_ ids: S, mode: RowAppearMode, signatures sigs: [String: String] = [:]) where S.Element == String {
        let list = Array(ids)
        var mode = mode
        if mode == .refresh, seen.isEmpty { mode = .cascade }
        switch mode {
        case .cascade:
            cascade = [:]
            fresh = [:]
            changed = [:]
            lastDelta = nil
            for (i, id) in list.prefix(Self.cascadeLimit).enumerated() { cascade[id] = i }
            cascadeStart = Date()
        case .refresh:
            let now = Date()
            var added = 0
            var touched = 0
            for id in list {
                if !seen.contains(id) {
                    fresh[id] = now
                    added += 1
                } else if let sig = sigs[id], let old = signatures[id], old != sig {
                    changed[id] = now
                    touched += 1
                }
            }
            lastDelta = RowDelta(added: added, changed: touched, at: now)
        case .append, .silent:
            break
        }
        signatures.merge(sigs) { _, new in new }
        seen.formUnion(list)
        epoch += 1
    }

    func isChanged(_ id: String) -> Bool {
        changed[id].map { Date().timeIntervalSince($0) < 60 } ?? false
    }

    func isPending(_ id: String) -> Bool {
        if cascade[id] != nil { return true }
        if let at = fresh[id] { return Date().timeIntervalSince(at) < 1 }
        return false
    }

    func claim(_ id: String) -> RowEntrance? {
        if let i = cascade.removeValue(forKey: id) {
            let elapsed = Date().timeIntervalSince(cascadeStart)
            return .cascade(delay: max(0, Double(i) * Self.stagger - elapsed))
        }
        if let at = fresh.removeValue(forKey: id) {
            let age = Date().timeIntervalSince(at)
            if age < 1 { return .insert }
            return age < 60 ? .highlight : nil
        }
        if let at = changed.removeValue(forKey: id) {
            return Date().timeIntervalSince(at) < 60 ? .highlight : nil
        }
        return nil
    }

    func reset() {
        seen = []
        cascade = [:]
        fresh = [:]
        changed = [:]
        signatures = [:]
        lastDelta = nil
        epoch += 1
    }
}

struct RowAppear: ViewModifier {
    let id: String
    let tracker: RowAppearTracker
    var bleed: EdgeInsets
    var radius: CGFloat?
    @State private var entered: Bool?
    @State private var glow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let visible = entered ?? !tracker.isPending(id)
        content
            .opacity(visible ? 1 : 0)
            .offset(x: visible || reduceMotion ? 0 : 8)
            .background {
                if glow, radius == nil { glowLayer.padding(bleed) }
            }
            .overlay {
                if glow, let radius { glowLayer.clipShape(RoundedRectangle(cornerRadius: radius)) }
            }
            .onAppear(perform: run)
            .onChange(of: tracker.epoch) { run() }
    }

    private var glowLayer: some View {
        ArrivedEdgeLayer().transition(.opacity)
    }

    private func run() {
        guard let entrance = tracker.claim(id) else {
            if entered == nil { entered = true }
            return
        }
        switch entrance {
        case .cascade(let delay):
            slideIn(Motion.rowIn(delay: delay))
        case .insert:
            slideIn(Motion.insert)
            fadeGlow()
        case .highlight:
            entered = true
            fadeGlow()
        }
    }

    private func slideIn(_ animation: Animation) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { entered = false }
        DispatchQueue.main.async {
            withAnimation(animation) { entered = true }
        }
    }

    private func fadeGlow() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { glow = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.Dur.arrive))
            withAnimation(Motion.arriveFade) { glow = false }
        }
    }
}

extension View {
    func rowAppear(_ id: String, _ tracker: RowAppearTracker, bleed: EdgeInsets = EdgeInsets(top: -4, leading: -10, bottom: -4, trailing: -10), radius: CGFloat? = nil) -> some View {
        modifier(RowAppear(id: id, tracker: tracker, bleed: bleed, radius: radius))
    }
}
