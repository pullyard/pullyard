import AVFoundation
import PhotosUI
import SwiftUI

struct MacLinkSection: View {
    @ObservedObject private var link = LinkClient.shared
    @EnvironmentObject private var router: AppRouter
    @State private var manualHost = ""
    @State private var confirmUnpair = false
    @AppStorage(AgentActivities.enabledKey) private var liveActivity = true
    @AppStorage(AgentNotifier.enabledKey) private var agentNotify = true

    var body: some View {
        Section {
            if let mac = link.mac {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(MobileTheme.accent).frame(width: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mac.name).mobileFont(size: 16, weight: .semibold)
                        Text(statusText).mobileFont(size: 12).foregroundStyle(statusColor)
                    }
                    Spacer()
                    if case .connecting = link.status { PullYardLoader(size: 26) }
                }
                if mac.iroh == nil {
                    Text("Pair again with the latest PullYard on your Mac to connect from anywhere, not only on the same Wi‑Fi.")
                        .mobileFont(size: 12).foregroundStyle(MobileTheme.muted)
                }
                if !link.isConnected {
                    Button { link.connectIfNeeded() } label: { Label("Connect", systemImage: "bolt.horizontal.circle") }
                }
                Toggle(isOn: $liveActivity) { Label("Live Activity for agents", systemImage: "platter.filled.top.iphone") }
                    .onChange(of: liveActivity) { _, on in if !on { AgentActivities.endAll() } }
                Toggle(isOn: $agentNotify) { Label("Notify when an agent needs you", systemImage: "bell.badge") }
                    .onChange(of: agentNotify) { _, on in if on { AgentNotifier.prepare() } }
                HStack {
                    TextField("Address for VPN / Tailscale (host:port)", text: $manualHost)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { link.setManualHost(manualHost) }
                    if manualHost != (mac.manualHost ?? "") {
                        Button("Save") { link.setManualHost(manualHost) }
                    }
                }
                .onAppear { manualHost = mac.manualHost ?? "" }
                Button(role: .destructive) { confirmUnpair = true } label: { Label("Unpair Mac", systemImage: "xmark.circle") }
            } else {
                Button { router.showScanner = true } label: { Label("Pair with PullYard on Mac", systemImage: "qrcode.viewfinder") }
            }
        } header: {
            Text("Mac")
        } footer: {
            Text("On the Mac open PullYard → Settings → iPhone → Show pairing code. Your iPhone can then start agent fixes on the Mac and follow the chat. The connection is end-to-end encrypted.")
        }
        .pyRow()
        .confirmationDialog("Unpair this Mac?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { link.unpair() }
            Button("Cancel", role: .cancel) {}
        }
    }


    private var statusText: String {
        switch link.status {
        case .connected: return link.viaInternet ? L("Connected over the internet") : L("Connected on this network")
        case .connecting: return L("Connecting…")
        case .offline: return L("Not connected")
        case let .failed(reason): return reason
        case .unpaired: return ""
        }
    }

    private var statusColor: Color {
        switch link.status {
        case .connected: MobileTheme.green
        case .failed: MobileTheme.amberInk
        default: MobileTheme.muted
        }
    }
}

extension Notification.Name {
    static let pullyardPairing = Notification.Name("PullYardPairing")
}

struct PairingScanner: View {
    let pair: (PYLinkPairing) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var model: AppModel
    @State private var pasted = ""
    @State private var phase: Phase = .scanning
    @State private var cameraReady = false
    @State private var cameraDenied = false
    @State private var scanToken = 0

    enum Phase: Equatable {
        case scanning
        case pairing(String)
        case paired(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                ZStack {
                    QRScannerView(token: scanToken, onReady: { withAnimation(.easeOut(duration: 0.3)) { cameraReady = true } }, onDenied: { cameraDenied = true }, found: handle)
                        .opacity(cameraReady && phase == .scanning ? 1 : 0.35)
                    if phase == .scanning {
                        Viewfinder().padding(48)
                        if !cameraReady {
                            VStack(spacing: 10) {
                                if cameraDenied {
                                    Image(systemName: "camera.fill").font(.system(size: 28)).foregroundStyle(.white.opacity(0.8))
                                    Text("PullYard can't use the camera. Allow it in Settings, or paste the pairing link below.")
                                        .mobileFont(size: 14).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center)
                                    Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                                        .mobileFont(size: 14, weight: .semibold)
                                } else {
                                    PullYardLoader(size: 40, style: .monochrome(.white))
                                    Text("Starting the camera…").mobileFont(size: 14).foregroundStyle(.white.opacity(0.8))
                                }
                            }
                            .padding(24)
                            .transition(.opacity)
                        }
                    } else {
                        statusCard.transition(.scale(scale: 0.92).combined(with: .opacity))
                    }
                }
                .frame(height: 340)
                .background(Color(hex: 0x0C1220))
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(borderColor, lineWidth: 2))
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: phase)
                if phase == .scanning {
                    Text("Point the camera at the code in PullYard on your Mac (Settings → iPhone).")
                        .mobileFont(size: 14).foregroundStyle(MobileTheme.muted).multilineTextAlignment(.center)
                    HStack {
                        TextField("…or paste the pairing link", text: $pasted).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Pair") { handle(pasted) }.disabled(pasted.isEmpty)
                    }
                    .padding(12)
                    .background(MobileTheme.card, in: Capsule())
                } else {
                    actions
                }
                Spacer()
            }
            .padding(18)
            .background(BrandBackdrop())
            .navigationTitle("Pair with Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .paired = phase {} else { Button("Cancel") { dismiss() } }
                }
            }
            .interactiveDismissDisabled(phase.isBusy)
        }
    }

    private var borderColor: Color {
        switch phase {
        case .paired: MobileTheme.green
        case .failed: MobileTheme.red
        default: MobileTheme.accent
        }
    }

    @ViewBuilder private var statusCard: some View {
        VStack(spacing: 14) {
            switch phase {
            case let .pairing(name):
                PullYardLoader(size: 64, style: .monochrome(.white))
                Text(String(format: L("Pairing with %@…"), name)).mobileFont(size: 17, weight: .semibold).foregroundStyle(.white)
            case let .paired(name):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(MobileTheme.green)
                    .symbolEffect(.bounce, value: name)
                Text(String(format: L("Paired with %@"), name)).mobileFont(size: 19, weight: .semibold, design: .serif).foregroundStyle(.white)
                Text("Your iPhone can now start agent fixes and follow them live.").mobileFont(size: 13).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 48)).foregroundStyle(MobileTheme.amber)
                Text(message).mobileFont(size: 14).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center)
            case .scanning:
                EmptyView()
            }
        }
        .padding(24)
    }

    @ViewBuilder private var actions: some View {
        switch phase {
        case .paired:
            VStack(spacing: 10) {
                Button {
                    router.showScanner = false
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        router.showSettings = false
                        model.selectedTab = .agents
                    }
                } label: {
                    Label("Open Agents", systemImage: "wand.and.stars")
                        .mobileFont(size: 16, weight: .semibold).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52).contentShape(Capsule())
                        .pyGlass(in: Capsule(), tint: MobileTheme.coral, interactive: true, fallback: MobileTheme.coral)
                }
                .buttonStyle(.pyPlain)
                Button("Done") { dismiss() }.mobileFont(size: 15, weight: .semibold)
            }
        case .failed:
            Button {
                pasted = ""
                withAnimation { phase = .scanning }
                scanToken += 1
            } label: {
                Label("Scan again", systemImage: "qrcode.viewfinder")
                    .mobileFont(size: 16, weight: .semibold).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52).contentShape(Capsule())
                    .pyGlass(in: Capsule(), tint: MobileTheme.accentFill, interactive: true, fallback: MobileTheme.accentFill)
            }
            .buttonStyle(.pyPlain)
        default:
            EmptyView()
        }
    }

    private func handle(_ code: String) {
        guard phase == .scanning || phase.isFailure else { return }
        guard let pairing = PYLinkPairing.parse(code) else {
            withAnimation { phase = .failed(L("That isn't a PullYard pairing code.")) }
            return
        }
        withAnimation { phase = .pairing(pairing.name) }
        Task {
            let started = Date()
            do {
                try await pair(pairing)
                let wait = max(0, 0.6 - Date().timeIntervalSince(started))
                try? await Task.sleep(for: .seconds(wait))
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                withAnimation { phase = .paired(pairing.name) }
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                withAnimation { phase = .failed(error.localizedDescription) }
            }
        }
    }
}

private extension PairingScanner.Phase {
    var isBusy: Bool { if case .pairing = self { return true }; return false }
    var isFailure: Bool { if case .failed = self { return true }; return false }
}

private struct Viewfinder: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let corner: CGFloat = 28
            ZStack {
                ForEach(0..<4, id: \.self) { index in
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: corner))
                        path.addLine(to: CGPoint(x: 0, y: 8))
                        path.addQuadCurve(to: CGPoint(x: 8, y: 0), control: .zero)
                        path.addLine(to: CGPoint(x: corner, y: 0))
                    }
                    .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .frame(width: corner, height: corner)
                    .rotationEffect(.degrees(Double(index) * 90))
                    .offset(x: (index == 1 || index == 2 ? 1 : -1) * (side / 2 - corner / 2), y: (index >= 2 ? 1 : -1) * (side / 2 - corner / 2))
                }
            }
            .frame(width: side, height: side)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
            .phaseAnimator(reduceMotion ? [1.0] : [1.0, 0.94]) { content, scale in
                content.scaleEffect(scale)
            } animation: { _ in .easeInOut(duration: 1.1) }
        }
        .allowsHitTesting(false)
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let token: Int
    let onReady: () -> Void
    let onDenied: () -> Void
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.found = found
        controller.onReady = onReady
        controller.onDenied = onDenied
        controller.token = token
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.found = found
        if controller.token != token {
            controller.token = token
            controller.resume()
        }
    }

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: ((String) -> Void)?
        var onReady: (() -> Void)?
        var onDenied: (() -> Void)?
        var token = 0
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "pullyard.scanner")
        private let preview = AVCaptureVideoPreviewLayer()
        private var delivered = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                configure()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    DispatchQueue.main.async { granted ? self.configure() : self.onDenied?() }
                }
            default:
                onDenied?()
            }
        }

        private func configure() {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                self.session.beginConfiguration()
                guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    return
                }
                self.session.addInput(input)
                let output = AVCaptureMetadataOutput()
                guard self.session.canAddOutput(output) else {
                    self.session.commitConfiguration()
                    return
                }
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]
                self.session.commitConfiguration()
                self.session.startRunning()
                DispatchQueue.main.async {
                    self.preview.session = self.session
                    self.onReady?()
                }
            }
        }

        func resume() {
            delivered = false
            sessionQueue.async { [weak self] in
                guard let self, !self.session.isRunning, !self.session.inputs.isEmpty else { return }
                self.session.startRunning()
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            sessionQueue.async { [session] in session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !delivered, let value = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, value.hasPrefix("pullyard://pair") else { return }
            delivered = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            sessionQueue.async { [session] in session.stopRunning() }
            found?(value)
        }
    }
}

struct FixWithAgentMenu: View {
    let key: PRKey
    let hasComments: Bool
    let hasConflicts: Bool
    @ObservedObject private var link = LinkClient.shared
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var feedback: FeedbackCenter
    @State private var starting = false
    @State private var customTask = false
    @State private var customText = ""
    @State private var review: PromptReview?
    @State private var launching = false

    var body: some View {
        Menu {
            if hasComments { Button { start("comments") } label: { Label("Fix review comments", systemImage: "text.bubble") } }
            if hasConflicts { Button { start("conflicts") } label: { Label("Resolve conflicts", systemImage: "arrow.triangle.merge") } }
            Button { customTask = true } label: { Label("Custom task…", systemImage: "pencil") }
            let existing = link.sessions.filter { $0.repo?.caseInsensitiveCompare(key.repo) == .orderedSame && $0.number == key.number }
            if !existing.isEmpty {
                Section("On \(link.macName)") {
                    ForEach(existing) { session in
                        Button { router.open(.agent(session.id), in: model.selectedTab) } label: { Label(session.title, systemImage: "bubble.left.and.text.bubble.right") }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                if starting || launching { PullYardLoader(size: 26, style: .monochrome(.white)) } else { Image(systemName: "wand.and.stars") }
                Text(launching ? "Starting on \(link.macName)…" : starting ? "Preparing on \(link.macName)…" : "Fix with agent")
            }
            .mobileFont(size: 15, weight: .semibold)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Capsule())
            .pyGlass(in: Capsule(), tint: MobileTheme.coral, interactive: true, fallback: MobileTheme.coral)
        }
        .disabled(starting || launching)
        .sheet(item: $review) { item in
            PromptReviewSheet(review: item) { prompt, choice in
                launch(item, prompt: prompt, choice: choice)
            }
            .pySheetStyle()
        }
        .alert("Task for the agent", isPresented: $customTask) {
            TextField("What should the agent do?", text: $customText)
            Button("Start") { start("custom", text: customText) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func start(_ kind: String, text: String? = nil) {
        guard link.mac != nil else { router.showScanner = true; return }
        starting = true
        Task {
            defer { starting = false }
            do {
                let preview = try await link.previewFix(repo: key.repo, number: key.number, kind: kind, text: text)
                review = PromptReview(kind: kind, text: text, name: preview.name, prompt: preview.prompt)
            } catch {
                feedback.error(error, key: "agent-start")
            }
        }
    }

    private func launch(_ item: PromptReview, prompt: String, choice: AgentLaunchChoice) {
        review = nil
        launching = true
        Task {
            defer { launching = false }
            do {
                let edited = prompt == item.prompt ? nil : prompt
                let session = try await link.startFix(repo: key.repo, number: key.number, kind: item.kind, text: item.text, prompt: edited, account: choice.account, environment: choice.environment)
                router.open(.agent(session), in: model.selectedTab)
            } catch {
                feedback.error(error, key: "agent-start")
            }
        }
    }
}

struct PromptReview: Identifiable {
    let id = UUID()
    let kind: String
    let text: String?
    let name: String
    let prompt: String
}

private struct PromptReviewSheet: View {
    let review: PromptReview
    let start: (String, AgentLaunchChoice) -> Void
    @State private var prompt: String
    @State private var editing = false
    @State private var choice = AgentLaunchChoice()
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var link = LinkClient.shared
    @AppStorage("agents.accountFilter") private var accountFilter = ""

    init(review: PromptReview, start: @escaping (String, AgentLaunchChoice) -> Void) {
        self.review = review
        self.start = start
        _prompt = State(initialValue: review.prompt)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(review.name).mobileFont(size: 17, weight: .semibold, design: .serif).foregroundStyle(MobileTheme.ink).lineLimit(2)
                    Text(String(format: L("This is what the agent on %@ receives. You can change it before starting."), link.macName))
                        .mobileFont(size: 13).foregroundStyle(MobileTheme.muted)
                }
                Group {
                    if editing {
                        TextEditor(text: $prompt)
                            .font(.system(size: 13, design: .monospaced))
                            .scrollContentBackground(.hidden)
                    } else {
                        ScrollView {
                            Text(prompt)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(MobileTheme.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(12)
                .frame(maxHeight: .infinity)
                .background(MobileTheme.sunken, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(editing ? MobileTheme.accent.opacity(0.5) : MobileTheme.line))
                if let options = link.options, options.accounts.count > 1 || !options.environments.isEmpty {
                    AgentLaunchPickers(options: options, choice: $choice)
                }
                Button {
                    start(prompt, choice)
                } label: {
                    Label("Start on \(link.macName)", systemImage: "wand.and.stars")
                        .mobileFont(size: 16, weight: .semibold)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .contentShape(Capsule())
                        .pyGlass(in: Capsule(), tint: MobileTheme.coral, interactive: true, fallback: MobileTheme.coral)
                }
                .buttonStyle(.pyPlain)
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
            .background(BrandBackdrop())
            .navigationTitle("Prompt")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                if link.options == nil { await link.loadOptions() }
                let accounts = link.options?.accounts ?? []
                choice.account = accounts.contains { $0.id == accountFilter } ? accountFilter : link.options?.active
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button(editing ? "Done" : "Edit") { withAnimation(.snappy) { editing.toggle() } }
                        .fontWeight(.semibold)
                }
                if prompt != review.prompt {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Reset to original") { withAnimation(.snappy) { prompt = review.prompt } }
                    }
                }
            }
        }
    }
}

struct AgentSessionsView: View {
    @ObservedObject private var link = LinkClient.shared
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var feedback: FeedbackCenter
    @State private var loading = false
    @State private var resuming: String?
    @State private var query = ""
    @State private var reordering = false
    @State private var closing: PYLinkSession?
    @State private var renaming: PYLinkSession?
    @State private var renameText = ""
    @State private var creating = false
    @AppStorage("agents.accountFilter") private var accountFilter = ""
    @AppStorage("agents.collapsedProjects") private var collapsedRaw = ""
    @AppStorage("agents.projectOrder") private var orderRaw = ""

    private struct ProjectGroup: Identifiable {
        let id: String
        var open: [PYLinkSession] = []
        var closed: [PYLinkSession] = []
        var latest = Date.distantPast

        var name: String { (id as NSString).lastPathComponent }
        var count: Int { open.count + closed.count }
        var working: Bool { open.contains { $0.state == "working" || $0.state == "waiting" } }
    }

    private var accounts: [PYLinkAccount] { link.options?.accounts ?? [] }
    private var multiAccount: Bool { accounts.count > 1 }
    private var accountScope: String? { multiAccount && accounts.contains { $0.id == accountFilter } ? accountFilter : nil }

    private var pinned: [PYLinkSession] {
        let open = link.sessions.filter { link.isPinned($0) && matches($0) }
        let openKeys = Set(open.compactMap(\.sessionID))
        let closed = link.history.filter { $0.state == "closed" && link.isPinned($0) && matches($0) && !openKeys.contains($0.id) }
        let order = link.prefs.pinned
        return (open + closed).sorted { (order.firstIndex(of: $0.sessionID ?? $0.id) ?? .max) < (order.firstIndex(of: $1.sessionID ?? $1.id) ?? .max) }
    }

    private var active: [PYLinkSession] {
        let rank = ["waiting": 0, "working": 1, "active": 2]
        return link.sessions
            .filter { rank[$0.state] != nil && matches($0) && !link.isPinned($0) }
            .sorted { (rank[$0.state] ?? 3) < (rank[$1.state] ?? 3) }
    }

    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }
    private var order: [String] { orderRaw.split(separator: "\n").map(String.init) }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func groups(filtered: Bool = true) -> [ProjectGroup] {
        var map: [String: ProjectGroup] = [:]
        let activeIDs = Set(active.map(\.id))
        for session in link.sessions where (!filtered || matches(session)) && !(filtered && (activeIDs.contains(session.id) || link.isPinned(session))) {
            let root = Self.projectRoot(session.folder)
            map[root, default: ProjectGroup(id: root)].open.append(session)
            map[root]?.latest = .distantFuture
        }
        for session in link.history where session.state == "closed" && (!filtered || matches(session)) && !(filtered && link.isPinned(session)) {
            let root = Self.projectRoot(session.folder)
            map[root, default: ProjectGroup(id: root)].closed.append(session)
            if let updated = session.updated, updated > (map[root]?.latest ?? .distantPast) { map[root]?.latest = updated }
        }
        let order = order
        return map.values.sorted { a, b in
            switch (order.firstIndex(of: a.id), order.firstIndex(of: b.id)) {
            case let (x?, y?): return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.latest == b.latest ? a.name < b.name : a.latest > b.latest
            }
        }
    }

    static func projectRoot(_ folder: String) -> String {
        if let range = folder.range(of: "/.claude/worktrees/") { return String(folder[..<range.lowerBound]) }
        let parent = (folder as NSString).deletingLastPathComponent
        if parent.hasSuffix("-worktrees") { return String(parent.dropLast("-worktrees".count)) }
        return folder
    }

    private func toggle(_ project: String) {
        var set = collapsed
        if set.contains(project) { set.remove(project) } else { set.insert(project) }
        withAnimation(.snappy) { collapsedRaw = set.sorted().joined(separator: "\n") }
    }

    private func matches(_ session: PYLinkSession) -> Bool {
        if let scope = accountScope, (session.account ?? "default") != scope { return false }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        let number = q.hasPrefix("#") ? String(q.dropFirst()) : q
        return link.title(session).localizedCaseInsensitiveContains(q)
            || session.folder.localizedCaseInsensitiveContains(q)
            || (session.repo ?? "").localizedCaseInsensitiveContains(q)
            || session.number.map { String($0) == number } == true
    }

    var body: some View {
        List {
            if link.sessions.isEmpty, link.history.isEmpty, link.status == .connecting || loading {
                VStack(spacing: 12) {
                    PullYardLoader(size: 34)
                    Text("Connecting to \(link.macName)…").mobileFont(size: 14).foregroundStyle(MobileTheme.muted)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 50)
                .listRowBackground(Color.clear)
            } else if link.sessions.isEmpty, link.history.isEmpty {
                PYEmptyState(title: link.isConnected ? "No agent sessions" : "Not connected", message: link.isConnected ? "Start one with Fix with agent on a pull request." : "Open PullYard on your Mac and turn on iPhone access in its Settings.")
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
                    .listRowBackground(Color.clear)
            } else {
                if multiAccount {
                    AgentAccountChips(accounts: accounts, selection: $accountFilter)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                }
                if !pinned.isEmpty {
                    Section {
                        ForEach(pinned) { session in
                            if session.state == "closed" {
                                closedRow(session)
                            } else {
                                NavigationLink(value: Route.agent(session.id)) { row(session, showProject: true) }
                                    .pyRow()
                                    .modifier(actions(session))
                            }
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(MobileTheme.accent)
                            Text("Pinned").mobileFont(size: 14, weight: .semibold).foregroundStyle(MobileTheme.ink)
                        }
                        .padding(.vertical, 6)
                        .textCase(nil)
                    }
                }
                if !active.isEmpty {
                    Section {
                        ForEach(active) { session in
                            NavigationLink(value: Route.agent(session.id)) { row(session, showProject: true) }
                                .pyRow()
                                .modifier(actions(session))
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Circle().fill(MobileTheme.green).frame(width: 7, height: 7)
                            Text("Active").mobileFont(size: 14, weight: .semibold).foregroundStyle(MobileTheme.ink)
                            Text("\(active.count)")
                                .mobileFont(size: 11, weight: .semibold).monospacedDigit()
                                .foregroundStyle(MobileTheme.muted)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(MobileTheme.ink.opacity(0.07), in: Capsule())
                        }
                        .padding(.vertical, 6)
                        .textCase(nil)
                    }
                }
                ForEach(groups()) { group in
                    let isCollapsed = !searching && collapsed.contains(group.id)
                    Section {
                        if !isCollapsed {
                            ForEach(group.open) { session in
                                NavigationLink(value: Route.agent(session.id)) { row(session) }
                                    .pyRow()
                                    .modifier(actions(session))
                            }
                            ForEach(group.closed) { session in
                                closedRow(session)
                            }
                        }
                    } header: {
                        projectHeader(group, collapsed: isCollapsed)
                    }
                    .listSectionSpacing(isCollapsed ? 2 : 14)
                }
                if loading, link.history.isEmpty, !link.sessions.isEmpty {
                    HStack { Spacer(); PullYardLoader(size: 26); Spacer() }.listRowBackground(Color.clear)
                }
            }
        }
        .pyListStyle()
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search sessions, projects or #PR")
        .refreshable { await load() }
        .navigationTitle("Agents")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { creating = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New session")
                    .disabled(!link.isConnected)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { reordering = true } label: { Label("Reorder projects", systemImage: "arrow.up.arrow.down") }
                    Button { withAnimation(.snappy) { collapsedRaw = groups(filtered: false).map(\.id).joined(separator: "\n") } } label: { Label("Collapse all", systemImage: "rectangle.compress.vertical") }
                    Button { withAnimation(.snappy) { collapsedRaw = "" } } label: { Label("Expand all", systemImage: "rectangle.expand.vertical") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(link.sessions.isEmpty && link.history.isEmpty)
            }
        }
        .confirmationDialog("Close this session?", isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }), titleVisibility: .visible, presenting: closing) { session in
            Button("Close session", role: .destructive) { close(session) }
            Button("Cancel", role: .cancel) {}
        } message: { session in
            Text(session.state == "working" || session.state == "waiting" ? "The agent is working. Closing stops it and closes the tab on your Mac. You can continue it later from History." : "This closes the tab on your Mac. You can continue it later from History.")
        }
        .alert("Rename session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { session in
            TextField("Name", text: $renameText)
            Button("Rename") { rename(session, to: renameText) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The name is shown in PullYard on the iPhone and the Mac.")
        }
        .sheet(isPresented: $creating) {
            NewAgentSessionSheet(preferredAccount: accountScope) { session in
                router.open(.agent(session), in: model.selectedTab)
            }
            .pySheetStyle()
        }
        .sheet(isPresented: $reordering) {
            ProjectOrderSheet(projects: groups(filtered: false).map { ($0.id, $0.name) }) { ids in
                orderRaw = ids.joined(separator: "\n")
            }
            .pySheetStyle()
        }
        .task { await load() }
    }

    private func projectHeader(_ group: ProjectGroup, collapsed: Bool) -> some View {
        Button { toggle(group.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(MobileTheme.accent)
                Text(group.name).mobileFont(size: 14, weight: .semibold).foregroundStyle(MobileTheme.ink).lineLimit(1)
                Text("\(group.count)")
                    .mobileFont(size: 11, weight: .semibold).monospacedDigit()
                    .foregroundStyle(MobileTheme.muted)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(MobileTheme.ink.opacity(0.07), in: Capsule())
                if group.working { AgentStateDot(state: "working") }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MobileTheme.muted)
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
            }
            .padding(.vertical, collapsed ? 2 : 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pyPlain)
        .textCase(nil)
        .disabled(searching)
        .accessibilityLabel(group.name)
        .accessibilityValue(collapsed ? L("Collapsed") : L("Expanded"))
    }

    private func load() async {
        loading = true
        await link.refreshSessions()
        await link.loadOptions()
        await link.loadHistory()
        loading = false
    }

    private func actions(_ session: PYLinkSession, closable: Bool = true) -> SessionActions {
        SessionActions(session: session, closable: closable, pinned: link.isPinned(session), canPin: link.canPin(session), closing: $closing, pin: { setPinned(session, $0) }, rename: {
            renameText = link.title(session)
            renaming = session
        })
    }

    private func closedRow(_ session: PYLinkSession) -> some View {
        Button { resume(session) } label: {
            HStack {
                row(session)
                Spacer(minLength: 8)
                if resuming == session.id { PullYardLoader(size: 22) } else { Image(systemName: "arrow.uturn.forward.circle").foregroundStyle(MobileTheme.accent) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pyPlain)
        .disabled(resuming != nil)
        .pyRow()
        .modifier(actions(session, closable: false))
    }

    private func setPinned(_ session: PYLinkSession, _ value: Bool) {
        Task {
            do {
                try await link.setPinned(session, value)
            } catch {
                feedback.error(error, key: "agent-pin")
            }
        }
    }

    private func rename(_ session: PYLinkSession, to title: String) {
        renaming = nil
        Task {
            do {
                try await link.rename(session, to: title)
                await link.loadHistory()
            } catch {
                feedback.error(error, key: "agent-rename")
            }
        }
    }

    private func close(_ session: PYLinkSession) {
        closing = nil
        Task {
            do {
                try await link.close(session.id)
                await link.loadHistory()
            } catch {
                feedback.error(error, key: "agent-close")
            }
        }
    }

    private func resume(_ session: PYLinkSession) {
        resuming = session.id
        Task {
            defer { resuming = nil }
            do {
                let tab = try await link.resume(session.id)
                router.open(.agent(tab), in: model.selectedTab)
            } catch {
                feedback.error(error, key: "agent-resume")
            }
        }
    }

    private func row(_ session: PYLinkSession, showProject: Bool = false) -> some View {
        HStack(spacing: 10) {
            AgentStateDot(state: session.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(link.title(session)).mobileFont(size: 15, weight: .semibold).lineLimit(2).foregroundStyle(MobileTheme.ink)
                Text(showProject ? projectSubtitle(session) : subtitle(session)).mobileFont(size: 12).foregroundStyle(MobileTheme.muted).lineLimit(1)
            }
            if multiAccount, accountScope == nil {
                Spacer(minLength: 6)
                AgentAccountBadge(account: link.account(session.account))
            }
        }
    }

    private func projectSubtitle(_ session: PYLinkSession) -> String {
        let project = (Self.projectRoot(session.folder) as NSString).lastPathComponent
        let state: String
        switch session.state {
        case "working": state = L("Working")
        case "waiting": state = L("Needs you")
        default: state = L("Idle")
        }
        if let number = session.number { return "\(project) · #\(number) · \(state)" }
        return "\(project) · \(state)"
    }

    private func subtitle(_ session: PYLinkSession) -> String {
        let place: String
        if let repo = session.repo {
            place = session.number.map { "\(repo) #\($0)" } ?? repo
        } else {
            place = (session.folder as NSString).lastPathComponent
        }
        guard let updated = session.updated else { return place }
        return "\(place) · \(updated.formatted(.relative(presentation: .named)))"
    }
}

private struct RenameAlert: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var text: String
    let submit: () -> Void

    func body(content: Content) -> some View {
        content.alert("Rename session", isPresented: $isPresented) {
            TextField("Name", text: $text)
            Button("Rename", action: submit)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The name is shown in PullYard on the iPhone and the Mac.")
        }
    }
}

private struct SessionActions: ViewModifier {
    let session: PYLinkSession
    let closable: Bool
    let pinned: Bool
    let canPin: Bool
    @Binding var closing: PYLinkSession?
    let pin: (Bool) -> Void
    let rename: () -> Void

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if canPin {
                    Button { pin(!pinned) } label: { Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") }
                        .tint(MobileTheme.accent)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if closable {
                    Button(role: .destructive) { closing = session } label: { Label("Close", systemImage: "xmark") }
                }
            }
            .contextMenu {
                if canPin {
                    Button { pin(!pinned) } label: { Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") }
                }
                Button(action: rename) { Label("Rename…", systemImage: "pencil") }
                if closable {
                    Divider()
                    Button(role: .destructive) { closing = session } label: { Label("Close session", systemImage: "xmark.circle") }
                }
            }
    }
}

private struct ProjectOrderSheet: View {
    @State var items: [(id: String, name: String)]
    let save: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss

    init(projects: [(String, String)], save: @escaping ([String]) -> Void) {
        _items = State(initialValue: projects.map { (id: $0.0, name: $0.1) })
        self.save = save
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(items, id: \.id) { item in
                    Label(item.name, systemImage: "folder.fill")
                        .mobileFont(size: 15, weight: .medium)
                        .foregroundStyle(MobileTheme.ink)
                        .pyRow()
                }
                .onMove { from, to in items.move(fromOffsets: from, toOffset: to) }
            }
            .pyListStyle()
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reorder projects")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        save(items.map(\.id))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

struct AgentChatView: View {
    let session: String
    @ObservedObject private var link = LinkClient.shared
    @State private var draft = ""
    @State private var busySince: Date?
    @State private var atBottom = true
    @State private var unseen = false
    @State private var settled = false
    @State private var followUntil = Date.distantPast
    @State private var viewportHeight: CGFloat = 0
    @State private var scrollRequest = 0
    @State private var userScrolling = false
    @State private var lastCount = 0
    @State private var confirmClose = false
    @State private var editingItem: PYLinkItem?
    @State private var sheets = AgentChatSheets()
    @State private var searching = false
    @State private var searchQuery = ""
    @State private var searchIndex = 0
    @State private var mentions: [AgentFileSuggestion] = []
    @State private var mentionTask: Task<Void, Never>?
    @State private var lastHeight: CGFloat = 0
    @AppStorage("agent.readingSize") private var readingSize = 1
    @State private var showCamera = false
    @StateObject private var dictation = SpeechDictation()
    @State private var dictationBase = ""
    @State private var outgoingID = "local-\(UUID().uuidString)"
    @State private var chatProxy: ScrollViewProxy?
    @State private var sentAt = Date.distantPast
    @Namespace private var flight
    @State private var draftBeforeEdit = ""
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var attachments: [AgentAttachment] = []
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var dropTargeted = false
    @EnvironmentObject private var feedback: FeedbackCenter
    @FocusState private var focused: Bool

    private var chat: AgentChat? { link.chats[session] }
    private var info: PYLinkSession? { link.sessions.first { $0.id == session } }
    private var navigationTitle: String {
        if let info { return link.title(info) }
        return chat?.title ?? L("Agent")
    }
    @State private var renaming = false
    @State private var renameText = ""

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let chat, chat.items.isEmpty, chat.state.pending.isEmpty, !chat.state.busy {
                        AgentChatPlaceholder(received: chat.received, running: chat.state.running, connected: link.isConnected)
                    }
                    if let chat {
                        if chat.hasOlder {
                            olderRow(chat, proxy: proxy).id("older")
                        }
                        let all = chat.older + chat.items
                        let marks = AgentTimeSeparator.marks(all)
                        let current = currentMatch
                        let lastID = all.last?.id
                        ForEach(all) { item in
                            itemView(item, in: chat, mark: marks[item.id], highlighted: current == item.id)
                                .background {
                                    if item.id == lastID {
                                        Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { lastHeight = $0 }
                                    }
                                }
                        }
                        ForEach(chat.state.pending) { permission in
                            permissionView(permission)
                                .id("perm-\(permission.id)")
                        }
                        if chat.state.busy {
                            AgentWorkingCapsule(status: chat.state.status, since: busySince)
                                .id("busy")
                        } else if chat.state.pending.isEmpty, chat.state.error == nil, let summary = AgentTurnSummary(items: chat.items) {
                            AgentSummaryCard(summary: summary, pull: pullKey) { key in
                                router.open(.pull(key), in: model.selectedTab)
                            }
                            .id("summary")
                            .transition(.opacity.combined(with: .offset(y: 12)))
                        }
                        if let error = chat.state.error {
                            Label(error, systemImage: "exclamationmark.triangle.fill").mobileFont(size: 13).foregroundStyle(MobileTheme.amberInk)
                        }
                    } else {
                        PullYardLoader(title: link.isConnected ? "Loading the chat…" : "Connecting to your Mac…", size: 64)
                            .frame(maxWidth: .infinity).padding(.vertical, 60)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("agentChat")).minY } action: { minY in
                            trackBottom(minY)
                        }
                }
                .padding(16)
            }
            .coordinateSpace(.named("agentChat"))
            .modifier(ScrollInteraction(active: $userScrolling))
            .onChange(of: userScrolling) { _, scrolling in if scrolling { followUntil = .distantPast } }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                let follow = atBottom && viewportHeight > 0 && height != viewportHeight
                viewportHeight = height
                if follow { scrollToEnd(proxy, animated: false) }
            }
            .background(ReadingBackdrop())
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment: .bottom) {
                if settled && !atBottom {
                    JumpToLatestButton(unseen: unseen) { scrollToEnd(proxy, animated: true) }
                        .padding(.bottom, 12)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: settled && !atBottom)
            .onChange(of: contentSignature) { _, _ in
                let count = chat?.items.count ?? 0
                let delta = count - lastCount
                lastCount = count
                if Date().timeIntervalSince(sentAt) < 0.6 { return }
                if userScrolling {
                    if !atBottom { unseen = true }
                    return
                }
                if settled, delta == 0, Date() >= followUntil, chat?.items.last?.kind == "text", viewportHeight > 0, lastHeight > viewportHeight * 0.6 {
                    unseen = true
                    return
                }
                if !settled || atBottom || Date() < followUntil {
                    scrollToEnd(proxy, animated: settled && delta > 0 && delta <= 3)
                } else {
                    unseen = true
                }
            }
            .onChange(of: scrollRequest) { _, _ in scrollToEnd(proxy, animated: true) }
            .onChange(of: chat?.state.busy, initial: true) { _, busy in busySince = busy == true ? (busySince ?? Date()) : nil }
            .onAppear {
                chatProxy = proxy
                scrollToEnd(proxy, animated: false)
            }
        }
        .environment(\.markdownStyle, .reading(readingSize))
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .safeAreaInset(edge: .top, spacing: 0) { topPanel }
        .overlay { AgentDropOverlay(active: dropTargeted) }
        .onDrop(of: [.image, .fileURL, .data], isTargeted: $dropTargeted) { providers in
            Task { await add(providers) }
            return true
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoSelection, maxSelectionCount: 10, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty else { return }
            photoSelection = []
            Task {
                for item in items {
                    do {
                        if let attachment = try await AgentAttachmentLoader.photo(item) { append(attachment) }
                    } catch {
                        feedback.error(error, key: "agent-attach")
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            AgentCameraPicker { attachment in
                showCamera = false
                if let attachment { append(attachment) }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result else { return }
            for url in urls {
                do { append(try AgentAttachmentLoader.file(at: url)) } catch { feedback.error(error, key: "agent-attach") }
            }
        }
        .onChange(of: focused) { _, on in
            guard on, atBottom else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { scrollRequest += 1 }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !searching {
                    Button { withAnimation(.snappy) { searching = true } } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Search in chat")
                }
                if chat?.state.busy == true {
                    Button { link.stop(session) } label: { Image(systemName: "stop.circle.fill").foregroundStyle(MobileTheme.red) }
                        .accessibilityLabel("Stop")
                }
                Menu {
                    sessionMenuItems
                    Button(role: .destructive) { confirmClose = true } label: { Label("Close session", systemImage: "xmark.circle") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(!link.isConnected)
            }
        }
        .onChange(of: draft) { _, text in
            saveDraft(text)
            updateMentions(text)
        }
        .onChange(of: dictation.isRecording) { _, recording in
            if recording { dictationBase = draft.trimmingCharacters(in: .whitespaces) }
        }
        .onChange(of: dictation.transcript) { _, text in
            guard dictation.isRecording || !text.isEmpty else { return }
            draft = dictationBase.isEmpty ? text : dictationBase + " " + text
        }
        .onChange(of: dictation.error) { _, message in
            if let message { feedback.info(message); dictation.error = nil }
        }
        .onDisappear { if dictation.isRecording { dictation.stop() } }
        .background(AgentChatSheetHost(sheets: sheets, session: session))
        .confirmationDialog("Close this session?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Close session", role: .destructive) { closeSession() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(chat?.state.busy == true ? "The agent is working. Closing stops it and closes the tab on your Mac. You can continue it later from History." : "This closes the tab on your Mac. You can continue it later from History.")
        }
        .modifier(RenameAlert(isPresented: $renaming, text: $renameText, submit: submitRename))
        .task {
            link.connectIfNeeded()
            link.subscribe(session)
        }
        .onAppear(perform: enter)
        .onDisappear(perform: leave)
    }

    private func enter() {
        link.viewing = session
        if draft.isEmpty, let saved = UserDefaults.standard.string(forKey: draftKey) { draft = saved }
    }

    private var draftKey: String { "agent.draft.\(session)" }

    private func saveDraft(_ text: String) {
        guard editingItem == nil else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserDefaults.standard.removeObject(forKey: draftKey)
        } else {
            UserDefaults.standard.set(text, forKey: draftKey)
        }
    }

    private func loadOlder(_ proxy: ScrollViewProxy) {
        guard let chat, chat.hasOlder, !chat.loadingOlder else { return }
        let anchor = (chat.older.first ?? chat.items.first)?.id
        Task {
            await link.loadOlder(session)
            guard let anchor else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo(anchor, anchor: .top) }
        }
    }

    private func itemView(_ item: PYLinkItem, in chat: AgentChat, mark: Date?, highlighted: Bool) -> some View {
        let isTool = item.kind == "tool"
        let insertion: AnyTransition
        if item.kind == "user" {
            insertion = item.id.hasPrefix("local-") ? .identity : .scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity)
        } else {
            insertion = .opacity.combined(with: .offset(y: 16))
        }
        let sheets = sheets
        let diff: (() -> Void)? = isTool ? { sheets.diff = item } : nil
        let detail: (() -> Void)? = isTool ? { sheets.tool = item } : nil
        let queue: ((Bool) -> Void)? = item.queued == true ? { now in link.queue(item, now: now, in: session) } : nil
        return VStack(alignment: .leading, spacing: 10) {
            if let mark { AgentTimeSeparator(date: mark) }
            AgentItemView(item: item, session: session, flight: flight, pending: isPending(item, in: chat), waiting: link.queued.contains(item.id), discard: { link.discardQueued(item.id, in: session) }, onEdit: editAction(item, in: chat), onDiff: diff, onDetail: detail, onQueue: queue, onSelect: { sheets.select = AgentTextSelection(text: item.text) })
                .padding(highlighted ? 6 : 0)
                .background(highlighted ? MobileTheme.amber.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .animation(.easeOut(duration: 0.2), value: highlighted)
        }
        .id(item.id)
            .transition(.asymmetric(insertion: insertion, removal: .opacity))
    }

    private var matches: [String] {
        let q = searchQuery.trimmingCharacters(in: .whitespaces)
        guard searching, !q.isEmpty, let chat else { return [] }
        return (chat.older + chat.items).filter { ["user", "text", "tool"].contains($0.kind) && $0.text.localizedCaseInsensitiveContains(q) }.map(\.id)
    }

    private var currentMatch: String? {
        let found = matches
        guard !found.isEmpty else { return nil }
        return found[min(searchIndex, found.count - 1)]
    }

    private func moveMatch(_ delta: Int) {
        let found = matches
        guard !found.isEmpty else { return }
        searchIndex = (searchIndex + delta + found.count) % found.count
        revealMatch()
    }

    private func revealMatch() {
        guard let id = currentMatch else { return }
        withAnimation(.smooth(duration: 0.3)) { chatProxy?.scrollTo(id, anchor: .center) }
    }

    @ViewBuilder private var topPanel: some View {
        if searching {
            AgentSearchBar(query: $searchQuery, count: matches.count, index: min(searchIndex, max(matches.count - 1, 0)), move: moveMatch) {
                withAnimation(.snappy) {
                    searching = false
                    searchQuery = ""
                }
            }
            .background(MobileTheme.readingCanvas)
            .transition(.move(edge: .top).combined(with: .opacity))
            .onChange(of: searchQuery) { _, _ in
                searchIndex = max(matches.count - 1, 0)
                revealMatch()
            }
        } else if let chat {
            let todos = AgentTodo.parse(chat.older + chat.items)
            if !todos.isEmpty, todos.contains(where: { $0.state != .done }) || chat.state.busy {
                AgentTodoPanel(todos: todos)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    private func updateMentions(_ text: String) {
        mentionTask?.cancel()
        guard editingItem == nil, let query = AgentMention.query(in: text) else {
            if !mentions.isEmpty { mentions = [] }
            return
        }
        let session = session
        mentionTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let paths = await link.projectFiles(query, in: session)
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { mentions = paths.map(AgentFileSuggestion.init(path:)) }
        }
    }

    @ViewBuilder private func permissionView(_ permission: PYLinkPermission) -> some View {
        if let questions = permission.questions, !questions.isEmpty {
            AgentQuestionCard(permission: permission, questions: questions) { answers in
                link.respond(permission, allow: true, answers: answers, in: session)
            } skip: {
                link.respond(permission, allow: false, in: session)
            }
        } else if permission.tool == "ExitPlanMode" {
            AgentPlanCard(permission: permission) { mode in
                link.respond(permission, allow: true, mode: mode, in: session)
            } revise: { text in
                revisePlan(permission, text: text)
            }
        } else {
            PermissionCard(permission: permission) { allow, always in
                link.respond(permission, allow: allow, always: always, in: session)
            }
        }
    }

    @ViewBuilder private func olderRow(_ chat: AgentChat, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Spacer()
            if chat.loadingOlder {
                ProgressView().controlSize(.small)
                Text("Loading earlier messages…").mobileFont(size: 13).foregroundStyle(MobileTheme.muted)
            } else {
                Button { loadOlder(proxy) } label: {
                    Label("Show earlier messages", systemImage: "arrow.up.circle").mobileFont(size: 13, weight: .semibold).foregroundStyle(MobileTheme.accent)
                }
                .buttonStyle(.pyPlain)
            }
            Spacer()
        }
        .frame(minHeight: 36)
        .onGeometryChange(for: Bool.self) { $0.frame(in: .named("agentChat")).maxY > 0 } action: { visible in
            if visible, settled, !atBottom { loadOlder(proxy) }
        }
    }

    private func revisePlan(_ permission: PYLinkPermission, text: String) {
        Task {
            do { try await link.reply(text, to: session, requestID: permission.id) } catch { feedback.error(error, key: "agent-plan") }
        }
    }

    private func leave() {
        if link.viewing == session { link.viewing = nil }
        link.unsubscribe(session)
    }

    @ViewBuilder private var sessionMenuItems: some View {
        Picker(selection: $readingSize) {
            Text("Small").tag(0)
            Text("Medium").tag(1)
            Text("Large").tag(2)
        } label: {
            Label("Text size", systemImage: "textformat.size")
        }
        .pickerStyle(.menu)
        Divider()
        Button { shareConversation() } label: { Label("Share conversation…", systemImage: "square.and.arrow.up") }
            .disabled(chat?.items.isEmpty ?? true)
        Button { forkSession() } label: { Label("Fork session", systemImage: "arrow.triangle.branch") }
        Divider()
        if let info {
            if link.canPin(info) {
                let pinned = link.isPinned(info)
                Button { setPinned(info, !pinned) } label: { Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") }
            }
            Button {
                renameText = link.title(info)
                renaming = true
            } label: { Label("Rename…", systemImage: "pencil") }
            Divider()
        }
    }

    private func shareConversation() {
        guard let chat else { return }
        let title = navigationTitle
        var lines = ["# " + title, ""]
        for item in chat.older + chat.items {
            switch item.kind {
            case "user":
                lines.append("**" + L("You") + ":** " + item.text)
            case "text":
                lines.append(item.text)
            case "tool":
                let summary = item.text.split(separator: "\n").first.map(String.init) ?? ""
                lines.append("> `" + (item.tool ?? "Tool") + "` " + summary)
            case "error":
                lines.append("> ⚠︎ " + item.text)
            default:
                continue
            }
            lines.append("")
        }
        let safe = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined(separator: "-").prefix(60)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent((safe.isEmpty ? "Conversation" : String(safe)) + ".md")
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            AgentMediaPresenter.share([url])
        } catch {
            feedback.error(error, key: "agent-share")
        }
    }

    private func forkSession() {
        Task {
            do {
                let next = try await link.fork(session)
                router.open(.agent(next), in: model.selectedTab)
            } catch {
                feedback.error(error, key: "agent-fork")
            }
        }
    }

    private func submitRename() {
        guard let info else { return }
        let title = renameText
        Task {
            do { try await link.rename(info, to: title) } catch { feedback.error(error, key: "agent-rename") }
        }
    }

    private func setPinned(_ info: PYLinkSession, _ value: Bool) {
        Task {
            do { try await link.setPinned(info, value) } catch { feedback.error(error, key: "agent-pin") }
        }
    }

    private var pullKey: PRKey? {
        guard let info = link.sessions.first(where: { $0.id == session }) ?? link.history.first(where: { $0.id == session }),
              let repo = info.repo, let number = info.number else { return nil }
        return PRKey(repo: repo, number: number)
    }

    private func isPending(_ item: PYLinkItem, in chat: AgentChat) -> Bool {
        item.id.hasPrefix("local-") && !chat.aliases.values.contains(item.id)
    }

    private func editAction(_ item: PYLinkItem, in chat: AgentChat) -> (() -> Void)? {
        guard item.kind == "user", !item.text.isEmpty, !chat.state.busy, link.isConnected, chat.remoteID(item.id).hasPrefix("u") else { return nil }
        return {
            withAnimation(.snappy) {
                if editingItem == nil { draftBeforeEdit = draft }
                editingItem = item
                draft = item.text
                attachments = []
            }
            focused = true
        }
    }

    private func cancelEdit() {
        withAnimation(.snappy) {
            editingItem = nil
            draft = draftBeforeEdit
            draftBeforeEdit = ""
        }
    }

    private func submitEdit(_ item: PYLinkItem) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text != item.text else { cancelEdit(); return }
        withAnimation(.snappy) {
            editingItem = nil
            draft = draftBeforeEdit
            draftBeforeEdit = ""
        }
        focused = false
        let session = session
        Task {
            do {
                let next = try await link.edit(item, text: text, in: session)
                router.replaceTop(with: .agent(next), in: model.selectedTab)
            } catch {
                feedback.error(error, key: "agent-edit")
            }
        }
    }

    private func closeSession() {
        let link = link
        let feedback = feedback
        let session = session
        dismiss()
        Task {
            do { try await link.close(session) } catch { feedback.error(error, key: "agent-close") }
        }
    }

    private var contentSignature: String {
        guard let chat else { return "none" }
        let last = chat.items.last
        return "\(chat.items.count)|\(last?.id ?? "")|\(last?.text.count ?? 0)|\(last?.status ?? "")|\(chat.state.pending.count)|\(chat.state.busy)|\(chat.state.error != nil)"
    }

    private func trackBottom(_ minY: CGFloat) {
        guard viewportHeight > 0 else { return }
        let bottom = minY <= viewportHeight + 48
        if !bottom, Date() < followUntil, !userScrolling { return }
        if bottom != atBottom { atBottom = bottom }
        if bottom, unseen { unseen = false }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        followUntil = Date().addingTimeInterval(animated ? 0.5 : 0.15)
        atBottom = true
        unseen = false
        if animated {
            withAnimation(.smooth(duration: 0.38)) { proxy.scrollTo("bottom", anchor: .bottom) }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
        DispatchQueue.main.async {
            guard !animated else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo("bottom", anchor: .bottom) }
            if chat?.items.isEmpty == false { settled = true }
        }
    }

    private var canSend: Bool {
        link.mac != nil && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (editingItem == nil && !attachments.isEmpty))
    }

    private var slashQuery: String? {
        guard editingItem == nil, let commands = chat?.state.config?.commands, !commands.isEmpty else { return nil }
        guard let query = AgentSlashSuggestions.query(in: draft), !AgentSlashSuggestions.matches(commands, query: query).isEmpty else { return nil }
        return query
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let config = chat?.state.config, editingItem == nil {
                AgentConfigBar(config: config, change: { model, effort, mode in
                    link.configure(session, model: model, effort: effort, mode: mode)
                }, worktree: { link.configure(session, worktree: $0) }) { text in
                    link.send(text, to: session)
                }
                .padding(.horizontal, 10).padding(.top, 8)
                .disabled(!link.isConnected)
            }
            if !mentions.isEmpty, AgentMention.query(in: draft) != nil {
                AgentSuggestionList(items: mentions, title: { "@" + $0.name }, detail: { $0.folder }) { file in
                    draft = AgentMention.insert(file.path, into: draft)
                    mentions = []
                }
                .padding(.horizontal, 10).padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let query = slashQuery, let commands = chat?.state.config?.commands {
                AgentSlashSuggestions(commands: commands, query: query) { command in
                    draft = "/" + command.name + " "
                }
                .padding(.horizontal, 10).padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let editingItem {
                HStack(spacing: 10) {
                    Capsule().fill(MobileTheme.accent).frame(width: 3, height: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Edit message").mobileFont(size: 12, weight: .semibold).foregroundStyle(MobileTheme.accent)
                        Text(editingItem.text).mobileFont(size: 13).foregroundStyle(MobileTheme.muted).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button(action: cancelEdit) {
                        Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(MobileTheme.muted)
                            .frame(width: 32, height: 32).contentShape(Circle())
                    }
                    .buttonStyle(.pyPlain)
                    .accessibilityLabel("Cancel editing")
                }
                .padding(.leading, 14).padding(.trailing, 6).padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if dictation.isRecording {
                DictationLevelStrip(dictation: dictation) {
                    dictation.discard()
                    draft = dictationBase
                }
                    .padding(.horizontal, 10).padding(.top, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !attachments.isEmpty {
                AgentAttachmentStrip(attachments: attachments) { item in attachments.removeAll { $0.id == item.id } }
                    .padding(.horizontal, 10).padding(.top, 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(alignment: .bottom, spacing: 6) {
                if editingItem == nil {
                Menu {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { showCamera = true } label: { Label("Camera", systemImage: "camera") }
                    }
                    Button { showPhotos = true } label: { Label("Photos & Videos", systemImage: "photo.on.rectangle") }
                    Button { showFiles = true } label: { Label("Files", systemImage: "folder") }
                    if UIPasteboard.general.hasImages {
                        Button { pasteImage() } label: { Label("Paste Image", systemImage: "doc.on.clipboard") }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(MobileTheme.muted)
                        .frame(width: 36, height: 36)
                        .background(MobileTheme.ink.opacity(0.06), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Attach")
                } else {
                    Image(systemName: "pencil")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(MobileTheme.accent)
                        .frame(width: 44, height: 44)
                }
                TextField("Message the agent", text: $draft, axis: .vertical)
                    .focused($focused)
                    .lineLimit(1...5)
                    .mobileFont(size: 16)
                    .padding(.vertical, 11)
                    .background(alignment: .bottomTrailing) {
                        Color.clear.frame(width: 1, height: 1).modifier(Flight(id: outgoingID, namespace: flight))
                    }
                if dictation.isRecording || dictation.isTranscribing || (!showSend && editingItem == nil) {
                    DictationButton(dictation: dictation)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if showSend {
                    Button(action: sendDraft) {
                        Image(systemName: editingItem == nil ? "arrow.up" : "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(MobileTheme.accentFill, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.pyPlain)
                    .accessibilityLabel("Send")
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 4)
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: showSend)
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: dictation.isRecording)
        }
        .background(MobileTheme.readingRaised, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(focused ? MobileTheme.accent.opacity(0.35) : MobileTheme.line))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background {
            MobileTheme.readingCanvas
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) {
                    LinearGradient(colors: [MobileTheme.readingCanvas.opacity(0), MobileTheme.readingCanvas], startPoint: .top, endPoint: .bottom)
                        .frame(height: 18)
                        .offset(y: -18)
                        .allowsHitTesting(false)
                }
        }
        .animation(.snappy, value: attachments.count)
        .animation(.snappy, value: slashQuery == nil)
        .animation(.easeOut(duration: 0.15), value: focused)
        .animation(.snappy, value: editingItem?.id)
    }

    private var showSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (editingItem == nil && !attachments.isEmpty)
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        if let editingItem { submitEdit(editingItem); return }
        if dictation.isRecording { dictation.stop() }
        let id = outgoingID
        sentAt = Date()
        followUntil = Date().addingTimeInterval(0.6)
        atBottom = true
        unseen = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.spring(response: 0.45, dampingFraction: 0.9)) {
            link.send(text, attachments: attachments, localID: id, to: session)
            draft = ""
            attachments = []
            outgoingID = "local-\(UUID().uuidString)"
            chatProxy?.scrollTo("bottom", anchor: .bottom)
        }
        lastCount = chat?.items.count ?? lastCount
    }

    private func pasteImage() {
        guard let image = UIPasteboard.general.image, let data = image.pngData(), let attachment = AgentAttachmentLoader.image(data, name: "pasted") else { return }
        append(attachment)
    }

    private func append(_ attachment: AgentAttachment) {
        let total = attachments.reduce(0) { $0 + $1.data.count } + attachment.data.count
        guard total <= AgentAttachmentLoader.maxTotalBytes else {
            feedback.error(AgentAttachmentError.tooLarge(L("The attachments")), key: "agent-attach")
            return
        }
        attachments.append(attachment)
    }

    private func add(_ providers: [NSItemProvider]) async {
        for provider in providers {
            do {
                if let attachment = try await AgentAttachmentLoader.load(provider) { append(attachment) }
            } catch {
                feedback.error(error, key: "agent-attach")
            }
        }
    }
}

@MainActor
final class AgentChatSheets: ObservableObject {
    @Published var diff: PYLinkItem?
    @Published var tool: PYLinkItem?
    @Published var select: AgentTextSelection?
}

private struct AgentChatSheetHost: View {
    @ObservedObject var sheets: AgentChatSheets
    let session: String
    @Environment(\.markdownStyle) private var style

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .sheet(item: $sheets.diff) { item in
                AgentDiffSheet(item: item, session: session).pySheetStyle()
            }
            .sheet(item: $sheets.tool) { item in
                AgentToolSheet(item: item, session: session).pySheetStyle()
            }
            .sheet(item: $sheets.select) { selection in
                AgentSelectTextSheet(selection: selection)
                    .environment(\.markdownStyle, style)
                    .pySheetStyle()
                    .presentationDetents([.medium, .large])
            }
    }
}

private struct AgentChatPlaceholder: View {
    let received: Bool
    let running: Bool
    let connected: Bool

    var body: some View {
        VStack(spacing: 14) {
            if !received {
                PullYardLoader(title: connected ? "Loading the chat…" : "Connecting to your Mac…", size: 64)
            } else {
                PullYardLogoMark(progress: 1, size: 64)
                Text("No messages yet").mobileFont(size: 18, weight: .regular, design: .serif).foregroundStyle(MobileTheme.ink)
                Text(running ? "Write to the agent below." : "This session is asleep on your Mac. Send a message to wake it up.")
                    .mobileFont(size: 14).foregroundStyle(MobileTheme.muted).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .transition(.opacity)
    }
}

struct AgentTurnSummary: Equatable {
    var files: [String]
    var commits: Int
    var pushed: Bool
    var steps: Int

    init?(items: [PYLinkItem]) {
        let start = items.lastIndex { $0.kind == "user" }.map { $0 + 1 } ?? 0
        let turn = items[start...].filter { $0.kind == "tool" }
        guard !turn.isEmpty, items.last?.kind != "user" else { return nil }
        var files: [String] = []
        var commits = 0
        var pushed = false
        for item in turn {
            let tool = item.tool ?? ""
            if ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(tool) {
                let name = (item.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? item.text)
                let file = (name as NSString).lastPathComponent
                if !file.isEmpty, !files.contains(file) { files.append(file) }
            }
            if tool == "Bash" {
                if item.text.contains("git commit") { commits += 1 }
                if item.text.contains("git push") { pushed = true }
            }
        }
        self.files = files
        self.commits = commits
        self.pushed = pushed
        steps = turn.count
    }
}

private struct AgentSummaryCard: View {
    let summary: AgentTurnSummary
    let pull: PRKey?
    let open: (PRKey) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).foregroundStyle(MobileTheme.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Agent finished").mobileFont(size: 16, weight: .semibold).foregroundStyle(MobileTheme.ink)
                    Text(String(format: L("%d steps"), summary.steps)).mobileFont(size: 12).foregroundStyle(MobileTheme.muted)
                }
                Spacer()
            }
            if !summary.files.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label(String(format: L("%d files changed"), summary.files.count), systemImage: "doc.text").mobileFont(size: 13, weight: .semibold).foregroundStyle(MobileTheme.ink)
                    FlowChips(items: Array(summary.files.prefix(6)) + (summary.files.count > 6 ? ["+\(summary.files.count - 6)"] : []))
                }
            }
            HStack(spacing: 14) {
                if summary.commits > 0 {
                    Label(String(format: L("%d commits"), summary.commits), systemImage: "point.3.connected.trianglepath.dotted")
                }
                if summary.pushed {
                    Label("Pushed", systemImage: "arrow.up.circle")
                }
            }
            .mobileFont(size: 13, weight: .medium)
            .foregroundStyle(MobileTheme.muted)
            if let pull {
                Button { open(pull) } label: {
                    Label(String(format: L("Open pull request #%d"), pull.number), systemImage: "arrow.triangle.pull")
                        .mobileFont(size: 15, weight: .semibold)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Capsule())
                        .pyGlass(in: Capsule(), tint: MobileTheme.accentFill, interactive: true, fallback: MobileTheme.accentFill)
                }
                .buttonStyle(.pyPlain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobileTheme.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(MobileTheme.green.opacity(0.25)))
    }
}

private struct FlowChips: View {
    let items: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips }
            VStack(alignment: .leading, spacing: 6) { chips }
        }
    }

    @ViewBuilder private var chips: some View {
        ForEach(items, id: \.self) { item in
            Text(item)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(MobileTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(MobileTheme.sunken, in: Capsule())
        }
    }
}

private struct Flight: ViewModifier {
    let id: String
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedGeometryEffect(id: id, in: namespace, properties: .position, anchor: .bottomTrailing)
        } else {
            content
        }
    }
}

private struct ScrollInteraction: ViewModifier {
    @Binding var active: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in
                let interacting = phase == .interacting || phase == .decelerating || phase == .tracking
                if interacting != active { active = interacting }
            }
        } else {
            content
        }
    }
}

private struct JumpToLatestButton: View {
    let unseen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(unseen ? Color.white : MobileTheme.ink)
                .frame(width: 42, height: 42)
                .background(unseen ? MobileTheme.accentFill : MobileTheme.readingRaised, in: Circle())
                .overlay(Circle().stroke(MobileTheme.line))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .frame(width: 64, height: 64)
                .contentShape(Circle())
        }
        .buttonStyle(.pyPlain)
        .accessibilityLabel(unseen ? "New messages below" : "Scroll to the latest message")
    }
}

private struct AgentItemView: View {
    let item: PYLinkItem
    let session: String
    var flight: Namespace.ID? = nil
    var pending = false
    var waiting = false
    var discard: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    var onDiff: (() -> Void)? = nil
    var onDetail: (() -> Void)? = nil
    var onQueue: ((Bool) -> Void)? = nil
    var onSelect: (() -> Void)? = nil
    @State private var expanded = false
    @Environment(\.markdownStyle) private var style

    static let editTools: Set<String> = ["Edit", "MultiEdit", "Write", "NotebookEdit"]

    var body: some View {
        switch item.kind {
        case "user":
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 6) {
                    let media = AgentMediaEntry.entries(for: item)
                    if !media.isEmpty {
                        AgentMediaGrid(entries: media, item: item.id, session: session, trailing: true)
                    } else if let files = item.files, !files.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(files.enumerated()), id: \.offset) { _, name in
                                Label(name == "image" ? L("Photo") : name, systemImage: name == "image" || name.hasSuffix(".jpg") ? "photo" : "doc")
                                    .mobileFont(size: 12, weight: .medium).foregroundStyle(.white).lineLimit(1)
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(MobileTheme.accentFill.opacity(0.75), in: Capsule())
                            }
                        }
                    }
                    if !item.text.isEmpty {
                        Text(item.text).mobileFont(size: style.body).lineSpacing(style.lineSpacing * 0.6).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(MobileTheme.accentFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .modifier(Flight(id: item.id, namespace: flight))
                            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .contextMenu {
                                Button { UIPasteboard.general.string = item.text } label: { Label("Copy", systemImage: "doc.on.doc") }
                                if let onSelect {
                                    Button(action: onSelect) { Label("Select text", systemImage: "selection.pin.in.out") }
                                }
                                if let onEdit {
                                    Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
                                }
                                ShareLink(item: item.text) { Label("Share…", systemImage: "square.and.arrow.up") }
                                if let onQueue {
                                    Divider()
                                    Button { onQueue(true) } label: { Label("Send now", systemImage: "arrow.up.circle") }
                                    Button(role: .destructive) { onQueue(false) } label: { Label("Remove from queue", systemImage: "trash") }
                                }
                            }
                    }
                    if onQueue != nil {
                        Label("Queued — sends after the current step", systemImage: "clock.arrow.circlepath")
                            .mobileFont(size: 11)
                            .foregroundStyle(MobileTheme.muted)
                            .transition(.opacity)
                    } else if waiting {
                        HStack(spacing: 6) {
                            Image(systemName: "icloud.slash").font(.system(size: 10, weight: .semibold))
                            Text("Sends when your Mac is back").mobileFont(size: 11)
                            if let discard {
                                Button(action: discard) { Text("Cancel").mobileFont(size: 11, weight: .semibold) }
                                    .buttonStyle(.pyPlain)
                                    .foregroundStyle(MobileTheme.accent)
                            }
                        }
                        .foregroundStyle(MobileTheme.muted)
                        .transition(.opacity)
                    } else if pending {
                        Image(systemName: "clock").font(.system(size: 10, weight: .semibold)).foregroundStyle(MobileTheme.muted)
                            .transition(.opacity)
                    }
                }
                .opacity(pending ? 0.8 : 1)
            }
        case "text":
            VStack(alignment: .leading, spacing: 8) {
            MarkdownView(markdown: item.text)
                .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contextMenu {
                    Button { UIPasteboard.general.string = item.text } label: { Label("Copy", systemImage: "doc.on.doc") }
                    if let onSelect {
                        Button(action: onSelect) { Label("Select text", systemImage: "selection.pin.in.out") }
                    }
                    ShareLink(item: item.text) { Label("Share…", systemImage: "square.and.arrow.up") }
                } preview: {
                    Text(item.text.count > 600 ? String(item.text.prefix(600)) + "…" : item.text)
                        .mobileFont(size: 14).foregroundStyle(MobileTheme.ink)
                        .padding(16).frame(width: 320, alignment: .leading)
                        .background(MobileTheme.card)
                }
            let media = AgentMediaEntry.entries(for: item)
            if !media.isEmpty {
                AgentMediaGrid(entries: media, item: item.id, session: session)
            }
            }
        case "thinking":
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                VStack(alignment: .leading, spacing: 4) {
                    ThinkingLabel(text: "Thinking").mobileFont(size: 12, weight: .semibold)
                    if expanded { Text(item.text).mobileFont(size: 13).foregroundStyle(MobileTheme.muted) }
                }
            }
            .buttonStyle(.pyPlain)
        case "tool":
            VStack(alignment: .leading, spacing: 6) {
            Button {
                if let onDiff, item.status != "running", Self.editTools.contains(item.tool ?? "") { onDiff() }
                else if let onDetail, item.status != "running" { onDetail() }
                else { withAnimation(.snappy) { expanded.toggle() } }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Group {
                        if item.status == "running" {
                            WakeLoader().frame(width: 18, height: 16)
                        } else {
                            Image(systemName: icon).foregroundStyle(color)
                        }
                    }
                    .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.tool ?? "Tool").mobileFont(size: 13, weight: .semibold).foregroundStyle(MobileTheme.ink)
                            if let steps = item.steps {
                                Text(String(format: L("%d steps"), steps))
                                    .mobileFont(size: 11, weight: .medium).foregroundStyle(MobileTheme.accent)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(MobileTheme.accent.opacity(0.12), in: Capsule())
                            }
                        }
                        if !item.text.isEmpty {
                            Text(item.text).mobileFont(size: 12, design: .monospaced).foregroundStyle(MobileTheme.muted).lineLimit(expanded ? nil : 1)
                        }
                    }
                    Spacer(minLength: 0)
                    if let duration = item.duration, item.status != "running", duration >= 0.5 {
                        Text(AgentDuration.text(duration))
                            .mobileFont(size: 11, weight: .medium).monospacedDigit()
                            .foregroundStyle(MobileTheme.muted)
                            .padding(.top, 2)
                    }
                    if onDiff != nil, item.status != "running", Self.editTools.contains(item.tool ?? "") {
                        Image(systemName: "plusminus").font(.system(size: 12, weight: .semibold)).foregroundStyle(MobileTheme.accent)
                            .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(MobileTheme.readingSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.pyPlain)
            .contextMenu { toolMenu }
            let images = AgentMediaEntry.entries(for: item).filter(\.isVisual)
            if !images.isEmpty {
                AgentMediaGrid(entries: images, item: item.id, session: session, compact: true)
                    .padding(.leading, 26)
            }
            }
        case "error":
            Label(item.text, systemImage: "exclamationmark.triangle.fill").mobileFont(size: 13).foregroundStyle(MobileTheme.red)
        default:
            Text(item.text).mobileFont(size: 12).foregroundStyle(MobileTheme.muted)
        }
    }

    @ViewBuilder private var toolMenu: some View {
        if !item.text.isEmpty {
            Button { UIPasteboard.general.string = item.text } label: { Label(item.tool == "Bash" ? "Copy command" : "Copy", systemImage: "doc.on.doc") }
        }
        if let onDetail, item.status != "running" {
            Button(action: onDetail) { Label("Show details", systemImage: "text.magnifyingglass") }
        }
        if let onDiff, item.status != "running", Self.editTools.contains(item.tool ?? "") {
            Button(action: onDiff) { Label("Show changes", systemImage: "plusminus") }
        }
        Button { withAnimation(.snappy) { expanded.toggle() } } label: { Label(expanded ? "Collapse" : "Expand", systemImage: expanded ? "chevron.up" : "chevron.down") }
    }

    private var icon: String {
        switch item.status {
        case "running": "gearshape.fill"
        case "error": "xmark.circle.fill"
        case "denied": "hand.raised.fill"
        default:
            switch item.tool {
            case "Bash": "terminal"
            case "Edit", "Write", "MultiEdit": "pencil"
            case "Read": "doc.text"
            case "Grep", "Glob": "magnifyingglass"
            case "TodoWrite": "checklist"
            default: "checkmark.circle"
            }
        }
    }

    private var color: Color {
        switch item.status {
        case "running": MobileTheme.amber
        case "error": MobileTheme.red
        case "denied": MobileTheme.slate
        default: MobileTheme.green
        }
    }
}

private struct PermissionCard: View {
    let permission: PYLinkPermission
    let respond: (Bool, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Permission needed · \(permission.tool)", systemImage: "hand.raised.fill").mobileFont(size: 14, weight: .semibold).foregroundStyle(MobileTheme.amberInk)
            Text(permission.summary).mobileFont(size: 14).foregroundStyle(MobileTheme.ink)
            if let detail = permission.detail {
                Text(detail).mobileFont(size: 12, design: .monospaced).foregroundStyle(MobileTheme.muted)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(MobileTheme.sunken, in: RoundedRectangle(cornerRadius: 10))
            }
            PYGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    button("Allow", tint: MobileTheme.greenFill) { respond(true, false) }
                    button("Always", tint: MobileTheme.accentFill) { respond(true, true) }
                    button("Deny", tint: MobileTheme.redFill) { respond(false, false) }
                }
            }
        }
        .padding(14)
        .background(MobileTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .sensoryFeedback(.warning, trigger: permission.id)
    }

    private func button(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(L(title)).mobileFont(size: 14, weight: .semibold).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Capsule())
                .pyGlass(in: Capsule(), tint: tint, interactive: true, fallback: tint)
        }
        .buttonStyle(.pyPlain)
    }
}
