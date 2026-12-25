import SwiftUI

struct SidebarCustomizeSheet: View, Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let icon: String
    }

    struct Group: Identifiable, Equatable {
        let key: String
        let title: String
        let hideable: Bool
        let rows: [Row]
        var id: String { key }
    }

    let groups: [Group]
    @State private var layout = SidebarLayout.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var glassOn: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    private var sectionKeys: [String] { groups.filter(\.hideable).map(\.key) }

    nonisolated static func == (lhs: SidebarCustomizeSheet, rhs: SidebarCustomizeSheet) -> Bool {
        lhs.groups == rhs.groups
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Customize Sidebar").font(.syTitle3.weight(.semibold)).foregroundStyle(Color.syText)
                    Text("Show, hide and reorder rows and sections. Drag rows to reorder them.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                }
                Spacer()
            }
            .padding(16)
            List {
                ForEach(groups) { group in
                    Section {
                        let rows = group.rows
                        ForEach(rows) { row in
                            rowView(row, dimmed: group.hideable && layout.isGroupHidden(group.key))
                        }
                        .onMove { from, to in
                            withAnimation(Motion.smooth) {
                                layout.move(in: group.key, ids: rows.map(\.id), from: from, to: to)
                            }
                        }
                    } header: {
                        header(group)
                    }
                }
            }
            .listStyle(.inset)
            .modifier(SidebarCustomizeListGlass(on: glassOn))
            .frame(minHeight: 380)
            HStack {
                Button("Show All") { withAnimation(Motion.smooth) { layout.showAll() } }
                    .disabled(!layout.hasHidden)
                Button("Reset Sidebar") { withAnimation(Motion.fade) { layout.resetAll() } }
                    .disabled(!layout.isCustomised)
                Spacer()
                if glassOn {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(GlassPrimaryButtonStyle())
                } else {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .modifier(SidebarCustomizePills(on: glassOn))
            .padding(16)
        }
        .frame(width: 420, height: 560)
        // Under glass the sheet is the shared glass sheet background (theme hue), never black.
        .glassSheetRoot()
    }

    private func rowView(_ row: Row, dimmed: Bool) -> some View {
        let shown = Binding(
            get: { !layout.isHidden(row.id) },
            set: { value in withAnimation(Motion.smooth) { layout.setHidden(row.id, !value) } }
        )
        return HStack(spacing: 10) {
            Image(systemName: row.icon)
                .foregroundStyle(Color.syMuted)
                .frame(width: 18)
            Text(row.title).foregroundStyle(Color.syText)
            Spacer()
            Toggle("Show \(row.title)", isOn: shown)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
        .opacity(dimmed ? 0.45 : 1)
        .padding(.vertical, 2)
    }

    private func header(_ group: Group) -> some View {
        HStack(spacing: 8) {
            Text(group.title).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText)
            Spacer()
            if group.hideable {
                Button { withAnimation(Motion.smooth) { layout.moveGroup(group.key, by: -1, in: sectionKeys) } } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .disabled(!layout.canMoveGroup(group.key, by: -1, in: sectionKeys))
                .help("Move \(group.title) up")
                .accessibilityLabel("Move \(group.title) up")
                Button { withAnimation(Motion.smooth) { layout.moveGroup(group.key, by: 1, in: sectionKeys) } } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .disabled(!layout.canMoveGroup(group.key, by: 1, in: sectionKeys))
                .help("Move \(group.title) down")
                .accessibilityLabel("Move \(group.title) down")
                Toggle("Show \(group.title) section", isOn: Binding(
                    get: { !layout.isGroupHidden(group.key) },
                    set: { value in withAnimation(Motion.smooth) { layout.setGroupHidden(group.key, !value) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
            }
        }
        .padding(.vertical, 4)
    }
}

/// Under glass the list sits on the sheet's content colour: no opaque list background.
private struct SidebarCustomizeListGlass: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.scrollContentBackground(.hidden) } else { content }
    }
}

/// Under glass the secondary buttons are capsule pills (Done keeps its own primary style).
private struct SidebarCustomizePills: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.buttonStyle(GlassPillButtonStyle()) } else { content }
    }
}
