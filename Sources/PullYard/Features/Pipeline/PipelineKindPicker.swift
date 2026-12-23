import SwiftUI

/// The pipelines as a row of cards with the steps of the chosen one below, for forms that start other things too.
struct PipelineKindPicker: View {
    @Binding var selection: PipelineKind
    var kinds = PipelineKind.allCases
    var auto = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ForEach(kinds) { kind in card(kind) }
            }
            .fixedSize(horizontal: false, vertical: true)
            PipelineStepTiles(kind: selection, auto: auto)
            Text(selection.asks(auto: auto) + " Nothing is committed or pushed.")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card(_ kind: PipelineKind) -> some View {
        let on = kind == selection
        return Button {
            withAnimation(Motion.fade) { selection = kind }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).font(.syCallout.weight(.semibold)).foregroundStyle(on ? Color.syAccent : Color.syText)
                Text(kind.when).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(on ? Color.syAccent.opacity(0.12) : Color.syText.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(on ? Color.syAccent.opacity(0.7) : Color.syLine, lineWidth: on ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The steps of a pipeline as large tiles over the full width.
struct PipelineStepTiles: View {
    let kind: PipelineKind
    var auto = false

    private struct Tile: Identifiable {
        let id: String
        let title: String
        let icon: String
        let color: Color
        var yours = false
    }

    private var tiles: [Tile] {
        kind.steps.flatMap { step -> [Tile] in
            let tile = Tile(id: step.rawValue, title: step == .ready ? "Ready" : step.title, icon: step.icon, color: step.color)
            return step == .plan && !auto ? [tile, Tile(id: "approve", title: "You approve", icon: "person.fill", color: .syAmber, yours: true)] : [tile]
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(tiles.enumerated()), id: \.element.id) { index, tile in
                if index > 0 {
                    Image(systemName: tile.id == PipelineStep.test.rawValue ? "arrow.left.arrow.right" : "arrow.right")
                        .font(.syCallout.weight(.bold))
                        .foregroundStyle(Color.syMuted)
                        .frame(width: 20)
                }
                view(tile)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Steps: " + tiles.map(\.title).joined(separator: ", then "))
    }

    private func view(_ tile: Tile) -> some View {
        VStack(spacing: 8) {
            Image(systemName: tile.icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tile.color)
                .frame(width: 44, height: 44)
                .background(Circle().fill(tile.color.opacity(0.18)))
            Text(tile.title)
                .font(.syBody.weight(.semibold))
                .foregroundStyle(tile.yours ? Color.syAmberInk : Color.syText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tile.color.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tile.color.opacity(tile.yours ? 0.6 : 0.28), lineWidth: 1))
    }
}

/// "Run without me", remembered for the next task.
struct PipelineAutoToggle: View {
    static let key = "pipeline.auto"
    @Binding var auto: Bool

    var body: some View {
        Toggle(isOn: $auto.animation(Motion.fade)) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Run without me").font(.syBody.weight(.semibold)).foregroundStyle(Color.syText)
                Text(auto ? "No questions and no plan approval. You can leave the Mac." : "You approve the plan and answer the agents’ questions.")
                    .font(.syCaption).foregroundStyle(Color.syMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.syText.opacity(0.04)))
    }
}
