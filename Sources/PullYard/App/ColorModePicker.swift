import SwiftUI

struct ColorModePicker: View {
    @Binding var selection: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        HStack(alignment: .top, spacing: glass ? 8 : 10) {
            ForEach(ColorMode.allCases) { mode in
                let selected = selection == mode.rawValue
                Button { selection = mode.rawValue } label: {
                    VStack(spacing: 5) {
                        preview(mode)
                            .overlay {
                                // Selected keeps the accent ring; under glass the others get the card hairline.
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(selected ? Color.syAccent : (glass ? GlassChrome.cardRing(dark: scheme == .dark) : Color.syLine),
                                                  lineWidth: selected ? 2 : (glass ? 0.5 : 1))
                            }
                        Text(mode.title)
                            .lineLimit(1)
                            .fixedSize()
                            .font(glass ? .system(size: 11.5, weight: selected ? .semibold : .medium) : .syCaption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.syText : Color.syMuted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .help(mode.detail)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func preview(_ mode: ColorMode) -> some View {
        let c = mode.preview(dark: scheme == .dark).map { Color(nsColor: NSColor(hex: $0)) }
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Circle().fill(c[2]).frame(width: 5, height: 5)
                Circle().fill(c[3]).frame(width: 5, height: 5)
                Circle().fill(c[4]).frame(width: 5, height: 5)
            }
            .frame(width: 18, height: 40)
            .background(c[0])
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(c[2]).frame(width: 22, height: 4)
                Capsule().fill(c[2].opacity(0.25)).frame(width: 30, height: 4)
                Capsule().fill(c[2].opacity(0.25)).frame(width: 18, height: 4)
            }
            .frame(width: 46, height: 40)
            .background(c[1])
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
