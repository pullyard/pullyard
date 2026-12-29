import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Overview
//
// The chat transcript rendered as an HTML page in a WKWebView. WebKit scrolls on its own thread
// with GPU tiles (like Chromium in Electron apps), which gives Claude-Desktop-level smoothness.
//
// Data flow:
//   ChatSession (observable) ──body──▶ WebChatSerializer.entries ──▶ [WebChatEntry] (JSON per entry)
//   Coordinator diffs by JSON string ──▶ `py.apply({reset, order, upsert})` in the page
//   Page ──`py.send("module.action", payload)`──▶ WebChatActions.dispatch ──▶ module `handle`
//
// Each UI area is a module (`WebChatText`, `WebChatUser`, `WebChatTools`, `WebChatCards`) that
// owns: Swift serializers (entry → JSON dict), action handlers, and its CSS + JS. The page is
// assembled from `WebChatPage.modules`.
//
// JS API available to modules (defined in `WebChatCoreModule.js`):
//   py.renderers[kind] = (el, data, entry) => {}   render/patch one entry's content element
//   py.hooks.afterRender.push((wrapper, entry) => {})
//   py.state(id) -> persistent per-entry object (survives re-renders and re-orders)
//   py.send(action, payload)                       e.g. py.send("tools.toggle", {id})
//   py.esc(s), py.sf(name, size, weight)           SF Symbol as a currentColor mask <span>
//   py.md(text)                                    markdown → HTML (provided by WebChatText)
//   py.follow()                                    keep pinned to bottom after a size change
//   py.reduced                                     reduce-motion flag
// CSS variables: --sy-<token> colors (all Theme colors, e.g. --sy-text, --sy-muted, --sy-accent,
// --sy-agent-accent), --fs-<style> font sizes in px (body, callout, subheadline, footnote,
// caption, caption2, headline, title3, title2, title), --mono for the monospaced family.

/// One transcript row as sent to the page.
struct WebChatEntry: Equatable {
    let id: String
    let kind: String
    /// JSON object string for the entry (`{"id":…,"kind":…,"start":…,"data":{…}}`). Diffed as text.
    let json: String
}

/// What serializers and action handlers get to work with.
@MainActor
struct WebChatContext {
    let tab: ClaudeTab
    let chat: ChatSession
    let app: AppModel
    let resources: WebChatResources
    var folder: String { tab.folder }

    /// URL the page can load for in-memory bytes (pasted images, tool result images).
    func dataURL(_ data: Data, mime: String, key: String) -> String {
        resources.store(data, mime: mime, key: key)
        return "pyres://data/" + (key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key)
    }

    /// URL for a file on disk (images, videos, PDFs). Served as file:// — the page has read access.
    func fileURL(_ path: String) -> String { URL(fileURLWithPath: path).absoluteString }

    /// URL for an image of an `NSImage` (e.g. a decoded thumbnail); PNG-encoded once per key.
    func imageURL(_ image: NSImage, key: String) -> String {
        if !resources.has(key), let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            resources.store(png, mime: "image/png", key: key)
        }
        return "pyres://data/" + (key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key)
    }
}

/// Bytes the page loads through `pyres://`. SF Symbols are rendered on demand at
/// `pyres://sf/<name>?w=<weight>` as template PNGs (used as CSS masks).
@MainActor
final class WebChatResources: NSObject, WKURLSchemeHandler {
    private var blobs: [String: (Data, String)] = [:]
    private var order: [String] = []

    func has(_ key: String) -> Bool { blobs[key] != nil }

    func store(_ data: Data, mime: String, key: String) {
        guard blobs[key] == nil else { return }
        blobs[key] = (data, mime)
        order.append(key)
        if order.count > 400 { blobs[order.removeFirst()] = nil }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let host = url.host else { return fail(task) }
        let key = String(url.path.dropFirst()).removingPercentEncoding ?? ""
        switch host {
        case "data":
            guard let (data, mime) = blobs[key] else { return fail(task) }
            respond(task, data, mime)
        case "sf":
            let weight = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "w" }?.value ?? "regular"
            guard let data = Self.symbolPNG(key, weight: weight) else { return fail(task) }
            respond(task, data, "image/png")
        default:
            fail(task)
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private func respond(_ task: any WKURLSchemeTask, _ data: Data, _ mime: String) {
        // CSS masks (SF Symbols) are fetched in CORS mode, and the page's origin is file://.
        let headers = ["Content-Type": mime, "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*", "Cache-Control": "max-age=31536000"]
        task.didReceive(HTTPURLResponse(url: task.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(data)
        task.didFinish()
    }

    private func fail(_ task: any WKURLSchemeTask) {
        task.didFailWithError(URLError(.fileDoesNotExist))
    }

    private static var symbolCache: [String: Data] = [:]

    static func symbolPNG(_ name: String, weight: String) -> Data? {
        let cacheKey = name + "|" + weight
        if let hit = symbolCache[cacheKey] { return hit }
        let w: NSFont.Weight = switch weight {
        case "ultralight": .ultraLight
        case "light": .light
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        case "heavy": .heavy
        default: .regular
        }
        let config = NSImage.SymbolConfiguration(pointSize: 48, weight: w)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        let size = symbol.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let tinted = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.black.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        symbolCache[cacheKey] = png
        return png
    }
}

// MARK: - Serialization

enum WebChatSerializer {
    @MainActor
    static func entries(_ items: [ChatDisplayItem], ctx: WebChatContext) -> [WebChatEntry] {
        let starts = ChatView.turnStarts(items)
        var out: [WebChatEntry] = []
        out.reserveCapacity(items.count + 4)
        for item in items {
            let (kind, data): (String, [String: Any])
            switch item {
            case .item(let chatItem):
                switch chatItem {
                case .user(let id, let text, let images):
                    (kind, data) = ("user", WebChatUser.serialize(id: id, text: text, images: images, ctx: ctx))
                case .text(let t):
                    (kind, data) = ("text", WebChatText.serializeText(t, ctx: ctx))
                case .thinking(let t):
                    (kind, data) = ("thinking", WebChatText.serializeThinking(t, ctx: ctx))
                case .tool(let call):
                    (kind, data) = ("tool", WebChatTools.serializeTool(call, ctx: ctx))
                case .notice(let id, let text, let isError):
                    (kind, data) = ("notice", WebChatCards.serializeNotice(id: id, text: text, isError: isError, ctx: ctx))
                }
            case .tools(let id, let steps):
                (kind, data) = ("tools", WebChatTools.serializeGroup(id: id, steps: steps, ctx: ctx))
            }
            out.append(entry(id: item.id, kind: kind, start: starts.contains(item.id), data: data))
        }
        for (id, kind, data) in WebChatCards.footer(ctx: ctx) {
            out.append(entry(id: id, kind: kind, start: false, data: data))
        }
        return out
    }

    static func entry(id: String, kind: String, start: Bool, data: [String: Any]) -> WebChatEntry {
        let object: [String: Any] = ["id": id, "kind": kind, "start": start, "data": data]
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return WebChatEntry(id: id, kind: kind, json: json)
    }
}

// MARK: - Actions

enum WebChatActions {
    @MainActor
    static func dispatch(_ action: String, payload: [String: Any], ctx: WebChatContext) {
        let parts = action.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "text": WebChatText.handle(parts[1], payload: payload, ctx: ctx)
        case "user": WebChatUser.handle(parts[1], payload: payload, ctx: ctx)
        case "tools": WebChatTools.handle(parts[1], payload: payload, ctx: ctx)
        case "cards": WebChatCards.handle(parts[1], payload: payload, ctx: ctx)
        case "core": handleCore(parts[1], payload: payload, ctx: ctx)
        default: break
        }
    }

    @MainActor
    private static func handleCore(_ name: String, payload: [String: Any], ctx: WebChatContext) {
        switch name {
        case "link":
            guard let s = payload["url"] as? String else { return }
            if s.hasPrefix("file://"), let url = URL(string: s) {
                NSWorkspace.shared.open(url)
            } else if let url = URL(string: s) {
                NSWorkspace.shared.open(url)
            }
        case "copy":
            guard let s = payload["text"] as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
        case "open":
            // Open a local path (file chips, tool file paths). Relative paths resolve in the tab folder.
            guard var path = payload["path"] as? String, !path.isEmpty else { return }
            if !path.hasPrefix("/") && !path.hasPrefix("~") { path = (ctx.folder as NSString).appendingPathComponent(path) }
            NSWorkspace.shared.open(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        case "log":
            ChatFixture.log("PAGE " + (payload["text"] as? String ?? ""))
        case "reveal":
            guard let path = payload["path"] as? String else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        default:
            break
        }
    }
}

// MARK: - Theme tokens

enum WebChatTheme {
    /// Chat text runs a little larger than the rest of the app.
    static let chatScale: CGFloat = 1.08

    private static var colors: [(String, NSColor)] {
        [
            ("window", .syWindow), ("sidebar", .sySidebar), ("list", .syList), ("panel", .syPanel), ("raised", .syRaised),
            ("sunken", .sySunken), ("bar", .syBar), ("line", .syLine), ("line-strong", .syLineStrong), ("text", .syText),
            ("muted", .syMuted), ("dim", .syDim), ("accent", .syAccent), ("link", .syLink), ("sky", .sySky), ("violet", .syViolet),
            ("coral", .syCoral), ("coral-ink", .syCoralInk), ("coral-fill", .syCoralFill), ("on-coral", .syOnCoral),
            ("green", .syGreen), ("red", .syRed), ("amber", .syAmber), ("amber-ink", .syAmberInk), ("harbor-line", .syHarborLine),
            ("wake", .syWake), ("teal", .syTeal), ("indigo", .syIndigo), ("slate", .sySlate), ("add-bg", .syAddBG), ("del-bg", .syDelBG),
            ("hunk-bg", .syHunkBG), ("add-word", .syAddWord), ("del-word", .syDelWord), ("add-text", .syAddText), ("del-text", .syDelText),
            ("hunk-text", .syHunkText), ("gutter", .syGutter), ("accent-fill", .syAccentFill), ("green-fill", .syGreenFill),
            ("violet-fill", .syVioletFill), ("red-fill", .syRedFill), ("slate-fill", .sySlateFill), ("on-accent", .syOnAccent),
            ("hover", .syHover), ("selected", .sySelected),
            ("agent-accent", Theme.isBrand ? .syCoral : .controlAccentColor),
            ("agent-fill", Theme.isBrand ? .syCoralFill : .controlAccentColor),
            ("text-bg", .textBackgroundColor), ("control-accent", .controlAccentColor),
        ]
    }

    private static let styles: [(String, NSFont.TextStyle)] = [
        ("large-title", .largeTitle), ("title", .title1), ("title2", .title2), ("title3", .title3), ("headline", .headline),
        ("subheadline", .subheadline), ("body", .body), ("callout", .callout), ("footnote", .footnote),
        ("caption", .caption1), ("caption2", .caption2),
    ]

    @MainActor
    static func css(appearance: NSAppearance, zoom: CGFloat) -> String {
        var lines: [String] = []
        appearance.performAsCurrentDrawingAppearance {
            for (name, color) in colors {
                guard let c = color.usingColorSpace(.sRGB) else { continue }
                lines.append(String(format: "--sy-%@: rgba(%d,%d,%d,%.3f);", name,
                                    Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()),
                                    Int((c.blueComponent * 255).rounded()), c.alphaComponent))
            }
        }
        for (name, style) in styles {
            let base = NSFontDescriptor.preferredFontDescriptor(forTextStyle: style).pointSize
            lines.append(String(format: "--fs-%@: %.1fpx;", name, TextZoom.size(base * chatScale, at: zoom)))
        }
        lines.append(String(format: "--zoom: %.3f;", zoom * chatScale))
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        lines.append("color-scheme: \(dark ? "dark" : "light");")
        let glass = GlassChrome.isActive(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        guard glass else { return ":root{" + lines.joined() + "}" }
        return ":root{" + lines.joined() + glassRoot(dark: dark) + "}" + glassRules
    }

    /// Glass: the opaque sunken / raised tokens read as near-black code blocks and off-hue grey
    /// cards on the tinted content layer. Translucent shades of the content instead (the shared
    /// card tokens: black@.22 / .18 dark, text@.04 / .06 light) plus a 0.5px ring.
    private static func glassRoot(dark: Bool) -> String {
        dark
            ? "--sy-sunken: rgba(0,0,0,.22);--sy-raised: rgba(0,0,0,.18);--sy-glass-ring: rgba(255,255,255,.08);"
            : "--sy-sunken: color-mix(in srgb, var(--sy-text) 4%, transparent);"
                + "--sy-raised: color-mix(in srgb, var(--sy-text) 6%, transparent);--sy-glass-ring: rgba(0,0,0,.08);"
    }

    /// Glass-only rings on the blocks that use those tokens. `html` prefix outranks the base rules.
    private static let glassRules = """
    html .md-code::after, html .tl-mono::after, html .tl-diff::after, html .tl-card:not(.err):not(.denied):not(.pending)::after
      { border-width: .5px; border-color: var(--sy-glass-ring); }
    html .tl-mono { background: var(--sy-sunken); }
    html .md-tbl, html .perm .cmd, html .eb, html .wl, html .uw .u-bubble { box-shadow: inset 0 0 0 .5px var(--sy-glass-ring); }
    """
}

// MARK: - SwiftUI view

/// The chat transcript as a web page. Search and "jump to latest" stay native overlays driven by
/// `controller` (shared with the table chat).
struct WebChatView: View {
    @Environment(AppModel.self) private var app
    let tab: ClaudeTab
    let chat: ChatSession
    let highlight: String?
    let controller: ChatTableController
    @State private var resources = WebChatResources()

    var body: some View {
        // Serialised in `body` so observation tracks every property the serializers read:
        // a streaming token re-runs this, and the coordinator sends only the changed entry.
        let ctx = WebChatContext(tab: tab, chat: chat, app: app, resources: resources)
        let entries = WebChatSerializer.entries(chat.displayItems, ctx: ctx)
        WebChatRepresentable(ctx: ctx, entries: entries, highlight: highlight, zoom: TextZoom.shared.scale,
                             brand: Theme.isBrand, controller: controller)
    }
}

/// WKWebView tweaks: no reload/back items in the context menu, and dropped files or images
/// attach to the chat instead of navigating the page.
final class WebChatWebView: WKWebView {
    var onAppearanceChange: (() -> Void)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let keep: Set<String> = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierTranslate",
                                 "WKMenuItemIdentifierShareMenu", "WKMenuItemIdentifierSpeechMenu", "WKMenuItemIdentifierSearchWeb",
                                 "WKMenuItemIdentifierCopyLink", "WKMenuItemIdentifierOpenLink", "WKMenuItemIdentifierCopyImage"]
        menu.items.removeAll { item in
            guard let id = item.identifier?.rawValue else { return false }
            return id.hasPrefix("WKMenuItemIdentifier") && !keep.contains(id)
        }
        super.willOpenMenu(menu, with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    weak var dropChat: ChatSession?

    /// ⌘V while the transcript has focus: a copied picture is attached like a dropped one
    /// (the composer handles its own paste).
    @objc func paste(_ sender: Any?) {
        let images = ChatTextView.pastedImages(from: .general)
        // The transcript is read-only: without a picture there is nothing to paste here.
        guard let chat = dropChat, !images.isEmpty else { return }
        for image in images { chat.droppedItems.append(.image(image.data, image.type)) }
    }

    private func carriesAttachment(_ sender: any NSDraggingInfo) -> Bool {
        guard dropChat != nil else { return false }
        let pb = sender.draggingPasteboard
        return pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pb.canReadItem(withDataConformingToTypes: [UTType.image.identifier])
            || pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard carriesAttachment(sender) else { return super.draggingEntered(sender) }
        dropChat?.setDropHover(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard carriesAttachment(sender) else { return super.draggingUpdated(sender) }
        dropChat?.setDropHover(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropChat?.setDropHover(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        carriesAttachment(sender) ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard carriesAttachment(sender), let chat = dropChat else { return super.performDragOperation(sender) }
        chat.finishDrop()
        let pb = sender.draggingPasteboard
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            chat.droppedItems.append(contentsOf: urls.map { .file($0) })
            return true
        }
        // Photos (and other apps) drag "file promises": the file is written on request.
        if let promises = pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver], !promises.isEmpty {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PullYardDrops", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for promise in promises {
                promise.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: .main) { url, error in
                    guard error == nil else { return }
                    MainActor.assumeIsolated { chat.droppedItems.append(.file(url)) }
                }
            }
            return true
        }
        for item in pb.pasteboardItems ?? [] {
            guard let type = item.availableType(from: [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.image.identifier)]),
                  let data = item.data(forType: type),
                  let png = ChatDropDelegate.png(from: data) else { continue }
            chat.droppedItems.append(.image(png, "image/png"))
        }
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        if let sender, carriesAttachment(sender) { return }
        super.concludeDragOperation(sender)
    }
}

private struct WebChatRepresentable: NSViewRepresentable {
    let ctx: WebChatContext
    let entries: [WebChatEntry]
    let highlight: String?
    let zoom: CGFloat
    let brand: Bool
    let controller: ChatTableController

    func makeCoordinator() -> WebChatCoordinator { WebChatCoordinator() }

    func makeNSView(context: Context) -> WebChatWebView {
        let c = context.coordinator
        let config = WKWebViewConfiguration()
        config.userContentController.add(WebChatMessageProxy(c), name: "py")
        config.setURLSchemeHandler(ctx.resources, forURLScheme: "pyres")
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        config.mediaTypesRequiringUserActionForPlayback = .all
        // WebKit caps page rendering near 60 FPS by default; run at the display rate (120 Hz on
        // ProMotion) like Chromium. This was the last ~20% of perceived smoothness.
        WebKitFeatures.set("PreferPageRenderingUpdatesNear60FPSEnabled", false, in: config.preferences)
        let web = WebChatWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        web.underPageBackgroundColor = .clear
        web.allowsMagnification = false
        web.allowsBackForwardNavigationGestures = false
        web.navigationDelegate = c
        web.uiDelegate = c
        web.onAppearanceChange = { [weak c] in c?.pushTheme(force: true) }
        web.dropChat = ctx.chat
        c.web = web
        controller.coordinator = c
        let url = WebChatPage.fileURL()
        web.loadFileURL(url, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        return web
    }

    func updateNSView(_ web: WebChatWebView, context: Context) {
        let c = context.coordinator
        controller.coordinator = c
        c.controller = controller
        if web.dropChat !== ctx.chat { web.dropChat = ctx.chat }
        c.update(ctx: ctx, entries: entries, highlight: highlight, zoom: zoom, brand: brand)
        c.setInsets(top: controller.insets.top, bottom: controller.insets.bottom)
    }

    static func dismantleNSView(_ web: WebChatWebView, coordinator: WebChatCoordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "py")
    }
}

/// Breaks the WKUserContentController → handler retain cycle.
private final class WebChatMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WebChatCoordinator?
    init(_ target: WebChatCoordinator) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.receive(message.body) }
    }
}

@MainActor
final class WebChatCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, ChatScrollDriver {
    weak var web: WebChatWebView?
    weak var controller: ChatTableController?
    private var ctx: WebChatContext?
    private var entries: [WebChatEntry] = []
    private var highlight: String?
    private var zoom: CGFloat = 1
    private var brand = true
    private var ready = false
    private var scheduled = false
    private var sent: [String: String] = [:]
    private var sentOrder: [String] = []
    private var sentTab: UUID?
    private var sentHighlight: String?
    private var sentTheme: String?
    private var insetTop: CGFloat = 0
    private var insetBottom: CGFloat = 0
    private var sentInsets: (CGFloat, CGFloat) = (0, 0)
    private var insetsScheduled = false
    private var lastInsetsSend = Date.distantPast

    func update(ctx: WebChatContext, entries: [WebChatEntry], highlight: String?, zoom: CGFloat, brand: Bool) {
        self.ctx = ctx
        self.entries = entries
        self.highlight = highlight
        self.zoom = zoom
        self.brand = brand
        // Coalesce bursts (streaming tokens) into one bridge call per runloop turn.
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.flush()
        }
    }

    func pushTheme(force: Bool = false) {
        guard ready, let web else { return }
        let css = WebChatTheme.css(appearance: web.effectiveAppearance, zoom: zoom)
        guard force || css != sentTheme else { return }
        sentTheme = css
        web.evaluateJavaScript("py.theme(\(Self.jsString(css)), \(Motion.reduced))", completionHandler: nil)
    }

    /// Only sent when the values change (the chrome resized), never per scroll frame. While the
    /// composer animates its height, sends are throttled to one per 0.1 s plus a trailing one.
    func setInsets(top: CGFloat, bottom: CGFloat) {
        insetTop = top.rounded()
        insetBottom = bottom.rounded()
        guard sentInsets != (insetTop, insetBottom), !insetsScheduled else { return }
        let wait = 0.1 - Date().timeIntervalSince(lastInsetsSend)
        guard wait > 0 else { return pushInsets() }
        insetsScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.insetsScheduled = false
            self?.pushInsets()
        }
    }

    private func pushInsets() {
        guard ready, let web, sentInsets != (insetTop, insetBottom) else { return }
        sentInsets = (insetTop, insetBottom)
        lastInsetsSend = Date()
        web.evaluateJavaScript("py.insets(\(Int(insetTop)), \(Int(insetBottom)))", completionHandler: nil)
    }

    private func flush() {
        guard ready, let web, let ctx else { return }
        pushTheme()
        pushInsets()
        let reset = sentTab != ctx.tab.id
        if reset {
            sent.removeAll()
            sentOrder.removeAll()
            sentTab = ctx.tab.id
            sentHighlight = nil
        }
        let order = entries.map(\.id)
        let changed = entries.filter { sent[$0.id] != $0.json }
        if reset || !changed.isEmpty || order != sentOrder {
            var js = "py.apply({\"reset\":\(reset),"
            js += "\"order\":" + (reset || order != sentOrder ? Self.jsonArray(order) : "null") + ","
            js += "\"upsert\":[" + changed.map(\.json).joined(separator: ",") + "]})"
            for e in changed { sent[e.id] = e.json }
            sentOrder = order
            web.evaluateJavaScript(js, completionHandler: nil)
        }
        if highlight != sentHighlight {
            sentHighlight = highlight
            web.evaluateJavaScript("py.highlight(\(highlight.map(Self.jsString) ?? "null"))", completionHandler: nil)
        }
    }

    func receive(_ body: Any) {
        guard let dict = body as? [String: Any], let action = dict["action"] as? String else { return }
        let payload = dict["payload"] as? [String: Any] ?? [:]
        if action == "core.scrollState" {
            let atBottom = payload["atBottom"] as? Bool ?? true
            if controller?.atBottom != atBottom { controller?.atBottom = atBottom }
            return
        }
        guard let ctx else { return }
        WebChatActions.dispatch(action, payload: payload, ctx: ctx)
    }

    // ChatScrollDriver (search bar, jump to latest)
    func scroll(to id: String) {
        web?.evaluateJavaScript("py.scrollToEntry(\(Self.jsString(id)))", completionHandler: nil)
    }

    func scrollToBottomAnimated() {
        web?.evaluateJavaScript("py.scrollToBottom(true)", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        sentTheme = nil
        sentTab = nil
        sentInsets = (0, 0)
        flush()
        // Dev: scripted interaction checks (see ChatFixture).
        if let path = ProcessInfo.processInfo.environment["PULLYARD_WEBCHAT_EVAL"], let script = try? String(contentsOfFile: path, encoding: .utf8) {
            let delay = Double(ProcessInfo.processInfo.environment["PULLYARD_WEBCHAT_EVAL_DELAY"] ?? "") ?? 6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak webView] in
                webView?.evaluateJavaScript(script) { _, error in
                    if let error { ChatFixture.log("EVAL error: \(error)") }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let url = action.request.url {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        webView.loadFileURL(WebChatPage.fileURL(), allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { NSWorkspace.shared.open(url) }
        return nil
    }

    static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
        let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    static func jsonArray(_ items: [String]) -> String {
        (try? JSONSerialization.data(withJSONObject: items)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}

/// Lets the search bar and the "jump to latest" button drive either chat implementation.
@MainActor
protocol ChatScrollDriver: AnyObject {
    func scroll(to id: String)
    func scrollToBottomAnimated()
    func setInsets(top: CGFloat, bottom: CGFloat)
}

extension ChatScrollDriver {
    /// Only the web transcript draws under floating glass chrome.
    func setInsets(top: CGFloat, bottom: CGFloat) {}
}

/// Toggles WebKit's internal feature flags (the ones Safari's Develop › Feature Flags menu shows)
/// through WKPreferences SPI. Does nothing if the SPI isn't there.
enum WebKitFeatures {
    static func set(_ key: String, _ enabled: Bool, in prefs: WKPreferences) {
        let listSel = NSSelectorFromString("_features")
        let setSel = NSSelectorFromString("_setEnabled:forFeature:")
        let cls: AnyObject = WKPreferences.self
        guard cls.responds(to: listSel), prefs.responds(to: setSel),
              let features = cls.perform(listSel)?.takeUnretainedValue() as? [NSObject],
              let feature = features.first(where: { ($0.value(forKey: "key") as? String) == key }),
              let method = class_getInstanceMethod(WKPreferences.self, setSel) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(prefs, setSel, enabled, feature)
    }
}

// MARK: - Page

protocol WebChatModule {
    static var css: String { get }
    static var js: String { get }
}

enum WebChatPage {
    static let modules: [any WebChatModule.Type] = [WebChatCoreModule.self, WebChatText.self, WebChatUser.self, WebChatTools.self, WebChatCards.self]

    static var html: String {
        let css = modules.map { $0.css }.joined(separator: "\n")
        let js = modules.map { "(function(){\n" + $0.js + "\n})();" }.joined(separator: "\n")
        return """
        <!doctype html>
        <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
        <style id="theme"></style>
        <style>\(css)</style>
        </head><body><div id="log"></div>
        <script>\(js)</script>
        </body></html>
        """
    }

    /// The page is written to disk and loaded with read access to `/`, so `file://` images and
    /// videos in tool results and attachments load natively (with range requests for video).
    static func fileURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pullyard-webchat.html")
        try? html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

enum WebChatCoreModule: WebChatModule {
    static let css = #"""
    :root { --py-ease: cubic-bezier(.22,1,.36,1); --py-dur-micro: .12s; --py-dur-fast: .18s; --py-dur-base: .24s; --py-dur-slow: .36s; --py-dur-arrive: 1.2s; }
    html, body { margin: 0; padding: 0; background: transparent; }
    /* --py-inset-*: space under floating glass chrome (top panel, composer); 0 without glass. */
    html { scroll-padding-top: var(--py-inset-top, 0px); scroll-padding-bottom: var(--py-inset-bottom, 0px); }
    body {
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
      font-size: var(--fs-body); line-height: 1.45; color: var(--sy-text);
      -webkit-font-smoothing: antialiased; -webkit-user-select: text; cursor: default;
      --mono: ui-monospace, "SF Mono", Menlo, monospace;
    }
    ::selection { background: color-mix(in srgb, var(--sy-accent) 30%, transparent); }
    #log { max-width: 920px; margin: 0 auto; box-sizing: border-box;
      padding: calc(20px + var(--py-inset-top, 0px)) 28px calc(20px + var(--py-inset-bottom, 0px)); }
    /* Floating glass chrome (insets set): the mockup's .col (max-width 800, padding 0 30) and
       no page scrollbar (a permanent legacy one would sit on the content layer). */
    html.floating #log { max-width: 800px; padding-left: 30px; padding-right: 30px; }
    html.floating { scrollbar-width: none; }
    html.floating::-webkit-scrollbar, html.floating body::-webkit-scrollbar { width: 0; height: 0; background: transparent; }
    .e { position: relative; margin-bottom: 14px; }
    .e.start { margin-top: 28px; }
    .e:first-child { margin-top: 0; }
    .e > .hl { position: absolute; inset: -8px; border-radius: 10px; background: color-mix(in srgb, var(--sy-accent) 12%, transparent);
      pointer-events: none; opacity: 0; transition: opacity .2s ease-out; }
    .e.highlighted > .hl { opacity: 1; }
    .e.enter { opacity: 0; transform: translateY(8px); }
    .e.entered { transition: opacity .45s var(--py-ease), transform .45s var(--py-ease); }
    .reduced .e.enter { transform: none; }
    .e.leaving { transition: opacity .2s ease-out, transform .25s var(--py-ease), height .25s var(--py-ease),
      margin .25s var(--py-ease); pointer-events: none; }
    .e.leave { opacity: 0; transform: translateY(4px); }
    .sf { display: inline-block; flex: none; vertical-align: -0.15em; background: currentColor;
      -webkit-mask: var(--sf) center / contain no-repeat; mask: var(--sf) center / contain no-repeat; }
    button { font: inherit; color: inherit; }
    a { color: var(--sy-link); text-decoration: none; }
    a:hover { text-decoration: underline; }
    img, video { max-width: 100%; }
    """#

    static let js = #"""
    const log = document.getElementById('log');
    const wrappers = new Map();     // id -> wrapper element
    const states = new Map();       // id -> persistent state object
    const entries = new Map();      // id -> last entry
    let stick = true;
    let initial = true;
    let insetTop = 0, insetBottom = 0;

    const py = window.py = {
      renderers: {},
      hooks: { afterRender: [] },
      reduced: false,
      esc(s) { return String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;'); },
      state(id) { let s = states.get(id); if (!s) { s = {}; states.set(id, s); } return s; },
      send(action, payload) { window.webkit.messageHandlers.py.postMessage({ action, payload: payload || {} }); },
      sf(name, size, weight) {
        const s = size || 12;
        return '<span class="sf" aria-hidden="true" style="--sf:url(pyres://sf/' + encodeURIComponent(name) + '?w=' + (weight || 'regular') +
          ');width:' + s + 'px;height:' + s + 'px"></span>';
      },
      md(text) { return py.esc(text).replace(/\n/g, '<br>'); },
      theme(css, reduced) {
        document.getElementById('theme').textContent = css;
        py.reduced = !!reduced;
        document.documentElement.classList.toggle('reduced', py.reduced);
      },
      follow() { if (stick) scrollBottom(); },
      // Set once per chrome resize from Swift (never per scroll frame).
      insets(top, bottom) {
        if (top === insetTop && bottom === insetBottom) return;
        // Following the end before the change (pinned, or within reach of it): stay there when
        // a strip above the composer appears and the bottom inset grows.
        const pin = stick || py.atBottom();
        insetTop = top; insetBottom = bottom;
        const root = document.documentElement;
        root.classList.toggle('floating', top > 0 || bottom > 0);
        root.style.setProperty('--py-inset-top', top + 'px');
        root.style.setProperty('--py-inset-bottom', bottom + 'px');
        // Padding doesn't change #log's content box, so the ResizeObserver won't fire.
        if (pin) { stick = true; scrollBottom(); requestAnimationFrame(() => { if (stick) scrollBottom(); }); }
      },
      atBottom() { return window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 60; },
      entry(id) { return entries.get(id); },
      wrapper(id) { return wrappers.get(id); },

      apply(p) {
        const follow = p.reset || stick;
        if (p.reset) {
          log.textContent = ''; wrappers.clear(); entries.clear(); initial = true;
        }
        const fresh = [];
        for (const it of p.upsert) {
          let w = wrappers.get(it.id);
          if (!w) {
            w = document.createElement('div');
            w.className = 'e';
            w.dataset.id = it.id;
            const hl = document.createElement('div'); hl.className = 'hl';
            const c = document.createElement('div'); c.className = 'c';
            w.append(hl, c);
            wrappers.set(it.id, w);
            if (!initial) fresh.push(w);
          }
          entries.set(it.id, it);
          w.dataset.kind = it.kind;
          w.classList.toggle('start', !!it.start);
          const r = py.renderers[it.kind];
          const c = w.lastChild;
          try {
            if (r) r(c, it.data || {}, it);
            else c.textContent = it.kind;
          } catch (err) {
            c.textContent = 'Render error (' + it.kind + '): ' + err;
          }
          for (const h of py.hooks.afterRender) { try { h(w, it); } catch (e) {} }
        }
        if (p.order) {
          const keep = new Set(p.order);
          for (const [id, w] of wrappers) if (!keep.has(id)) { leave(w); wrappers.delete(id); entries.delete(id); }
          let prev = null;
          for (const id of p.order) {
            const w = wrappers.get(id);
            if (!w) continue;
            const want = prev ? prev.nextSibling : log.firstChild;
            if (want !== w) log.insertBefore(w, want);
            prev = w;
          }
        }
        for (const w of fresh) {
          w.classList.add('enter');
          requestAnimationFrame(() => requestAnimationFrame(() => {
            w.classList.add('entered'); w.classList.remove('enter');
            setTimeout(() => w.classList.remove('entered'), 500);
          }));
        }
        initial = false;
        if (follow) { stick = true; scrollBottom(); }
      },

      highlight(id) {
        for (const w of log.querySelectorAll('.e.highlighted')) w.classList.remove('highlighted');
        if (!id) return;
        const w = wrappers.get(id) || findOwner(id);
        if (w) w.classList.add('highlighted');
      },

      scrollToEntry(id) {
        const target = document.querySelector('[data-sid="' + CSS.escape(id) + '"]') || wrappers.get(id) || findOwner(id);
        if (!target) return;
        stick = false;
        const r = target.getBoundingClientRect();
        // Centre in the band left visible between the floating top panel and the composer.
        const mid = insetTop + Math.max(0, window.innerHeight - insetTop - insetBottom) / 2;
        window.scrollTo({ top: window.scrollY + r.top + r.height / 2 - mid, behavior: py.reduced ? 'auto' : 'smooth' });
      },

      scrollToBottom(animated) {
        stick = true;
        window.scrollTo({ top: document.documentElement.scrollHeight, behavior: animated && !py.reduced ? 'smooth' : 'auto' });
      },
    };

    // Removal: footer entries (ids starting with '#': working indicator, banners, cards) fade and
    // collapse like their SwiftUI removal transitions; transcript rows go at once.
    function leave(w) {
      if (py.reduced || !w.dataset.id.startsWith('#') || !w.isConnected) { w.remove(); return; }
      const h = w.offsetHeight;
      w.style.height = h + 'px';
      w.style.overflow = 'hidden';
      w.classList.add('leaving');
      void w.offsetHeight;
      w.classList.add('leave');
      w.style.height = '0px';
      w.style.marginBottom = '0px';
      w.style.marginTop = '0px';
      setTimeout(() => w.remove(), 280);
    }

    function findOwner(id) {
      const el = document.querySelector('[data-sid="' + CSS.escape(id) + '"]');
      return el ? el.closest('.e') : null;
    }

    function scrollBottom() { window.scrollTo(0, document.documentElement.scrollHeight); }

    // Follow the bottom while pinned: content that grows (streaming, expanding, images loading)
    // keeps the latest line in view; once the user scrolls up, stay put.
    new ResizeObserver(() => { if (stick) scrollBottom(); }).observe(log);
    // The viewport shrinking (window resize) doesn't resize #log either.
    window.addEventListener('resize', () => { if (stick) scrollBottom(); }, { passive: true });

    let lastY = window.scrollY, reported = true;
    window.addEventListener('scroll', () => {
      const y = window.scrollY;
      const bottom = py.atBottom();
      if (y < lastY - 2 && !bottom) stick = false;
      if (bottom) stick = true;
      lastY = y;
      if (bottom !== reported) { reported = bottom; py.send('core.scrollState', { atBottom: bottom }); }
    }, { passive: true });

    document.addEventListener('click', e => {
      const a = e.target.closest('a[href]');
      if (!a) return;
      e.preventDefault();
      py.send('core.link', { url: a.href });
    });
    """#
}
