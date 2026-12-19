import SwiftUI

enum TokenFormat {
    static func short(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: n % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(n) / 1_000_000) }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

    static func color(_ name: String, kind: String) -> Color {
        if kind == "free" { return .clear }
        if kind == "buffer" || kind == "deferred" { return Color.syDim.opacity(0.5) }
        switch name {
        case "claude": return .syCoral
        case "warning": return .syAmber
        case "error": return .syRed
        case "inactive": return Color.syMuted.opacity(0.6)
        case "promptBorder": return .sySlate
        default:
            if name.hasPrefix("green") { return .syGreen }
            if name.hasPrefix("purple") { return .syViolet }
            if name.hasPrefix("blue") { return .syAccent }
            if name.hasPrefix("red") { return .syRed }
            if name.hasPrefix("orange") { return .syAmber }
            if name.hasPrefix("pink") { return .syCoral }
            if name.hasPrefix("cyan") { return .sySky }
            return .syTeal
        }
    }

    static func resets(_ date: Date?) -> String {
        guard let date else { return "" }
        let interval = date.timeIntervalSinceNow
        if interval <= 0 { return "Resetting" }
        if interval < 24 * 3600 {
            let h = Int(interval) / 3600, m = (Int(interval) % 3600) / 60
            return h > 0 ? "Resets in \(h) hr \(m) min" : "Resets in \(m) min"
        }
        let f = DateFormatter()
        f.locale = .app
        f.setLocalizedDateFormatFromTemplate("EEE jj:mm")
        return "Resets " + f.string(from: date)
    }

    static func windowTitle(_ key: String) -> String {
        switch key {
        case "five_hour": return "Session limit"
        case "seven_day": return "Weekly · all models"
        default:
            let model = key.replacingOccurrences(of: "seven_day_", with: "").replacingOccurrences(of: "_", with: " ").capitalized
            return key.hasPrefix("seven_day") ? "Weekly · \(model)" : key.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

struct UsageRingButton: View {
    let chat: ChatSession
    /// Floating glass composer: mockup `.usage` (12pt, 10pt gaps, semibold text-colour values,
    /// 20pt ring with a faint track and a muted arc).
    var floating = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var open = false

    private var limits: [RateWindow] {
        let windows = ClaudeUsageStore.shared.snapshot(for: chat.configDir).windows
        return ["five_hour", "seven_day"].compactMap { key in windows.first { $0.key == key } }
    }

    var body: some View {
        let pct = chat.context?.percentage ?? chat.contextPercent ?? 0
        let limits = limits
        Button {
            chat.refreshContext()
            ClaudeUsageFetcher.refresh(configDir: chat.configDir)
            open.toggle()
        } label: {
            if floating {
                floatingLabel(pct, limits)
            } else {
                dockedLabel(pct, limits)
            }
        }
        .buttonStyle(PYPress())
        .help(helpText(pct, limits))
        .popover(isPresented: $open, arrowEdge: .top) {
            UsageOverlay(chat: chat)
        }
        .task(id: chat.configDir) {
            while !Task.isCancelled {
                ClaudeUsageFetcher.refresh(configDir: chat.configDir)
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func floatingLabel(_ pct: Int, _ limits: [RateWindow]) -> some View {
        HStack(spacing: 10) {
            ForEach(limits) { w in
                LimitTag(window: w, floating: true)
            }
            ZStack {
                Circle().stroke(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.16), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: CGFloat(min(max(pct, 1), 100)) / 100)
                    .stroke(pct >= 65 ? ringStyle(pct) : AnyShapeStyle(Color.syMuted), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 15, height: 15)
            .frame(width: 20, height: 20)
        }
        .font(.sy(size: 12))
        .contentShape(Rectangle())
    }

    private func dockedLabel(_ pct: Int, _ limits: [RateWindow]) -> some View {
            HStack(spacing: 6) {
                if !limits.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(limits) { w in
                            LimitTag(window: w)
                        }
                    }
                    .font(.syCaption2.monospacedDigit())
                }
                ZStack {
                    Circle().stroke(Color.syLineStrong, lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(min(max(pct, 1), 100)) / 100)
                        .stroke(ringStyle(pct), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 16, height: 16)
            }
            .padding(3)
            .contentShape(Rectangle())
    }

    private func helpText(_ pct: Int, _ limits: [RateWindow]) -> String {
        let parts = limits.map { "\(TokenFormat.windowTitle($0.key)) \(Int(($0.utilization * 100).rounded()))%" }
        return (["Context \(pct)%"] + parts).joined(separator: " · ") + " — click for usage and limits"
    }

    private func ringStyle(_ pct: Int) -> AnyShapeStyle {
        if pct >= 85 { return AnyShapeStyle(BrandMark.hullBottom) }
        if pct >= 65 { return AnyShapeStyle(Color.syAmber) }
        return AnyShapeStyle(Color.syAccent)
    }
}

private struct LimitTag: View {
    let window: RateWindow
    var floating = false

    var body: some View {
        let value = Int((window.utilization * 100).rounded())
        let warn: Color? = window.utilization >= 0.9 ? .syRed : window.utilization >= 0.7 ? .syAmber : nil
        HStack(spacing: floating ? 3.5 : 2) {
            Text(window.key == "five_hour" ? "5h" : "wk").foregroundStyle(floating ? Color.syMuted : Color.syDim)
            if floating {
                Text("\(value)%").fontWeight(.semibold).monospacedDigit().foregroundStyle(warn ?? Color.syText)
            } else {
                Text("\(value)%").foregroundStyle(warn ?? Color.syMuted)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(TokenFormat.windowTitle(window.key)) \(value)%")
    }
}

struct UsageOverlay: View {
    let chat: ChatSession
    @State private var detailed = false
    private var usage: ClaudeUsageStore.Snapshot { ClaudeUsageStore.shared.snapshot(for: chat.configDir) }

    private var headerTitle: String {
        var parts = ["Your usage limits"]
        if let plan = usage.subscription { parts.append(plan) }
        if ClaudeProfiles.shared.hasSeveral {
            let label: String = ClaudeProfiles.shared.profile(configDir: chat.configDir)?.label ?? "Main"
            parts.append(label)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            contextSection
                .padding(12)
                .glassCardOr(radius: 10)
            limitsSection
                .padding(12)
                .glassCardOr(radius: 10)
            HStack {
                Button(detailed ? "Hide breakdown" : "See detailed breakdown") { withAnimation(Motion.quick) { detailed.toggle() } }
                    .controlSize(.small)
                Spacer()
                if chat.totalCost > 0 {
                    Text("Session: " + String(format: "$%.2f", chat.totalCost))
                        .font(.syCaption.monospacedDigit())
                        .foregroundStyle(Color.syMuted)
                }
            }
            if detailed {
                ScrollView {
                    breakdown.padding(12)
                }
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
                .glassCardOr(radius: 10, fill: .sySunken)
            }
        }
        .glassSheetPills()
        .padding(12)
        .frame(width: 380)
        .glassSheetRoot()
    }

    @ViewBuilder
    private var contextSection: some View {
        if let ctx = chat.context {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Context window").fontWeight(.medium).foregroundStyle(Color.syText)
                    Spacer()
                    Text("\(TokenFormat.short(ctx.total)) / \(TokenFormat.short(ctx.max)) (\(ctx.percentage)%)")
                        .monospacedDigit()
                        .foregroundStyle(Color.syMuted)
                }
                .font(.syCallout)
                ContextBar(ctx: ctx)
                HStack {
                    if ctx.autoCompactEnabled, let threshold = ctx.autoCompactThreshold, threshold > ctx.total {
                        Text("\(TokenFormat.short(threshold - ctx.total)) until auto-compact")
                    } else if !ctx.autoCompactEnabled {
                        Text("Auto-compact is off").foregroundStyle(Color.syMuted)
                    }
                    Spacer()
                    Button("Compact session") { chat.compact() }
                        .controlSize(.small)
                        .disabled(!chat.running || chat.busy)
                }
                .font(.syCallout)
            }
        } else {
            HStack {
                Text("Context window").foregroundStyle(Color.syMuted)
                Spacer()
                Text(chat.running ? "loading…" : "session is sleeping").foregroundStyle(Color.syDim)
            }
            .font(.syCallout)
        }
    }

    @ViewBuilder
    private var limitsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(headerTitle).fontWeight(.medium).foregroundStyle(Color.syText)
                Spacer()
                Button { openInBrowser("https://claude.ai/settings/usage") } label: { Image(systemName: "arrow.up.right") }
                    .buttonStyle(.borderless)
                    .help("Open usage page")
                    .accessibilityLabel("Open usage page")
            }
            .font(.syCallout)
            if usage.windows.isEmpty {
                Text("Not loaded yet. They also update with every reply.").font(.syCaption).foregroundStyle(Color.syDim)
            }
            ForEach(usage.windows) { w in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(TokenFormat.windowTitle(w.key))
                        Spacer()
                        Text(TokenFormat.resets(w.resetsAt)).foregroundStyle(Color.syMuted)
                        Text("\(Int((w.utilization * 100).rounded()))%").monospacedDigit().frame(minWidth: 34, alignment: .trailing)
                    }
                    .font(.syCallout)
                    ProgressBar(value: w.utilization, color: w.utilization >= 0.9 ? .syRed : w.utilization >= 0.7 ? .syAmber : .sySky)
                }
            }
            if let note = usage.overageNote {
                Label(note, systemImage: "exclamationmark.triangle.fill").font(.syCaption).foregroundStyle(Color.syAmber)
            }
            if let updated = usage.updatedAt, !usage.windows.isEmpty {
                Text("Updated \(updated.formatted(.relative(presentation: .named)))").font(.syCaption2).foregroundStyle(Color.syDim)
            }
        }
        .onAppear { ClaudeUsageFetcher.refresh(configDir: chat.configDir) }
    }

    @ViewBuilder
    private var breakdown: some View {
        if let ctx = chat.context {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(ctx.categories) { c in
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(c.kind == "free" ? Color.syLineStrong : TokenFormat.color(c.color, kind: c.kind))
                            .frame(width: 10, height: 10)
                        Text(c.kind == "deferred" && !c.name.localizedCaseInsensitiveContains("deferred") ? c.name + " (deferred)" : c.name)
                            .foregroundStyle(c.kind == "used" ? Color.syText : Color.syMuted)
                        Spacer()
                        Text(TokenFormat.short(c.tokens)).monospacedDigit().foregroundStyle(Color.syMuted)
                    }
                    .font(.syCaption)
                }
            }
        }
    }
}

struct ContextBar: View {
    let ctx: ContextUsage

    var body: some View {
        GeometryReader { g in
            let used = ctx.categories.filter { $0.kind == "used" || $0.kind == "buffer" }
            HStack(spacing: 1.5) {
                ForEach(used) { c in
                    let w = ctx.max > 0 ? g.size.width * CGFloat(c.tokens) / CGFloat(ctx.max) : 0
                    if w >= 1 {
                        Rectangle().fill(TokenFormat.color(c.color, kind: c.kind)).frame(width: w)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(height: 6)
            .background(Capsule().fill(Color.syLineStrong))
            .clipShape(Capsule())
        }
        .frame(height: 6)
    }
}

struct ProgressBar: View {
    let value: Double
    var color: Color = .sySky

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.syLineStrong)
                Capsule().fill(color).frame(width: max(0, min(1, value)) * g.size.width)
            }
        }
        .frame(height: 5)
    }
}
