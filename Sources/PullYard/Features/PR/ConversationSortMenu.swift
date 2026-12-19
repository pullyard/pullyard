import SwiftUI

struct ConversationSortMenu: View {
    @AppStorage(ConversationOrder.key) private var newestFirst = true
    @Namespace private var ns
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var glass: Bool { PRGlass.isOn(reduceTransparency) }

    var body: some View {
        HStack(spacing: 2) {
            segment(newest: true, title: "Newest", icon: "arrow.down")
            segment(newest: false, title: "Oldest", icon: "arrow.up")
        }
        .padding(2)
        .background(Capsule().fill(glass ? PRGlass.pillFill(dark: scheme == .dark) : Color.syLine.opacity(0.55)))
        .overlay { if glass { Capsule().strokeBorder(PRGlass.pillRing(dark: scheme == .dark), lineWidth: 0.5) } }
        .animation(Motion.quick, value: newestFirst)
        .fixedSize()
        .help("Comment order — applies to every pull request and issue")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Comment order")
    }

    private func segment(newest: Bool, title: String, icon: String) -> some View {
        let selected = newestFirst == newest
        return Button { newestFirst = newest } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.syCaption2.weight(.semibold))
                Text(title)
            }
            .font(glass ? .system(size: 12.5, weight: selected ? .semibold : .medium) : .syCaption.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.syText : Color.syMuted)
            .padding(.horizontal, glass ? 10 : 9)
            .padding(.vertical, glass ? 4 : 3)
            .background {
                if selected {
                    if glass {
                        GlassSelection(shape: Capsule())
                            .matchedGeometryEffect(id: "sort", in: ns)
                    } else {
                        Capsule()
                            .fill(Color.syAccent.opacity(0.12))
                            .matchedGeometryEffect(id: "sort", in: ns)
                    }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PYPress())
        .accessibilityLabel("\(title) first")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
