import AppKit
import SwiftUI

struct AgentRowBackground: View {
    let selected: Bool
    var focused = false
    /// Glass look (sessions column under Liquid Glass): the caller already insets the row, so
    /// no extra padding; the selection is the mockup's `--sel` pill with its top highlight.
    var glassRadius: CGFloat? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let glassRadius {
            let shape = RoundedRectangle(cornerRadius: glassRadius, style: .continuous)
            if selected {
                AgentGlassSelection(shape: shape)
            } else if focused {
                shape.fill(GlassChrome.hoverFill(dark: scheme == .dark)).overlay(shape.strokeBorder(Color.syLine))
            } else {
                Color.clear
            }
        } else {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            shape
                .fill(selected ? Color.sySelected : (focused ? Color.syHover : Color.clear))
                .overlay {
                    if focused, !selected { shape.strokeBorder(Color.syLine) }
                }
                .padding(.horizontal, 4)
        }
    }
}

/// Fills of the agents screen's own glass look, straight from the approved mockup
/// (docs/ux-overhaul/mockups/liquid-glass/agents.html, `apply()`). Only used when
/// `GlassChrome.isActive` is true; glass off keeps the theme's flat tokens.
enum AgentGlass {
    /// `--sel`: selected row, tab chip, segment and inspector tab. Tide tints it with the accent.
    static func selection(dark: Bool) -> Color { GlassChrome.selectionFill(dark: dark) }

    /// `--rimTop`: the half-point light along the top edge of a selection.
    static func rimTop(dark: Bool) -> Color { Color.white.opacity(dark ? 0.22 : 0.9) }

    /// `--inset`: recessed wells (branch pill, segmented track).
    static func inset(dark: Bool) -> Color { dark ? Color.black.opacity(0.22) : Color.syText.opacity(0.045) }

    /// `--hover`.
    static func hover(dark: Bool) -> Color { GlassChrome.hoverFill(dark: dark) }

    /// `--coral` of the mockup in every theme (System style maps `syCoral` to system pink).
    static let coral = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? NSColor(hex: 0xEE6F5F) : NSColor(hex: 0xD8513F)
    })

    /// `--line`: half-point outlines on glass.
    static func line(dark: Bool) -> Color { Color.syText.opacity(dark ? 0.08 : 0.09) }
}

/// `background: var(--sel); box-shadow: inset 0 .5px 0 var(--rimTop)` (plus the optional
/// `inset 0 0 0 .5px var(--line)` of the selected tab chip). Static: drawn once per selection.
struct AgentGlassSelection<S: InsettableShape>: View {
    let shape: S
    var outlined = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        // The app-wide selection (one colour everywhere); `outlined` adds the tab chip's ring.
        GlassSelection(shape: shape)
            .overlay { if outlined { shape.strokeBorder(AgentGlass.line(dark: dark), lineWidth: 0.5) } }
            .allowsHitTesting(false)
    }
}

/// A half-point highlight hugging the top edge of `shape` (CSS `inset 0 .5px 0`): the shape
/// minus itself shifted down by half a point.
struct AgentGlassTopRim<S: Shape>: View {
    let shape: S
    let color: Color

    var body: some View {
        ZStack {
            shape.fill(color)
            shape.fill(Color.black).offset(y: 0.5).blendMode(.destinationOut)
        }
        .compositingGroup()
        .allowsHitTesting(false)
    }
}

struct AgentSectionHeader<Accessory: View>: View {
    let title: String
    var collapsed: Binding<Bool>? = nil
    var count: Int? = nil
    @ViewBuilder var accessory: Accessory
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hover = false

    var body: some View {
        // Glass (mockup `.sh`): 12pt medium dim, padding 14 10 5 from the column content edge.
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Text(title)
                    .font(glass ? .sy(size: 12, weight: .medium) : .sySubheadline.weight(.medium))
                    .foregroundStyle(hover && collapsed != nil ? Color.syMuted : Color.syDim)
                if let collapsed {
                    if collapsed.wrappedValue, let count {
                        Text(verbatim: "\(count)")
                            .font(.syCaption2.monospacedDigit())
                            .foregroundStyle(Color.syDim)
                    }
                    Image(systemName: "chevron.right")
                        .font(.syCaption2.weight(.semibold))
                        .foregroundStyle(Color.syDim)
                        .rotationEffect(.degrees(collapsed.wrappedValue ? 0 : 90))
                        .opacity(hover || collapsed.wrappedValue ? 1 : 0)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard let collapsed else { return }
                withAnimation(Motion.smooth) { collapsed.wrappedValue.toggle() }
            }
            .accessibilityAddTraits(collapsed == nil ? [] : .isButton)
            .accessibilityHint(collapsed == nil ? "" : (collapsed!.wrappedValue ? "Show" : "Hide"))
            Spacer(minLength: 6)
            if collapsed?.wrappedValue != true { accessory }
        }
        .onScrollSafeHover { hover = $0 }
        .padding(.horizontal, glass ? 14 : 12)
        .padding(.top, 14)
        .padding(.bottom, glass ? 5 : 4)
        .accessibilityAddTraits(.isHeader)
    }
}

extension AgentSectionHeader where Accessory == EmptyView {
    init(title: String, collapsed: Binding<Bool>? = nil, count: Int? = nil) {
        self.title = title
        self.collapsed = collapsed
        self.count = count
        self.accessory = EmptyView()
    }
}

struct AgentAccountSwitcher: View {
    let info: ClaudeAccountInfo?
    var onOpenProject: (ClaudeProfile) -> Void
    @Environment(AppModel.self) private var app
    @State private var open = false
    @State private var hover = false
    @State private var showAdd = false
    @State private var removeTarget: ClaudeProfile?
    @State private var editEndpoint: ClaudeProfile?
    @State private var confirmLogout = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    private var profiles: ClaudeProfiles { ClaudeProfiles.shared }
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }
    private var allMode: Bool { app.claude.accountFilter == nil && profiles.hasSeveral }

    private func email(_ p: ClaudeProfile) -> String? {
        if let endpoint = p.endpoint { return endpoint.kind == .openRouter ? endpoint.kind.title : endpoint.host }
        return p.email ?? (p.id == profiles.activeID ? info?.email : nil)
    }

    private func plan(_ p: ClaudeProfile) -> String? {
        p.id == profiles.activeID ? (info?.subscription ?? p.plan) : p.plan
    }

    var body: some View {
        let active = profiles.active
        Button { open.toggle() } label: {
            HStack(spacing: 10) {
                if allMode {
                    ZStack {
                        ForEach(Array(profiles.visible.prefix(3).enumerated()), id: \.element.id) { index, p in
                            ProfileBadge(profile: p, size: 22)
                                .background(Circle().fill(Color.syPanel).padding(-1.5))
                                .offset(x: CGFloat(index) * 9 - 9)
                        }
                    }
                    .frame(width: 36, height: 28)
                } else if profiles.hasSeveral {
                    ProfileBadge(profile: active, size: 28)
                } else if glass {
                    // Mockup `.acct .badge`: 22×22, radius 6, hover fill, 10pt bold initial.
                    Text(active.initial)
                        .font(.sy(size: 10, weight: .bold))
                        .foregroundStyle(Color.syText)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(AgentGlass.hover(dark: scheme == .dark)))
                        .accessibilityHidden(true)
                } else {
                    Text(active.initial)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.syMuted)
                        .frame(width: 16, height: 16)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.syText.opacity(0.07)))
                        .accessibilityHidden(true)
                }
                // Mockup `.acct .who`: 3pt between name and subtitle.
                VStack(alignment: .leading, spacing: glass ? 3 : 1) {
                    Text(allMode ? "All accounts" : active.label)
                        .font(glass ? .sy(size: 13, weight: .bold) : .syCallout.weight(profiles.hasSeveral ? .semibold : .medium))
                        .foregroundStyle(Color.syText)
                        .lineLimit(1)
                    Text(subtitle(active))
                        .font(glass ? .sy(size: 11) : .syCaption)
                        .foregroundStyle(glass ? Color.syDim : Color.syMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.syCaption2.weight(.semibold))
                    .foregroundStyle(Color.syDim)
            }
            .padding(.horizontal, glass ? 10 : 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover || open ? Color.syText.opacity(0.06) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.micro)) { hover = h } }
        .help("Claude account")
        .accessibilityLabel(allMode ? "All Claude accounts" : "Claude account \(active.label)")
        .popover(isPresented: $open, arrowEdge: .bottom) { panel }
        .modifier(ProfileSheets(showAdd: $showAdd, removeTarget: $removeTarget))
        .sheet(item: $editEndpoint) { AddClaudeProfileSheet(editing: $0) }
        .confirmationDialog("Sign out of Claude Code?", isPresented: $confirmLogout) {
            Button("Sign out", role: .destructive) { Task { await ClaudeAccountStore.shared.logout() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(active.isDefault ? "This also signs out Claude Code in Terminal. You can sign in again afterwards, including with another account." : "Signs out only “\(active.label)”. Other accounts are not affected.")
        }
    }

    private func subtitle(_ active: ClaudeProfile) -> String {
        if allMode { return "\(profiles.visible.count) accounts · new sessions as \(active.label)" }
        return [email(active), plan(active)].compactMap { $0 }.joined(separator: " · ")
    }

    private var panel: some View {
        let active = profiles.active
        return VStack(alignment: .leading, spacing: 2) {
            Text("Claude accounts")
                .font(.sySubheadline.weight(.medium))
                .foregroundStyle(Color.syDim)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 2)
            ForEach(profiles.visible) { p in
                AccountPanelRow(profile: p, email: email(p), plan: plan(p), checked: !allMode && p.id == active.id) { select(p) }
            }
            if profiles.hasSeveral {
                PanelActionRow(icon: "person.2", title: "All accounts", checked: allMode) {
                    app.claude.accountFilter = nil
                    open = false
                }
            }
            Divider().padding(.vertical, 4)
            PanelActionRow(icon: "folder.badge.plus", title: "Open project as \(active.label)…") { close { onOpenProject(active) } }
            PanelActionRow(icon: "pencil", title: "Rename “\(active.label)”…") { close { AgentRename.account(active) } }
            PanelActionRow(icon: "plus", title: "Add account…") { close { showAdd = true } }
            Divider().padding(.vertical, 4)
            if active.endpoint != nil {
                PanelActionRow(icon: "slider.horizontal.3", title: "Edit endpoint…") { close { editEndpoint = active } }
            } else {
                PanelActionRow(icon: "gauge.with.dots.needle.33percent", title: "Usage limits") { close { openInBrowser("https://claude.ai/settings/usage") } }
            }
            PanelActionRow(icon: "arrow.clockwise", title: "Refresh status") { close { Task { await ClaudeAccountStore.shared.refresh(force: true) } } }
            if active.isDefault {
                if active.endpoint == nil {
                    PanelActionRow(icon: "rectangle.portrait.and.arrow.right", title: "Sign out…", destructive: true) { close { confirmLogout = true } }
                }
            } else {
                PanelActionRow(icon: "trash", title: "Remove “\(active.label)”…", destructive: true) { close { removeTarget = active } }
            }
        }
        .padding(6)
        .frame(width: 300)
        .glassSheetRoot()
    }

    private func close(_ action: @escaping () -> Void) {
        open = false
        DispatchQueue.main.async(execute: action)
    }

    /// Picking an account always narrows the list to it, including when
    /// coming from "All accounts"; "All accounts" is its own row.
    private func select(_ p: ClaudeProfile) {
        app.switchClaudeProfile(to: p.id)
        app.claude.accountFilter = profiles.hasSeveral ? p.id : nil
        open = false
    }
}

private struct AccountPanelRow: View {
    let profile: ClaudeProfile
    let email: String?
    let plan: String?
    let checked: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ProfileBadge(profile: profile, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.label).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
                    if let email {
                        Text(email).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
                if let plan {
                    Text(plan)
                        .font(.syCaption2.weight(.semibold))
                        .foregroundStyle(Color.syMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.syText.opacity(0.07)))
                }
                Image(systemName: "checkmark")
                    .font(.syCaption.weight(.semibold))
                    .foregroundStyle(Color.syAgentAccent)
                    .opacity(checked ? 1 : 0)
                    .frame(width: 14)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? Color.syText.opacity(0.07) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .accessibilityAddTraits(checked ? [.isSelected] : [])
    }
}

struct PanelActionRow: View {
    let icon: String
    let title: String
    var checked = false
    var destructive = false
    var disabled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.syCallout)
                    .foregroundStyle(destructive ? Color.syRed : Color.syMuted)
                    .frame(width: 26)
                Text(title)
                    .font(.syCallout)
                    .foregroundStyle(destructive ? Color.syRed : Color.syText)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if checked {
                    Image(systemName: "checkmark")
                        .font(.syCaption.weight(.semibold))
                        .foregroundStyle(Color.syAgentAccent)
                        .frame(width: 14)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover && !disabled ? Color.syText.opacity(0.07) : Color.clear))
            .contentShape(Rectangle())
            .opacity(disabled ? 0.45 : 1)
        }
        .buttonStyle(PYPress())
        .disabled(disabled)
        .onScrollSafeHover { hover = $0 }
    }
}

struct AgentNewSessionRow: View {
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            // Mockup `.newrow`: glass capsule 36 tall, padding 0 14, gap 10, coral pencil.
            Button(action: action) {
                glassLabel
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background { if hover { Capsule().fill(AgentGlass.hover(dark: scheme == .dark)) } }
                    .contentShape(Capsule())
                    .pyGlassCapsule(outline: false)
            }
            .buttonStyle(PYPress())
            .onScrollSafeHover { hover = $0 }
            .help("Start a new session in a project")
        } else {
            Button(action: action) {
                label
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? Color.syHover : Color.syRaised))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(hover ? Color.syLineStrong : Color.syLine))
                    .contentShape(Rectangle())
            }
            .buttonStyle(PYPress())
            .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.micro)) { hover = h } }
            .help("Start a new session in a project")
        }
    }

    private var glassLabel: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.line")
                .font(.sy(size: 14, weight: .regular))
                .foregroundStyle(AgentGlass.coral)
                .frame(width: 15, height: 15)
            Text("New session")
                .font(.sy(size: 13, weight: .semibold))
                .foregroundStyle(Color.syText)
            Spacer(minLength: 6)
            Text("⌘N")
                .font(.sy(size: 11))
                .foregroundStyle(Color.syDim)
        }
    }

    private var label: some View {
            HStack(spacing: 8) {
                Image(systemName: "square.and.pencil")
                    .font(.syCallout.weight(.medium))
                    .foregroundStyle(Color.syAgentAccent)
                    .frame(width: 18)
                Text("New session")
                    .font(.syBody.weight(.medium))
                    .foregroundStyle(Color.syText)
                Spacer(minLength: 6)
                Text("⌘N")
                    .font(.syCaption2.monospacedDigit())
                    .foregroundStyle(Color.syDim)
                    .opacity(hover ? 1 : 0.7)
            }
    }
}

/// One tab per Claude account (plus All) so switching is a single click.
/// Picking an account narrows the list and makes it the default for new sessions.
struct AgentAccountTabs: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var selection

    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    /// Capsule segments on glass chrome, today's rounded rectangles otherwise.
    @ViewBuilder
    private func segment(_ radius: CGFloat, fill: Color, stroke: Color) -> some View {
        if glass {
            Capsule().fill(fill).overlay(Capsule().strokeBorder(stroke))
        } else {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            shape.fill(fill).overlay(shape.strokeBorder(stroke))
        }
    }

    private var profiles: ClaudeProfiles { ClaudeProfiles.shared }

    var body: some View {
        let current = app.claude.accountFilter
        HStack(spacing: 2) {
            tab(id: nil, title: "All", selected: current == nil) {
                Image(systemName: "person.2.fill").font(.system(size: 9, weight: .semibold))
            }
            ForEach(profiles.visible) { p in
                tab(id: p.id, title: AgentAccountFilter.name(p), selected: current == p.id) {
                    ProfileBadge(profile: p, size: 16)
                }
                .help(p.email.map { "\(p.label) · \($0)" } ?? p.label)
            }
        }
        .padding(2)
        .background(segment(9, fill: Color.syText.opacity(0.05), stroke: Color.syLine))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Claude accounts")
    }

    private func tab<Icon: View>(id: String?, title: String, selected: Bool, @ViewBuilder icon: () -> Icon) -> some View {
        Button {
            withAnimation(Motion.smooth) {
                if let id { app.switchClaudeProfile(to: id) }
                app.claude.accountFilter = id
            }
        } label: {
            HStack(spacing: 5) {
                icon()
                Text(title)
                    .font(.syCaption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(selected ? Color.syText : Color.syMuted)
            .padding(.horizontal, 6)
            .frame(maxWidth: id == nil ? nil : .infinity)
            .frame(height: 24)
            .background {
                if selected {
                    Group {
                        if glass {
                            GlassSelection(shape: Capsule())
                        } else {
                            segment(7, fill: Color.syRaised, stroke: Color.syLineStrong)
                        }
                    }
                    .matchedGeometryEffect(id: "selected", in: selection)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
