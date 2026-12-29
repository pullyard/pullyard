import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class ChatTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onKey: ((NSEvent) -> Bool)?
    var onPasteImage: ((Data, String) -> Void)?
    var showsWholeText: (() -> Bool)?

    override func scrollRangeToVisible(_ range: NSRange) {
        if showsWholeText?() == true { return }
        super.scrollRangeToVisible(range)
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        if event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
            } else {
                onSubmit?()
            }
            return
        }
        super.keyDown(with: event)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func paste(_ sender: Any?) {
        let images = Self.pastedImages(from: .general)
        guard !images.isEmpty else { return pasteAsPlainText(sender) }
        for image in images { onPasteImage?(image.data, image.type) }
    }

    /// Images on the pasteboard: copied image files (Finder), or image data
    /// from a screenshot or another app. Screenshot tools often put the file
    /// name next to the picture as plain text, so image data wins over text
    /// unless the copy is rich text (a document that happens to hold a picture).
    static func pastedImages(from pb: NSPasteboard) -> [(data: Data, type: String)] {
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let files = urls.compactMap { url -> (Data, String)? in
            guard let type = UTType(filenameExtension: url.pathExtension.lowercased()), type.conforms(to: .image),
                  let data = try? Data(contentsOf: url) else { return nil }
            return image(data, type: type)
        }
        if !files.isEmpty { return files }
        if !urls.isEmpty { return [] }
        let types = pb.types ?? []
        let rich = types.contains(.rtf) || types.contains(.rtfd) || types.contains(.html)
        // Copy Image in a browser or messenger puts the picture next to HTML whose text is just
        // the image's link (or nothing): that is a picture, not a rich-text document.
        let plain = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let justALink = plain.isEmpty || (!plain.contains(" ") && (plain.hasPrefix("http://") || plain.hasPrefix("https://") || plain.hasPrefix("file://")))
        if rich, !justALink { return [] }
        for t in [NSPasteboard.PasteboardType.png, .init(UTType.jpeg.identifier), .init(UTType.gif.identifier), .init(UTType.webP.identifier), .init(UTType.heic.identifier), .tiff] {
            if let data = pb.data(forType: t), let type = UTType(t.rawValue), let out = image(data, type: type) { return [out] }
        }
        return []
    }

    private static func image(_ data: Data, type: UTType) -> (Data, String)? {
        if let mime = [UTType.png: "image/png", .jpeg: "image/jpeg", .gif: "image/gif", .webP: "image/webp"][type] { return (data, mime) }
        guard let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, "image/png")
    }
}

struct ChatInputView: NSViewRepresentable {
    @Binding var text: String
    @Binding var caret: Int
    var focusToken: Int
    var onSubmit: () -> Void
    var onKey: (NSEvent) -> Bool
    var onPasteImage: (Data, String) -> Void
    /// Base font size before text zoom.
    var fontSize: CGFloat = 13
    /// Floating glass composer: no text insets (the text starts flush with the capsule padding,
    /// like the mockup's `.input`) and a 34pt minimum height.
    var compact = false
    var zoom = TextZoom.shared.scale

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let tv = ChatTextView()
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: TextZoom.shared.size(fontSize))
        tv.drawsBackground = false
        tv.textContainerInset = compact ? .zero : NSSize(width: 4, height: 6)
        if compact { tv.textContainer?.lineFragmentPadding = 0 }
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.delegate = context.coordinator
        tv.showsWholeText = { [weak coordinator = context.coordinator] in coordinator?.showsWholeText ?? false }
        tv.onSubmit = { context.coordinator.parent.onSubmit() }
        tv.onKey = { context.coordinator.parent.onKey($0) }
        tv.onPasteImage = { context.coordinator.parent.onPasteImage($0, $1) }
        scroll.documentView = tv
        context.coordinator.textView = tv
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = context.coordinator.textView else { return }
        if tv.string != text {
            tv.string = text
            let pos = min(caret, (text as NSString).length)
            tv.setSelectedRange(NSRange(location: pos, length: 0))
        }
        let size = TextZoom.shared.size(fontSize)
        if tv.font?.pointSize != size {
            tv.font = .systemFont(ofSize: size)
        }
        if context.coordinator.focusToken != focusToken {
            context.coordinator.focusToken = focusToken
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? scroll.frame.width
        let measured = width.isFinite && width > 1 ? width : scroll.frame.width
        return CGSize(width: width, height: context.coordinator.height(width: measured))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let measuring = ChatInputMeasure()
        var parent: ChatInputView
        weak var textView: ChatTextView?
        var focusToken = 0

        init(_ parent: ChatInputView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            parent.caret = tv.selectedRange().location
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView else { return }
            if parent.caret != tv.selectedRange().location { parent.caret = tv.selectedRange().location }
        }

        var showsWholeText: Bool {
            guard let tv = textView, let scroll = tv.enclosingScrollView else { return false }
            return textHeight(tv, width: scroll.frame.width) <= ChatInputMetrics.maxText
        }

        func height(width: CGFloat) -> CGFloat {
            guard let tv = textView else { return ChatInputMetrics.minCompact }
            return ChatInputMetrics.height(text: textHeight(tv, width: width), compact: parent.compact, inset: tv.textContainerInset.height)
        }

        private func textHeight(_ tv: NSTextView, width: CGFloat) -> CGFloat {
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return 0 }
            let inner = width - tv.textContainerInset.width * 2
            guard abs(tc.size.width - inner) > 0.5 else {
                lm.ensureLayout(for: tc)
                return lm.usedRect(for: tc).height
            }
            return measuring.height(of: tv, width: inner, padding: tc.lineFragmentPadding)
        }
    }
}

enum ChatInputMetrics {
    static let minCompact: CGFloat = 34
    static let minText: CGFloat = 22
    static let maxText: CGFloat = 200

    static func height(text: CGFloat, compact: Bool, inset: CGFloat) -> CGFloat {
        compact ? max(minCompact, min(maxText, text)) : min(maxText, max(minText, text)) + inset * 2
    }
}

@MainActor
final class ChatInputMeasure {
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)

    init() {
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
    }

    func height(of view: NSTextView, width: CGFloat, padding: CGFloat) -> CGFloat {
        guard let source = view.textStorage else { return 0 }
        if !storage.isEqual(to: source) { storage.setAttributedString(source) }
        container.lineFragmentPadding = padding
        container.size = NSSize(width: max(1, width), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container).height
    }
}

enum CompletionKind { case slash, file }

struct CompletionItem: Identifiable, Hashable {
    let id: String
    let title: String
    let detail: String
    let insert: String
}

struct ChatComposer: View {
    var gate = SectionGate()
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @State private var historyIndex: Int?
    let tab: ClaudeTab
    let chat: ChatSession
    /// Liquid Glass layout: the composer is a floating rounded capsule over the transcript, with
    /// the permission and to-do strips as small glass panels above it. The caller wraps it in a
    /// `PYGlassGroup` and adds the window margins. False keeps the flat docked layout.
    var floating = false
    private var text: String {
        get { chat.draftText }
        nonmutating set { chat.draftText = newValue }
    }
    private var images: [ChatImage] {
        get { chat.draftImages }
        nonmutating set { chat.draftImages = newValue }
    }
    private var attachedFiles: [URL] {
        get { chat.draftFiles }
        nonmutating set { chat.draftFiles = newValue }
    }
    @State private var caret = 0
    @State private var completion: CompletionKind?
    @State private var query = ""
    @State private var selected = 0
    @State private var files: [String] = []
    @State private var focusToken = 0
    @State private var recorder = WhisperRecorder()
    @State private var dictationError: String?
    @State private var completionMemo = CompletionMemo()

    var body: some View {
        layout
            .onChange(of: text) { updateCompletion() }
            .onChange(of: caret) { updateCompletion() }
            .onChange(of: chat.draftRequest) {
                guard let draft = chat.draftRequest else { return }
                text = draft
                caret = (draft as NSString).length
                focusToken += 1
                chat.draftRequest = nil
            }
            .onChange(of: chat.droppedItems.count) { consumeDrops() }
            .onAppear {
                caret = (text as NSString).length
                consumeDrops()
            }
            .background {
                if !gate.hidden {
                    Button("") { cycleMode() }.keyboardShortcut(.tab, modifiers: .shift).hidden()
                    Button("") { focusToken += 1 }.keyboardShortcut("j", modifiers: [.command]).hidden()
                }
            }
    }

    @ViewBuilder
    private var layout: some View {
        if floating {
            // One continuous glass stack (no gaps the transcript shows through): the sleeping,
            // permission and to-do strips are the top sections of the composer capsule, each
            // separated from the next by a hairline. One static glass background behind it all.
            let sleeping = chat.sleeping && !chat.running
            VStack(spacing: 0) {
                if sleeping {
                    ChatSleepingStrip(chat: chat, glass: true)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .modifier(ComposerSectionDivider())
                }
                if let pending = chat.pendingPermissions.first(where: { !$0.resolved }) {
                    permissionStrip(pending)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background {
                            // Amber wash for the section; rounded on top only when it is the
                            // capsule's first section.
                            UnevenRoundedRectangle(topLeadingRadius: sleeping ? 0 : GlassChrome.composerRadius, topTrailingRadius: sleeping ? 0 : GlassChrome.composerRadius, style: .continuous)
                                .fill(Color.syAmber.opacity(0.10))
                        }
                        .modifier(ComposerSectionDivider())
                        .transition(.opacity)
                }
                TodoProgressBar(todos: chat.currentTodos, floating: true)
                // Mockup `.composer`: padding 12 12 10 18, radius 26.
                editor
                    .padding(EdgeInsets(top: 12, leading: 18, bottom: 10, trailing: 12))
            }
            .pyGlass(in: RoundedRectangle(cornerRadius: GlassChrome.composerRadius, style: .continuous))
            .animation(Motion.smooth, value: chat.pendingPermissions.contains { !$0.resolved })
        } else {
            VStack(spacing: 0) {
                Rectangle().fill(Color.syLine).frame(height: 1)
                if let pending = chat.pendingPermissions.first(where: { !$0.resolved }) {
                    permissionStrip(pending)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.syAmber.opacity(0.08))
                        .overlay(alignment: .bottom) { Rectangle().fill(Color.syAmber.opacity(0.35)).frame(height: 1) }
                }
                TodoProgressBar(todos: chat.currentTodos)
                editor
                    .padding(10)
                    .pyGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), fallback: .syRaised)
                    .padding(12)
            }
        }
    }

    private func permissionStrip(_ pending: PermissionRequest) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill").foregroundStyle(Color.syAmber)
            if pending.toolName == "AskUserQuestion" || pending.toolName == "ExitPlanMode" {
                Text(pending.toolName == "AskUserQuestion" ? "Claude asked a question — answer above" : "Claude is waiting for plan approval above").font(.syCallout)
                Spacer()
            } else {
                Text("Claude needs permission: \(pending.toolName)").font(.syCallout)
                Spacer()
                if floating {
                    Button("Deny") { chat.respond(pending, allow: false) }.buttonStyle(GlassPillButtonStyle())
                    Button("Allow") { chat.respond(pending, allow: true) }.buttonStyle(GlassPrimaryButtonStyle())
                } else {
                    Button("Allow") { chat.respond(pending, allow: true) }.controlSize(.small).buttonStyle(.borderedProminent)
                    Button("Deny") { chat.respond(pending, allow: false) }.controlSize(.small)
                }
            }
        }
    }

    /// Completions, attachments, the input, dictation and the control row.
    private var editor: some View {
        VStack(alignment: .leading, spacing: floating ? 0 : 6) {
            if completion != nil, !completionItems.isEmpty {
                completionList
                    .padding(.bottom, floating ? 6 : 0)
            }
            if !images.isEmpty || !attachedFiles.isEmpty {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { index, img in
                        ZStack(alignment: .topTrailing) {
                            if let ns = img.image {
                                Button { ChatPreviewItem.open(images.map(ChatPreviewItem.init(image:)), at: index) } label: {
                                    Image(nsImage: ns).resizable().scaledToFill().frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(PYPress())
                                .help("Open preview")
                            }
                            Button { images.removeAll { $0.id == img.id } } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(PYPress())
                            .help("Remove image")
                            .accessibilityLabel("Remove image")
                            .offset(x: 4, y: -4)
                        }
                    }
                    ForEach(attachedFiles, id: \.self) { url in
                        ChatFileChip(url: url, onOpen: { ChatQuickLook.shared.show(attachedFiles, at: attachedFiles.firstIndex(of: url) ?? 0) }, onRemove: {
                            attachedFiles.removeAll { $0 == url }
                        })
                    }
                }
                .padding(.bottom, floating ? 6 : 0)
            }
            ZStack(alignment: .topLeading) {
                ChatInputView(text: Binding(get: { chat.draftText }, set: { chat.draftText = $0 }), caret: $caret, focusToken: focusToken, onSubmit: submit, onKey: handleKey, onPasteImage: { data, type in
                    attach(ChatImage(data: data, mediaType: type))
                }, fontSize: floating ? 14.5 : 13, compact: floating)
                .fixedSize(horizontal: false, vertical: true)
                if text.isEmpty {
                    Text(chat.busy ? "Message will be queued…" : "Ask Claude or describe a task…")
                        .font(floating ? .sy(size: 14.5) : nil)
                        .foregroundStyle(placeholderColor)
                        .padding(.leading, floating ? 0 : 9)
                        .padding(.top, floating ? 0 : 6)
                        .allowsHitTesting(false)
                }
            }
            if recorder.phase != .idle {
                DictationBar(recorder: recorder, onStop: dictate, onCancel: { recorder.cancel() })
                    .padding(.bottom, floating ? 6 : 0)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            bottomBar
        }
        .animation(Motion.smooth, value: recorder.phase)
    }

    private var bottomBar: some View {
        HStack(spacing: floating ? 11 : 8) {
            // Never wider than the chat column: full labels if they fit, icon-only labels
            // if not, and as a last resort the left group scrolls sideways. The limits
            // and the send button on the right always stay visible.
            ViewThatFits(in: .horizontal) {
                leftControls(compact: false)
                leftControls(compact: true)
                ScrollView(.horizontal, showsIndicators: false) { leftControls(compact: true) }
            }
            .layoutPriority(-1)
            Spacer()
            if floating {
                // Mockup `.usage`: 10pt gap between the limits, the ring and the round button.
                HStack(spacing: 10) { trailingControls }
            } else {
                trailingControls
            }
        }
        .font(floating ? .sy(size: 12.5) : .syCaption)
        .modifier(MutedRow(active: floating))
        .controlSize(.small)
        .animation(Motion.smooth, value: chat.busy)
    }

    @ViewBuilder
    private var trailingControls: some View {
        UsageRingButton(chat: chat, floating: floating)
        if chat.busy {
            ComposerRoundButton(icon: "stop.fill", style: .stop, help: "Stop (Esc)", floating: floating, panel: panelColor) { chat.interrupt() }
                .transition(.opacity.combined(with: .offset(x: 6)))
        }
        let hasContent = !(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty && attachedFiles.isEmpty)
        if !chat.busy || hasContent {
            ComposerRoundButton(icon: "arrow.up", style: .send, enabled: hasContent, help: chat.busy ? "Queue message (↩)" : "Send (↩)", floating: floating, panel: panelColor) { submit() }
                .transition(.opacity)
        }
    }

    /// Mockup `--dim` (#7E7E7E in dark System). System's tertiary label is far darker on the
    /// glass capsule, so the floating composer uses the mockup value there.
    private var placeholderColor: Color {
        guard floating, !Theme.isBrand else { return .syDim }
        return colorScheme == .dark ? Color(white: 0x7E / 255.0) : Color(white: 0x8A / 255.0)
    }

    /// Solid panel colour of the theme (mockup `--content-solid`), used for the stop glyph.
    private var panelColor: Color {
        let dark = colorScheme == .dark
        if Theme.isBrand { return Color(nsColor: NSColor.syPanel.usingColorSpace(.sRGB).map { $0.withAlphaComponent(1) } ?? NSColor(hex: dark ? 0x121419 : 0xFFFFFF)) }
        return Color(nsColor: NSColor(hex: dark ? 0x1C1C1B : 0xFFFFFF))
    }

    /// Control-row menu label. Floating: icon, text and a small light chevron in the row colour
    /// (mockup `.crow .o`); docked: the system label.
    private func leftControls(compact: Bool) -> some View {
        HStack(spacing: floating ? 11 : 8) {
            if let policy = chat.launchPolicy {
                // A pipeline step runs with fixed limits, so there is no mode to pick.
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                    if !compact { Text(policy.rights).lineLimit(1) }
                }
                .foregroundStyle(Color.syAccent)
                .help("\(policy.rights). The pipeline sets what this step may do, so its mode can’t be changed")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(policy.rights), set by the pipeline")
            } else {
                Menu {
                    ForEach(ClaudeMode.allCases) { m in
                        Button { pickMode(m.rawValue) } label: { checked(m.title, chat.permissionMode == m.rawValue) }
                    }
                    defaultsFooter(isDefault: defaults.mode.rawValue == chat.permissionMode) { defaults.adopt(mode: chat.permissionMode) }
                    permissionRuleItems
                } label: {
                    barLabel(compact: compact, modeTitle, icon: modeIcon, tint: .syAccent)
                }
                .modifier(ComposerMenuStyle(floating: floating))
                .help("Permission mode (⇧⇥ to cycle)")
            }
            Menu {
                ForEach(chat.models) { m in
                    Button { pickModel(m.value) } label: { checked(m.description.isEmpty ? m.displayName : "\(m.displayName) — \(m.description)", chat.modelValue == m.value) }
                }
                defaultsFooter(isDefault: defaults.model == (chat.modelValue == "default" ? "" : chat.modelValue)) { defaults.adopt(model: chat.modelValue) }
            } label: {
                barLabel(compact: compact, modelTitle, icon: "cpu")
            }
            .modifier(ComposerMenuStyle(floating: floating))
            // Floating: never greyed out while the model list loads (the label stays muted
            // like its neighbours); the menu just has nothing to pick yet.
            .disabled(!floating && chat.models.isEmpty)
            if !effortLevels.isEmpty {
                Menu {
                    Button { pickEffort("") } label: { checked("Default", chat.effort.isEmpty) }
                    ForEach(effortLevels, id: \.self) { e in
                        Button { pickEffort(e) } label: { checked(e, chat.effort == e) }
                    }
                    defaultsFooter(isDefault: defaults.effort.rawValue == chat.effort) { defaults.adopt(effort: chat.effort) }
                } label: {
                    barLabel(compact: compact, chat.effort.isEmpty ? "effort" : chat.effort, icon: "gauge.with.dots.needle.50percent")
                }
                .modifier(ComposerMenuStyle(floating: floating))
            }
            if chat.preparingWorktree {
                HStack(spacing: 5) {
                    WakeLoader()
                    Text("Creating worktree…")
                }
                .foregroundStyle(Color.syMuted)
            } else if chat.worktreeAvailable || chat.worktreeCheckError != nil, chat.items.isEmpty {
                barToggle(compact: compact, Binding(get: { chat.useWorktree }, set: { chat.useWorktree = $0 })) {
                    Label("Worktree", systemImage: "arrow.triangle.branch")
                } compactLabel: {
                    Text("Worktree")
                }
                .help("Start this session in its own git worktree on a new claude/… branch, under .claude/worktrees")
            } else if !chat.items.isEmpty {
                barToggle(compact: compact, Binding(get: { chat.autoSendNow }, set: { chat.autoSendNow = $0 })) {
                    Label("Auto send now", systemImage: "bolt")
                } compactLabel: {
                    Text("Auto send now")
                }
                .help(AgentDefaults.shared.sendNowMode == .fork
                      ? "Messages you send while Claude is working are answered right away by a parallel copy of the chat, while Claude keeps working"
                      : "Messages you send while Claude is working reach it at its next step, marked as high priority, instead of waiting for the turn to end")
            }
            // MCP server status ("N down") was removed from the composer bar on request.
            Menu {
                let saved = PromptLibrary.shared.prompts
                ForEach(saved) { prompt in
                    Button(prompt.title) { insertSaved(prompt) }
                }
                if !saved.isEmpty { Divider() }
                Button("Save Current Text as a Prompt") { PromptLibrary.shared.add(text: text) }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Manage Saved Prompts…") {
                    UserDefaults.standard.set("agents", forKey: "settings.tab")
                    openSettings()
                }
            } label: {
                Image(systemName: "bookmark")
            }
            .modifier(ComposerMenuStyle(floating: floating))
            .menuIndicator(.hidden)
            .foregroundStyle(Color.syMuted)
            .help("Saved prompts")
            .accessibilityLabel("Saved prompts")
            Button { attachImage() } label: { Image(systemName: "photo.badge.plus") }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.syMuted)
                .help("Attach image")
                .accessibilityLabel("Attach image")
            Button { dictate() } label: { dictationIcon }
                .buttonStyle(.borderless)
                .foregroundStyle(recorder.phase == .recording ? Color.syRed : Color.syMuted)
                .disabled(recorder.phase == .transcribing)
                .help(dictationHelp)
                .accessibilityLabel(recorder.phase == .recording ? "Stop dictation" : "Dictate a prompt")
                .alert("Dictation didn’t work", isPresented: Binding(get: { dictationError != nil }, set: { if !$0 { dictationError = nil } })) {
                    if !WhisperEngine.shared.isReady, WhisperEngine.shared.engine == .whisper {
                        Button("Open settings") { openSettings() }
                    }
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(dictationError ?? "")
                }
        }
    }

    @ViewBuilder
    private func barLabel(compact: Bool = false, _ title: String, icon: String, tint: Color? = nil, iconTint: Color? = nil) -> some View {
        if floating {
            HStack(spacing: 5) {
                Image(systemName: icon).foregroundStyle(iconTint ?? tint ?? Color.syMuted)
                if !compact { Text(title).lineLimit(1) }
                Image(systemName: "chevron.down").font(.sy(size: 8, weight: .regular))
            }
            .foregroundStyle(tint ?? Color.syMuted)
            .contentShape(Rectangle())
            .help(compact ? title : "")
        } else if compact {
            Label(title, systemImage: icon).labelStyle(.iconOnly).help(title)
        } else {
            Label(title, systemImage: icon)
        }
    }

    @ViewBuilder
    private func barToggle<L: View, C: View>(compact: Bool = false, _ isOn: Binding<Bool>, @ViewBuilder label: () -> L, @ViewBuilder compactLabel: () -> C) -> some View {
        if floating && compact {
            Toggle(isOn: isOn, label: compactLabel)
                .toggleStyle(ComposerCheckboxStyle())
                .labelsHidden()
                .fixedSize()
        } else if floating {
            Toggle(isOn: isOn, label: compactLabel)
                .toggleStyle(ComposerCheckboxStyle())
                .fixedSize()
        } else if compact {
            Toggle(isOn: isOn, label: compactLabel)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .fixedSize()
        } else {
            Toggle(isOn: isOn, label: label)
                .toggleStyle(.checkbox)
                .foregroundStyle(Color.syMuted)
                .fixedSize()
        }
    }

    private func insertSaved(_ prompt: SavedPrompt) {
        let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = current.isEmpty ? prompt.text : current + "\n\n" + prompt.text
        focusToken += 1
    }

    @ViewBuilder
    private var dictationIcon: some View {
        switch recorder.phase {
        case .idle:
            Image(systemName: "mic")
        case .recording:
            Image(systemName: "stop.circle.fill")
        case .transcribing:
            PYLoader(size: 12, label: "Transcribing")
        }
    }

    private var dictationHelp: String {
        let whisper = WhisperEngine.shared
        guard whisper.engine == .whisper else { return "Dictate a prompt (macOS dictation)" }
        switch recorder.phase {
        case .idle: return "Dictate with Whisper (" + whisper.language.title + ")"
        case .recording: return "Stop and transcribe"
        case .transcribing: return "Transcribing…"
        }
    }

    private func dictate() {
        let whisper = WhisperEngine.shared
        guard whisper.engine == .whisper else {
            focusToken += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                NSApp.sendAction(Selector(("startDictation:")), to: nil, from: nil)
            }
            return
        }
        guard whisper.isReady else {
            dictationError = WhisperError.notDownloaded.localizedDescription
            return
        }
        switch recorder.phase {
        case .idle:
            whisper.prewarm()
            Task {
                do {
                    try await recorder.start()
                    focusToken += 1
                } catch {
                    dictationError = error.localizedDescription
                }
            }
        case .recording:
            let samples = recorder.stop()
            Task {
                do {
                    let spoken = try await recorder.transcribe(samples)
                    let current = text
                    text = current.isEmpty ? spoken : current + (current.hasSuffix(" ") || current.hasSuffix("\n") ? "" : " ") + spoken
                    focusToken += 1
                } catch WhisperError.empty {
                } catch {
                    dictationError = error.localizedDescription
                }
            }
        case .transcribing:
            break
        }
    }

    private var modeTitle: String { (ClaudeMode(rawValue: chat.permissionMode) ?? .standard).title }

    private var modeIcon: String {
        switch chat.permissionMode {
        case "acceptEdits": return "pencil.and.outline"
        case "plan": return "list.bullet.clipboard"
        case "auto": return "bolt"
        default: return "hand.raised"
        }
    }

    private var modelTitle: String {
        if let name = chat.models.first(where: { $0.value == chat.modelValue })?.displayName { return name }
        if chat.model.isEmpty { return "Model" }
        guard floating else { return chat.model.replacingOccurrences(of: "claude-", with: "") }
        // Before the CLI reports its model list: the remembered display name, else a readable
        // form of the id ("claude-sonnet-5-5" → "Sonnet 5.5").
        if let known = AgentDefaults.shared.knownModels.first(where: { $0.value == chat.model || $0.value == chat.modelValue })?.displayName {
            return known
        }
        return Self.readableModel(chat.model)
    }

    static func readableModel(_ id: String) -> String {
        var raw = id.replacingOccurrences(of: "claude-", with: "")
        if let bracket = raw.firstIndex(of: "[") { raw = String(raw[..<bracket]) }
        let parts = raw.split(separator: "-").map(String.init)
        let words = parts.filter { $0.allSatisfy(\.isLetter) }
        let numbers = parts.filter { $0.allSatisfy(\.isNumber) && $0.count < 8 }
        guard !words.isEmpty else { return raw }
        let family = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        return numbers.isEmpty ? family : family + " " + numbers.joined(separator: ".")
    }

    private var effortLevels: [String] {
        chat.models.first { $0.value == chat.modelValue }?.efforts ?? chat.models.first?.efforts ?? []
    }

    private var defaults: AgentDefaults { AgentDefaults.shared }

    private func pickMode(_ value: String) {
        guard chat.launchPolicy == nil else { return }
        chat.setPermissionMode(value)
        defaults.composerChanged(mode: value)
    }

    private func pickModel(_ value: String) {
        chat.setModel(value)
        defaults.composerChanged(model: value)
    }

    private func pickEffort(_ value: String) {
        chat.setEffort(value)
        defaults.composerChanged(effort: value)
    }

    @ViewBuilder
    private func defaultsFooter(isDefault: Bool, adopt: @escaping () -> Void) -> some View {
        Divider()
        if isDefault {
            Text("Default for New Chats")
        } else {
            Button("Use for New Chats", action: adopt)
        }
        Button("Agent Settings…") {
            UserDefaults.standard.set("agents", forKey: "settings.tab")
            openSettings()
        }
    }

    @ViewBuilder
    private var permissionRuleItems: some View {
        let project = URL(fileURLWithPath: chat.folder).appendingPathComponent(".claude/settings.local.json")
        let user = URL(fileURLWithPath: chat.configDir ?? ClaudeProfiles.shared.configDir()).appendingPathComponent("settings.json")
        Divider()
        Button("Saved rules for this project…") { NSWorkspace.shared.open(project) }
            .disabled(!FileManager.default.fileExists(atPath: project.path))
        Button("Saved rules for all projects…") { NSWorkspace.shared.open(user) }
            .disabled(!FileManager.default.fileExists(atPath: user.path))
    }

    @ViewBuilder
    private func checked(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func cycleMode() {
        let order = ClaudeMode.allCases.map(\.rawValue)
        let i = order.firstIndex(of: chat.permissionMode) ?? 0
        pickMode(order[(i + 1) % order.count])
    }

    private func submit() {
        if recorder.phase == .recording {
            dictate()
            return
        }
        if recorder.phase == .transcribing { return }
        if completion != nil, let item = completionItems[safe: selected] {
            accept(item)
            return
        }
        let message = ChatFileMention.compose(text, files: attachedFiles, folder: chat.folder)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty else { return }
        if chat.worktreeChecking, chat.useWorktree, chat.items.isEmpty {
            chat.lastError = "Still checking whether a worktree can be created here. Try again in a moment."
            return
        }
        if !tab.chatRunning { tab.ensureChatRunning() }
        chat.send(message, images: images)
        text = ""
        caret = 0
        images = []
        attachedFiles = []
        completion = nil
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        if e.keyCode == 53 {
            if recorder.phase == .recording { recorder.cancel(); return true }
            if completion != nil { completion = nil; return true }
            if chat.busy { chat.interrupt(); return true }
            return false
        }
        if completion == nil, e.keyCode == 126 || e.keyCode == 125 {
            return recallPrompt(older: e.keyCode == 126)
        }
        guard completion != nil, !completionItems.isEmpty else { return false }
        switch e.keyCode {
        case 125: selected = min(selected + 1, completionItems.count - 1); return true
        case 126: selected = max(selected - 1, 0); return true
        case 48:
            if let item = completionItems[safe: selected] { accept(item) }
            return true
        default: return false
        }
    }

    private func recallPrompt(older: Bool) -> Bool {
        let history = chat.sentPrompts
        guard !history.isEmpty else { return false }
        if let index = historyIndex, history.indices.contains(index), history[index] == text {
            let next = index + (older ? -1 : 1)
            if next < 0 { return true }
            if next >= history.count {
                historyIndex = nil
                text = ""
                caret = 0
                return true
            }
            show(history[next], at: next)
            return true
        }
        guard older, text.isEmpty else { return false }
        show(history[history.count - 1], at: history.count - 1)
        return true
    }

    private func show(_ prompt: String, at index: Int) {
        historyIndex = index
        text = prompt
        caret = (prompt as NSString).length
    }

    private var tokenRange: NSRange? {
        let ns = text as NSString
        let pos = min(caret, ns.length)
        var start = pos
        while start > 0 {
            let c = ns.character(at: start - 1)
            if c == 32 || c == 10 || c == 9 { break }
            start -= 1
        }
        guard start < pos || (start == pos && start < ns.length) else { return nil }
        return NSRange(location: start, length: pos - start)
    }

    private func updateCompletion() {
        guard let r = tokenRange, r.length > 0 else { completion = nil; return }
        let token = (text as NSString).substring(with: r)
        if token.hasPrefix("/"), r.location == 0 {
            completion = .slash
            query = String(token.dropFirst())
        } else if token.hasPrefix("@") {
            completion = .file
            query = String(token.dropFirst())
            if files.isEmpty { loadFiles() }
        } else {
            completion = nil
        }
        selected = 0
    }

    private var completionItems: [CompletionItem] {
        let key = "\(String(describing: completion))|\(query)|\(files.count)|\(chat.commands.count)"
        if completionMemo.key == key { return completionMemo.items }
        let items = buildCompletionItems()
        completionMemo.key = key
        completionMemo.items = items
        return items
    }

    private func buildCompletionItems() -> [CompletionItem] {
        switch completion {
        case .slash:
            let builtin: [ChatCommand] = [ChatCommand(name: "compact", description: "Compact the conversation"), ChatCommand(name: "clear", description: "Start a new session")]
            let all = builtin + chat.commands.filter { $0.name != "compact" && $0.name != "clear" }
            let q = query.lowercased()
            return all.filter { q.isEmpty || $0.name.lowercased().contains(q) }
                .sorted { ($0.name.lowercased().hasPrefix(q) ? 0 : 1, $0.name) < ($1.name.lowercased().hasPrefix(q) ? 0 : 1, $1.name) }
                .prefix(12)
                .map { CompletionItem(id: "/" + $0.name, title: "/" + $0.name, detail: $0.description, insert: "/" + $0.name + " ") }
        case .file:
            return RepoCodeModel.fuzzyMatch(query, in: files, limit: 12).map { CompletionItem(id: "@" + $0, title: ($0 as NSString).lastPathComponent, detail: $0, insert: "@" + $0 + " ") }
        case nil:
            return []
        }
    }

    private var completionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(completionItems.enumerated()), id: \.element.id) { i, item in
                HStack(spacing: 8) {
                    Text(item.title).font(.syCallout.weight(.medium)).foregroundStyle(Color.syText).lineLimit(1)
                    Text(item.detail).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.tail)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(i == selected ? Color.syText.opacity(0.08) : .clear))
                .contentShape(Rectangle())
                .onTapGesture { accept(item) }
            }
        }
        .padding(4)
        .card(radius: 8, fill: .sySunken)
    }

    private func accept(_ item: CompletionItem) {
        guard let r = tokenRange else { return }
        if item.insert == "/clear " {
            text = ""
            completion = nil
            tab.newChatInSameFolder()
            return
        }
        let ns = text as NSString
        text = ns.replacingCharacters(in: r, with: item.insert)
        caret = r.location + (item.insert as NSString).length
        completion = nil
        focusToken += 1
    }

    private func loadFiles() {
        let folder = tab.folder
        Task.detached {
            var list = Git.run(["ls-files", "--cached", "--others", "--exclude-standard"], in: folder).out.split(separator: "\n").map(String.init)
            if list.isEmpty, let e = FileManager.default.enumerator(atPath: folder) {
                while let p = e.nextObject() as? String, list.count < 5000 {
                    if p.hasPrefix(".git/") || p.contains("/node_modules/") || p.contains("/build/") { continue }
                    list.append(p)
                }
            }
            let result = Array(list.prefix(50_000))
            await MainActor.run { files = result }
        }
    }

    private func consumeDrops() {
        guard !chat.droppedItems.isEmpty else { return }
        let items = chat.droppedItems
        chat.droppedItems = []
        for item in items {
            switch item {
            case .file(let url): dropped(url)
            case .image(let data, let type): attach(ChatImage(data: data, mediaType: type))
            }
        }
        focusToken += 1
    }

    private func dropped(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext), let data = try? Data(contentsOf: url) {
            let type = ext == "jpg" ? "image/jpeg" : "image/" + ext
            if ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "gif" || ext == "webp" {
                attach(ChatImage(data: data, mediaType: type))
            } else if let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) {
                attach(ChatImage(data: png, mediaType: "image/png"))
            }
            return
        }
        let file = url.standardizedFileURL
        if !attachedFiles.contains(file) { attachedFiles.append(file) }
        focusToken += 1
    }

    private func attachImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .gif, .webP]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { dropped(url) }
    }

    private func attach(_ image: ChatImage) {
        guard let fitted = ChatImage.fitted(image) else {
            chat.items.append(.notice(id: UUID().uuidString, text: "Image is too large to attach, even after downscaling", isError: true))
            return
        }
        images.append(fitted)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

struct ComposerRoundButton: View {
    enum Style { case send, stop }
    let icon: String
    let style: Style
    var enabled = true
    let help: String
    /// Floating glass composer: 30pt circle; stop = text-colour disc holding a 9×9 square in
    /// the panel colour (mockup `.stopbtn`).
    var floating = false
    var panel: Color = .clear
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        if floating { floatingBody } else { dockedBody }
    }

    private var floatingBody: some View {
        Button(action: action) {
            ZStack {
                switch style {
                case .stop:
                    Circle().fill(Color.syText)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(panel)
                        .frame(width: 9, height: 9)
                case .send:
                    Circle().fill(enabled ? Color.syAccentFill : Color.syText.opacity(0.08))
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(enabled ? Color.white : Color.syDim)
                }
            }
            .frame(width: 30, height: 30)
            .opacity(hover && enabled && style == .stop ? 0.85 : 1)
            .brightness(hover && enabled && style == .send ? 0.06 : 0)
            .contentShape(Circle())
        }
        .buttonStyle(PYPress())
        .disabled(!enabled)
        .animation(Motion.smooth, value: enabled)
        .onScrollSafeHover { h in withAnimation(Motion.fade) { hover = h } }
        .help(help)
        .accessibilityLabel(style == .stop ? "Stop" : "Send")
    }

    private var dockedBody: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: style == .stop ? 9 : 11, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: 26, height: 26)
                .background(background)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(style == .stop ? Color.syLineStrong : .clear, lineWidth: 1))
                .brightness(hover && enabled && style == .send ? 0.06 : 0)
        }
        .buttonStyle(PYPress())
        .disabled(!enabled)
        .animation(Motion.smooth, value: enabled)
        .onScrollSafeHover { h in withAnimation(Motion.fade) { hover = h } }
        .help(help)
        .accessibilityLabel(style == .stop ? "Stop" : "Send")
    }

    private var foreground: Color {
        switch style {
        case .send: return enabled ? .white : Color.syDim
        case .stop: return hover ? BrandMark.hullTop : Color.syText
        }
    }

    @ViewBuilder
    private var background: some View {
        switch style {
        case .send:
            if enabled {
                Color.syAccentFill
            } else {
                Color.syText.opacity(0.08)
            }
        case .stop:
            Color.syText.opacity(hover ? 0.12 : 0.07)
        }
    }
}

struct TodoProgressBar: View {
    let todos: [[String: Any]]
    /// Drawn as a small floating glass panel above the composer capsule instead of a docked strip.
    var floating = false
    @State private var open = false
    @State private var finished: Int?

    private func status(_ t: [String: Any]) -> String { t["status"] as? String ?? "pending" }
    private func title(_ t: [String: Any]) -> String { t["activeForm"] as? String ?? t["content"] as? String ?? t["subject"] as? String ?? "" }

    var body: some View {
        let done = todos.filter { status($0) == "completed" }.count
        let complete = !todos.isEmpty && done == todos.count
        VStack(spacing: 0) { content(done: done) }
            .onChange(of: complete) { was, now in
                guard !was, now else { return }
                finished = todos.count
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(Motion.Dur.hold))
                    withAnimation(Motion.settle) { finished = nil }
                }
            }
    }

    private func finishedBar(_ count: Int) -> some View {
        HStack(spacing: 8) {
            DrawOnCheck(size: 14, color: .syAccent)
            Text(count == 1 ? "Done" : "All \(count) done")
                .font(.syCallout.weight(.medium))
                .foregroundStyle(Color.syText)
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .modifier(TodoStripBackground(floating: floating))
        .transition(.opacity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func content(done: Int) -> some View {
        if let finished, todos.isEmpty || done == todos.count {
            finishedBar(finished)
        } else if !todos.isEmpty, done < todos.count {
            let current = todos.first { status($0) == "in_progress" } ?? todos.first { status($0) != "completed" }
            VStack(alignment: .leading, spacing: 0) {
                Button { withAnimation(Motion.smooth) { open.toggle() } } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle().stroke(Color.syText.opacity(0.1), lineWidth: 2.5)
                            Circle()
                                .trim(from: 0, to: CGFloat(done) / CGFloat(max(todos.count, 1)))
                                .stroke(Color.syAccent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(Motion.smooth, value: done)
                        }
                        .frame(width: 14, height: 14)
                        Text("\(done)/\(todos.count)").countTransition(done).font(.syCaption.monospacedDigit().weight(.semibold)).foregroundStyle(Color.syMuted)
                        if let current {
                            Text(title(current)).font(.syCallout).foregroundStyle(Color.syText).lineLimit(1)
                                .id(title(current))
                                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity.combined(with: .offset(y: -6))))
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.up")
                            .font(.syCaption2.weight(.semibold))
                            .foregroundStyle(Color.syDim)
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .animation(Motion.smooth, value: current.map(title))
                if open {
                    TodoListView(todos: todos)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                        .transition(.opacity.combined(with: .offset(y: 6)))
                }
            }
            .modifier(TodoStripBackground(floating: floating))
            .transition(.opacity)
        }
    }
}

/// Hairline under a top section of the floating composer capsule (glass card ring colour).
private struct ComposerSectionDivider: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            Rectangle().fill(GlassChrome.cardRing(dark: scheme == .dark)).frame(height: 0.5).allowsHitTesting(false)
        }
    }
}

/// "Sleeping to save memory" notice above the composer (docked band or capsule section).
struct ChatSleepingStrip: View {
    let chat: ChatSession
    var glass = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz").foregroundStyle(Color.syMuted)
            Text("Sleeping to save memory. Send a message and it picks up where it left off.")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
            Spacer()
            if glass {
                Button("Wake up") { chat.wake() }.buttonStyle(GlassPillButtonStyle())
            } else {
                Button("Wake up") { chat.wake() }.controlSize(.small)
            }
        }
    }
}

/// Docked: a faint band with a hairline under it. Floating: a top section of the composer
/// capsule (the capsule draws the glass), separated from the editor by a hairline.
private struct TodoStripBackground: ViewModifier {
    let floating: Bool

    func body(content: Content) -> some View {
        if floating {
            content
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .modifier(ComposerSectionDivider())
        } else {
            content
                .background(Color.syText.opacity(0.03))
                .overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) }
        }
    }
}

/// Floating control row: every control in the row colour (mockup `.crow`: muted).
private struct MutedRow: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active { content.foregroundStyle(Color.syMuted) } else { content }
    }
}

/// Docked: system borderless menu with its own indicator. Floating: the label is drawn as-is
/// (plain), so its colour, font and small chevron match the mockup.
private struct ComposerMenuStyle: ViewModifier {
    let floating: Bool

    func body(content: Content) -> some View {
        if floating {
            content
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
        } else {
            content
                .menuStyle(.borderlessButton)
                .fixedSize()
        }
    }
}

/// Mockup `.chk`: 14×14, radius 4, accent fill with a white heavy check; 5pt to the label.
private struct ComposerCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(configuration.isOn ? Color.syAccentFill : Color.clear) // fill token keeps white legible
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(configuration.isOn ? Color.clear : Color.syMuted.opacity(0.6), lineWidth: 1)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .heavy))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 14, height: 14)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

final class CompletionMemo {
    var key = ""
    var items: [CompletionItem] = []
}
