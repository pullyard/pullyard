import SwiftUI

extension EnvironmentValues {
    @Entry var inEdgePanel = false
}

private struct ToolbarSearch: ViewModifier {
    @Environment(\.inEdgePanel) private var inEdgePanel
    @Environment(\.glassShellToolbar) private var glassShell
    @Binding var text: String
    let prompt: String

    func body(content: Content) -> some View {
        if inEdgePanel {
            content
        } else if glassShell {
            // Under glass the shell draws its own search capsule (see GlassToolbarSearchHost).
            content.preference(key: ToolbarSearchPreference.self, value: ToolbarSearchSpec(prompt: prompt, text: $text))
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
    @Environment(\.glassShellToolbar) private var glassShell
    @Environment(\.font) private var inheritedFont
    let items: Items

    func body(content: Content) -> some View {
        if inEdgePanel {
            content
        } else if glassShell {
            content
                .environment(\.font, inheritedFont)
                .toggleStyle(.automatic)
                .toolbar { NoSharedToolbarBackground(content: items) }
                .font(GlassToolbarMetrics.glyph)
                .toggleStyle(GlassToolbarToggleStyle())
        } else {
            content.toolbar { items }
        }
    }
}

private struct CustomizablePanelToolbar<Items: CustomizableToolbarContent>: ViewModifier {
    @Environment(\.inEdgePanel) private var inEdgePanel
    @Environment(\.glassShellToolbar) private var glassShell
    @Environment(\.font) private var inheritedFont
    let id: String
    let items: Items

    func body(content: Content) -> some View {
        if inEdgePanel {
            content
        } else if glassShell {
            content
                .environment(\.font, inheritedFont)
                .toggleStyle(.automatic)
                .toolbar(id: id) { NoSharedCustomizableToolbarBackground(content: items) }
                .font(GlassToolbarMetrics.glyph)
                .toggleStyle(GlassToolbarToggleStyle())
        } else {
            content.toolbar(id: id) { items }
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
