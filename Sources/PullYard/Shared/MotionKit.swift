import AppKit
import SwiftUI

extension Motion {
    static func curve(_ duration: Double) -> Animation { .timingCurve(0.22, 1, 0.36, 1, duration: duration) }

    static var complete: Animation? { reduced ? nil : curve(Dur.slow) }
    static var settle: Animation? { reduced ? nil : curve(Dur.base) }
    static var count: Animation? { reduced ? nil : curve(Dur.fast) }
    static var arriveFade: Animation { .easeOut(duration: Dur.arrive) }
}

extension Motion.Dur {
    static let arrive = 1.2
    static let dwell = 0.6
    static let hold = 0.9
}

struct DrawOnCheckShape: Shape {
    var progress: Double
    var ring = true

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let box = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        var out = Path()
        let ringEnd = ring ? min(1, progress / 0.62) : 1
        if ring, ringEnd > 0 {
            var circle = Path()
            circle.addArc(center: CGPoint(x: box.midX, y: box.midY), radius: side / 2, startAngle: .degrees(-90), endAngle: .degrees(270), clockwise: false)
            out.addPath(circle.trimmedPath(from: 0, to: ringEnd))
        }
        let tickStart = ring ? 0.38 : 0
        let tickEnd = min(1, max(0, (progress - tickStart) / (1 - tickStart)))
        if tickEnd > 0 {
            var tick = Path()
            tick.move(to: CGPoint(x: box.minX + side * 0.29, y: box.minY + side * 0.53))
            tick.addLine(to: CGPoint(x: box.minX + side * 0.44, y: box.minY + side * 0.67))
            tick.addLine(to: CGPoint(x: box.minX + side * 0.72, y: box.minY + side * 0.37))
            out.addPath(tick.trimmedPath(from: 0, to: tickEnd))
        }
        return out
    }
}

struct DrawOnCheck: View {
    var size: CGFloat = 14
    var color: Color = .ghGreen
    var ring = true
    var play = true
    var lineWidth: CGFloat?
    @State private var progress: Double = 0

    var body: some View {
        DrawOnCheckShape(progress: progress, ring: ring)
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth ?? max(1.4, size / 9), lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .onAppear {
                guard progress < 1 else { return }
                if play, let animation = Motion.complete {
                    withAnimation(animation) { progress = 1 }
                } else {
                    progress = 1
                }
            }
            .accessibilityHidden(true)
    }
}

struct CompletionMark: View {
    var size: CGFloat = 14
    var color: Color = .ghGreen
    var play: Bool

    var body: some View {
        if play {
            DrawOnCheck(size: size, color: color)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: size))
                .foregroundStyle(color)
        }
    }
}

struct AgentDoneDot: View {
    var play = false
    var color: Color = .syAccent
    @State private var ring: Double = 1
    @State private var filled = true

    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0, to: ring)
                .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 9, height: 9)
                .opacity(filled ? 0 : 1)
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .opacity(filled ? 1 : 0)
        }
        .frame(width: 10, height: 10)
        .onAppear {
            guard play, !Motion.reduced else { return }
            ring = 0.34
            filled = false
            withAnimation(Motion.curve(Motion.Dur.slow)) { ring = 1 } completion: {
                withAnimation(Motion.curve(Motion.Dur.fast)) { filled = true }
            }
        }
        .accessibilityHidden(true)
    }
}

struct LiveDashedCircle: View {
    var color: Color = .ghYellow

    var body: some View {
        Group {
            if #available(macOS 15, *) {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(color)
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: !Motion.reduced)
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(color)
                    .symbolEffect(.pulse, options: .repeating, isActive: !Motion.reduced)
            }
        }
        .accessibilityLabel("Running")
    }
}

struct ElapsedText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(Self.format(context.date.timeIntervalSince(since)))
                .monospacedDigit()
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

struct ArrivedEdgeLayer: View {
    var color: Color = .sySky

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(color).frame(width: 3)
            Rectangle().fill(color.opacity(0.10))
        }
        .allowsHitTesting(false)
    }
}

struct ArrivedEdge: ViewModifier {
    let play: Bool
    var radius: CGFloat = 8
    var color: Color = .sySky
    @State private var glow = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if glow {
                    ArrivedEdgeLayer(color: color)
                        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                        .transition(.opacity)
                }
            }
            .onAppear { if play { start() } }
            .onChange(of: play) { _, now in if now { start() } }
    }

    private func start() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { glow = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.Dur.arrive))
            withAnimation(Motion.arriveFade) { glow = false }
        }
    }
}

struct DwellText: View {
    let text: String
    var dwell: Double = Motion.Dur.dwell
    @State private var shown: String?
    @State private var changedAt = Date.distantPast
    @State private var pending: Task<Void, Never>?

    var body: some View {
        let value = shown ?? text
        ZStack(alignment: .leading) {
            Text(value)
                .id(value)
                .transition(Motion.reduced ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity.combined(with: .offset(y: -4))))
        }
        .clipped()
        .onAppear {
            if shown == nil {
                shown = text
                changedAt = Date()
            }
        }
        .onChange(of: text) { _, next in schedule(next) }
        .onDisappear { pending?.cancel() }
    }

    private func schedule(_ next: String) {
        pending?.cancel()
        let wait = dwell - Date().timeIntervalSince(changedAt)
        if wait <= 0 {
            swap(next)
            return
        }
        pending = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            swap(next)
        }
    }

    private func swap(_ next: String) {
        guard next != shown else { return }
        changedAt = Date()
        withAnimation(Motion.settle) { shown = next }
    }
}

enum AsyncButtonPhase: Equatable {
    case idle, busy, done
}

struct BusyLabel: View {
    let title: String
    let busyTitle: String
    let busy: Bool

    var body: some View {
        ZStack {
            Text(title).hidden()
            Text(busyTitle).padding(.leading, 16).hidden()
            if busy {
                HStack(spacing: 5) {
                    PYLoader(size: 11, label: busyTitle, fadeIn: false)
                    Text(busyTitle)
                }
            } else {
                Text(title)
            }
        }
    }
}

struct PYAsyncButton: View {
    let title: String
    let busyTitle: String
    var doneTitle: String?
    var role: ButtonRole?
    let action: () async -> Bool
    @State private var phase: AsyncButtonPhase = .idle

    init(_ title: String, busy busyTitle: String, done doneTitle: String? = nil, role: ButtonRole? = nil, action: @escaping () async -> Bool) {
        self.title = title
        self.busyTitle = busyTitle
        self.doneTitle = doneTitle
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role) {
            guard phase == .idle else { return }
            run()
        } label: {
            ZStack {
                Text(title).hidden()
                Text(busyTitle).padding(.leading, 16).hidden()
                if let doneTitle { Text(doneTitle).padding(.leading, 16).hidden() }
                label
            }
        }
        .disabled(phase == .busy)
        .accessibilityLabel(phase == .busy ? busyTitle : phase == .done ? (doneTitle ?? title) : title)
    }

    @ViewBuilder
    private var label: some View {
        switch phase {
        case .idle:
            Text(title)
        case .busy:
            HStack(spacing: 5) {
                PYLoader(size: 11, label: busyTitle, fadeIn: false)
                Text(busyTitle)
            }
        case .done:
            HStack(spacing: 5) {
                DrawOnCheck(size: 11, color: .primary, ring: false)
                Text(doneTitle ?? title)
            }
        }
    }

    private func run() {
        phase = .busy
        Task { @MainActor in
            let ok = await action()
            guard ok, doneTitle != nil else {
                phase = .idle
                return
            }
            phase = .done
            try? await Task.sleep(for: .seconds(Motion.Dur.hold))
            phase = .idle
        }
    }
}

struct CopyGlyph: View {
    let copied: Bool
    var icon = "doc.on.doc"
    var size: CGFloat = 11
    var color: Color = .syMuted

    var body: some View {
        ZStack {
            if copied {
                DrawOnCheck(size: size, color: .ghGreen, ring: false)
                    .transition(.opacity)
            } else {
                Image(systemName: icon)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(color)
                    .transition(.opacity)
            }
        }
        .frame(width: size + 3, height: size + 3)
    }
}

@Observable
@MainActor
final class CopyFeedback {
    private(set) var copied = false
    @ObservationIgnored private var reset: Task<Void, Never>?

    func copy(_ value: String) {
        copyToPasteboard(value, announce: false)
        reset?.cancel()
        withAnimation(Motion.quick) { copied = true }
        reset = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.Dur.arrive))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.fade) { copied = false }
        }
    }
}

struct PYPress: ButtonStyle {
    var radius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        PYPressBody(configuration: configuration, radius: radius)
    }
}

private struct PYPressBody: View {
    let configuration: ButtonStyleConfiguration
    let radius: CGFloat
    @Environment(\.isFocused) private var focused

    var body: some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.syText.opacity(configuration.isPressed ? 0.06 : 0))
                    .allowsHitTesting(false)
            }
            .pyFocusRing(focused && NSApp.isFullKeyboardAccessEnabled, radius: radius)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

extension View {
    func pyFocusRing(_ focused: Bool, radius: CGFloat = 8) -> some View {
        overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.syAccent, lineWidth: 2)
                .padding(-2)
                .opacity(focused ? 1 : 0)
                .allowsHitTesting(false)
        }
        .focusEffectDisabled()
    }

    func arrivedEdge(_ play: Bool, radius: CGFloat = 8, color: Color = .sySky) -> some View {
        modifier(ArrivedEdge(play: play, radius: radius, color: color))
    }

    func countTransition(_ value: Int) -> some View {
        contentTransition(Motion.reduced ? ContentTransition.identity : .numericText(value: Double(value)))
            .animation(Motion.count, value: value)
    }
}

struct SkeletonRows: View {
    var count = 7
    var avatar = true
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(0..<count, id: \.self) { i in
                HStack(alignment: .top, spacing: 10) {
                    if avatar { Circle().fill(Color.syLine).frame(width: 22, height: 22) }
                    VStack(alignment: .leading, spacing: 7) {
                        ShimmerBar(width: nil, height: 11, radius: 4)
                            .frame(maxWidth: [220, 180, 240, 160, 200, 190, 230][i % 7], alignment: .leading)
                        ShimmerBar(width: nil, height: 9, radius: 4)
                            .frame(maxWidth: [120, 140, 100, 130, 110, 150, 90][i % 7], alignment: .leading)
                    }
                    Spacer(minLength: 0)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(shown ? 1 : 0)
        .task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            withAnimation(.easeOut(duration: Motion.Dur.fast)) { shown = true }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}
