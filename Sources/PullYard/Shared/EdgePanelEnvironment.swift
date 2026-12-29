import SwiftUI

extension EnvironmentValues {
    @Entry var inEdgePanel = false
    /// The section a kept-alive subtree belongs to (see `keepAlive(section:)`). Set once and
    /// never changed, so switching sections doesn't ripple an environment change through it.
    @Entry var keepGroup: KeepGroup? = nil
}

/// Which kept-alive layer a view belongs to: Agents, Jira, or everything else (lists, PR
/// detail, Overview…). Set once per layer, never changed.
enum KeepGroup: Hashable {
    case agents, jira, rest

    @MainActor static func of(_ section: SidebarSection?) -> KeepGroup {
        switch section {
        case .claude?: return .agents
        case .jira?: return .jira
        default: return .rest
        }
    }
}

/// True when this view belongs to a kept-alive section that isn't on screen. Only the few
/// small views that read it (toolbar / title / shortcut gates) update on a section switch.
@MainActor
struct SectionGate: DynamicProperty {
    @Environment(\.keepGroup) private var group
    @Environment(AppModel.self) private var app: AppModel?
    var hidden: Bool {
        guard let group, let app else { return false }
        return KeepGroup.of(app.section) != group
    }
}

extension View {
    /// Keeps a heavy section mounted while another one is shown, so switching back is instant.
    /// Hidden = invisible + no hits; toolbar items, search, window title and keyboard
    /// shortcuts gate themselves through `SectionGate`. No environment value changes on a
    /// switch (that re-evaluated the whole hidden subtree and made switching slow).
    func keepAlive(section: SidebarSection) -> some View {
        modifier(KeepAlive(group: KeepGroup.of(section)))
    }

    func keepAlive(group: KeepGroup) -> some View {
        modifier(KeepAlive(group: group))
    }
}

private struct KeepAlive: ViewModifier {
    let group: KeepGroup
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        let visible = KeepGroup.of(app.section) == group
        WindowRootFrame(minWidth: 0, minHeight: 0) { content.frame(maxWidth: .infinity, maxHeight: .infinity) }
            .environment(\.keepGroup, group)
            .opacity(visible ? 1 : 0)
            // Also moved out of the window: opacity alone leaves AppKit views (web views, text
            // views) under the cursor, where they swallowed drags and drops meant for the visible
            // section. Same size, so nothing is re-laid out when it comes back.
            .offset(x: visible ? 0 : 100_000)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

private struct ToolbarSearch: ViewModifier {
    @Environment(\.inEdgePanel) private var inEdgePanel
    @Environment(\.glassShellToolbar) private var glassShell
    @Binding var text: String
    let prompt: String

    var gate = SectionGate()

    func body(content: Content) -> some View {
        if inEdgePanel {
            content
        } else if glassShell {
            // Under glass the shell draws its own search capsule (see GlassToolbarSearchHost).
            // Published from a background child so a hidden, kept-alive section stays silent
            // without changing the content's identity.
            content.background {
                if !gate.hidden {
                    Color.clear.preference(key: ToolbarSearchPreference.self, value: ToolbarSearchSpec(prompt: prompt, text: $text))
                }
            }
        } else {
            content.searchable(text: $text, placement: .toolbar, prompt: Text(prompt))
        }
    }
}

/// Under glass the toolbar items lose the system glass (the shell draws one frosted capsule
/// behind the trailing group, see `ToolbarGroupBackdrop`) and their glyphs take the mockup's
/// 15 pt size, and toggles the glass toolbar toggle (no square highlight). Both are set for the
/// toolbar only: the view's own content gets its inherited font and the default toggle style back.
private struct PanelToolbar<Items: ToolbarContent>: ViewModifier {
    @Environment(\.inEdgePanel) private var inEdgePanel
    var gate = SectionGate()
    @Environment(\.glassShellToolbar) private var glassShell
    @Environment(\.font) private var inheritedFont
    let items: Items

    func body(content: Content) -> some View {
        if inEdgePanel {
            content
        } else if glassShell {
            // Toolbar items come from a background child, present only while the section is
            // on screen; the content itself keeps its identity when a section is hidden.
            content.background {
                if !gate.hidden {
                    Color.clear
                        .toolbar { NoSharedToolbarBackground(content: items) }
                        .font(GlassToolbarMetrics.glyph)
                        .toggleStyle(GlassToolbarToggleStyle())
                }
            }
        } else {
            content.background {
                if !gate.hidden { Color.clear.toolbar { items } }
            }
        }
    }
}

private struct CustomizablePanelToolbar<Items: CustomizableToolbarContent>: ViewModifier {
    @Environment(\.inEdgePanel) private var inEdgePanel
    var gate = SectionGate()
    @Environment(\.glassShellToolbar) private var glassShell
    @Environment(\.font) private var inheritedFont
    let id: String
    let items: Items

    func body(content: Content) -> some View {
        if inEdgePanel {
            content
        } else if glassShell {
            content.background {
                if !gate.hidden {
                    Color.clear
                        .toolbar(id: id) { NoSharedCustomizableToolbarBackground(content: items) }
                        .font(GlassToolbarMetrics.glyph)
                        .toggleStyle(GlassToolbarToggleStyle())
                }
            }
        } else {
            content.background {
                if !gate.hidden { Color.clear.toolbar(id: id) { items } }
            }
        }
    }
}

extension View {
    func toolbarSearch(text: Binding<String>, prompt: String) -> some View {
        modifier(ToolbarSearch(text: text, prompt: prompt))
    }

    func panelToolbar<Items: ToolbarContent>(@ToolbarContentBuilder _ items: () -> Items) -> some View {
        modifier(PanelToolbar(items: items()))
    }

    func panelToolbar<Items: CustomizableToolbarContent>(id: String, @ToolbarContentBuilder _ items: () -> Items) -> some View {
        modifier(CustomizablePanelToolbar(id: id, items: items()))
    }
}
