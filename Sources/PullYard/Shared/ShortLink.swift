import SwiftUI

enum ShortLink {
    static func make(_ ref: ItemRef) -> String {
        "\(ref.repo.owner)/\(ref.repo.name)#\(ref.number)"
    }

    static func make(url: String) -> String? {
        ref(url: url).map(make)
    }

    static func ref(url: String) -> ItemRef? {
        switch GitHubURL.parse(url, allowShort: false) {
        case .pr(let ref), .issue(let ref): return ref
        default: return nil
        }
    }

    static func ref(route: Route?) -> ItemRef? {
        switch route {
        case .pr(let ref), .issue(let ref): return ref
        default: return nil
        }
    }
}

struct ShortLinkButton: View {
    let ref: ItemRef
    @State private var feedback = CopyFeedback()

    var body: some View {
        Button { feedback.copy(ShortLink.make(ref)) } label: {
            CopyGlyph(copied: feedback.copied, icon: "link", size: 12)
        }
        .buttonStyle(.borderless)
        .help("Copy short link \(ShortLink.make(ref)) (⇧⌘C)")
        .accessibilityLabel("Copy short link")
    }
}

struct ToastBanner: View {
    var bottomInset: CGFloat?
    @Environment(AppModel.self) private var app

    var body: some View {
        if let text = app.toast {
            let harbor = app.toastKind == .sailed
            HStack(spacing: harbor ? 12 : 8) {
                if harbor {
                    HarborShipGlide()
                } else {
                    ToastGlyph(kind: app.toastKind, serial: app.toastSerial)
                }
                if let detail = app.toastDetail {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(text)
                            .font(harbor ? .syBody.weight(.semibold) : .syCallout.weight(.medium))
                            .foregroundStyle(Color.syText)
                            .lineLimit(1)
                        Text(detail)
                            .font(.syCallout)
                            .foregroundStyle(Color.syMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .layoutPriority(1)
                } else {
                    Text(text).foregroundStyle(Color.syText).lineLimit(app.toastIsError ? 6 : 2)
                }
                if let action = app.toastAction {
                    Rectangle().fill(Color.syLineStrong).frame(width: 1, height: 14)
                    Button(action.title) { app.runToastAction() }
                        .buttonStyle(.borderless)
                        .font(.syCallout.weight(.semibold))
                        .foregroundStyle(Color.syLink)
                        .fixedSize()
                }
                if app.toastIsError {
                    Button {
                        copyToPasteboard(text, announce: false)
                        app.dismissToast()
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help("Copy the message and dismiss")
                        .accessibilityLabel("Copy the message and dismiss")
                }
                if app.toastIsError || app.toastAction != nil || harbor {
                    Button { app.dismissToast() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Dismiss")
                        .accessibilityLabel("Dismiss")
                }
            }
            .frame(minWidth: harbor ? 420 : nil, maxWidth: harbor ? 640 : 560)
            .font(.syCallout)
            .padding(.horizontal, harbor ? 16 : 14)
            .padding(.vertical, harbor ? 12 : 8)
            .pyGlass(in: RoundedRectangle(cornerRadius: Radius.xl, style: .continuous), tint: app.toastIsError ? Color.syRed.opacity(0.12) : nil)
            .elevation(.floating)
            .padding(.bottom, bottomInset ?? (app.clipboardRoute == nil && app.rateLimitedUntil == nil ? 16 : 0))
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(app.toastSerial)
        }
    }
}

struct HarborShipGlide: View {
    static let size: CGFloat = 40
    static let travel: CGFloat = 24
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glide: CGFloat = 0
    @State private var wake: CGFloat = 0
    @State private var wakeShown = true

    var body: some View {
        let height = Self.size * 2 / 3
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(Color.sySky)
                .frame(width: wake, height: 1.5)
                .offset(y: -height * 0.28)
                .opacity(wakeShown && !reduceMotion ? 1 : 0)
            PullYardLogoMark(progress: 1, size: Self.size)
                .frame(height: height, alignment: .bottom)
                .offset(x: reduceMotion ? Self.travel : glide)
        }
        .frame(width: Self.size + Self.travel, height: height, alignment: .bottomLeading)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(Motion.curve(Motion.Dur.story)) {
                glide = Self.travel
                wake = Self.travel + 6
            } completion: {
                withAnimation(.easeOut(duration: Motion.Dur.slow)) { wakeShown = false }
            }
        }
        .accessibilityHidden(true)
    }
}

struct ShipLineDrawOn: View {
    var size: CGFloat
    var color: Color = .syDim
    var duration: Double = Motion.Dur.story
    var play = true
    @State private var start = Date()
    @State private var done = false

    var body: some View {
        if !play || Motion.reduced || done {
            ShipLineMark(size: size, color: color)
        } else {
            TimelineView(.animation) { context in
                let t = min(1, context.date.timeIntervalSince(start) / duration)
                ShipLineMark(progress: Motion.easeInOut(t), size: size, color: color)
            }
            .task {
                start = Date()
                try? await Task.sleep(for: .seconds(duration))
                done = true
            }
        }
    }
}

private struct ToastGlyph: View {
    let kind: ToastKind
    let serial: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sailed = false

    var body: some View {
        switch kind {
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.syRed)
        case .info:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.syGreen)
        case .notice:
            Image(systemName: "bell.fill").foregroundStyle(Color.sySky)
        case .ask:
            Image(systemName: "star").foregroundStyle(Color.syMuted)
        case .fixLanded:
            CompletionMark(size: 15, color: .syGreen, play: !reduceMotion)
        case .queueClear:
            ShipLineDrawOn(size: 24, color: .sySky)
        case .sailed:
            PullYardLogoMark(progress: 1, size: 26)
        case .approved:
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(Color.syGreen)
                .scaleEffect(sailed || reduceMotion ? 1 : 1.6)
                .opacity(sailed || reduceMotion ? 1 : 0)
                .onAppear { withAnimation(Motion.settle) { sailed = true } }
        case .merged:
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.syWake)
                    .frame(width: sailed ? 18 : 0, height: 2)
                    .offset(y: 7)
                    .opacity(sailed ? 0 : 1)
                PullYardLogoMark(progress: 1, size: 26)
                    .offset(x: sailed || reduceMotion ? 0 : -16)
            }
            .frame(width: 30, height: 18, alignment: .trailing)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(Motion.curve(Motion.Dur.story)) { sailed = true }
            }
        }
    }
}
