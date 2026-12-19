import AppKit
import SwiftUI

@Observable
@MainActor
final class UpdatePreview {
    static let shared = UpdatePreview()

    var active = false
    var state: Updater.State = .idle
    private var task: Task<Void, Never>?

    private init() {}

    static let release = Release(
        version: WhatsNewPreview.version,
        name: "PullYard \(WhatsNewPreview.version)",
        notes: "",
        pageURL: Updater.releasesPage,
        publishedAt: Date(),
        dmgURL: URL(string: "https://pullyard.app")!,
        dmgSize: 48_300_000
    )

    func start() {
        task?.cancel()
        active = true
        state = .available(Self.release)
    }

    func download() {
        task?.cancel()
        task = Task { [weak self] in
            self?.state = .downloading(0)
            for step in 1...50 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
                self?.state = .downloading(Double(step) / 50)
            }
            self?.state = .installing
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            self?.state = .readyToRelaunch
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        active = false
        state = .idle
    }
}

struct UpdateView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var notes: WhatsNewRelease?

    private var updater: Updater { Updater.shared }
    private var preview: UpdatePreview { UpdatePreview.shared }
    private var state: Updater.State { preview.active ? preview.state : updater.state }
    private var release: Release? { preview.active ? UpdatePreview.release : updater.release }

    private var busy: Bool {
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    var body: some View {
        ZStack {
            if showsRelease, let notes {
                WhatsNewCard(release: notes, meta: "\(title) · You have \(updater.currentDisplayVersion)") {
                    loader
                } footer: {
                    footer
                }
                .transition(.opacity)
            } else {
                VStack(spacing: 0) {
                    WhatsNewHero(meta: subtitle, title: title, lede: "") { loader }
                    Rectangle().fill(Color.syLine).frame(height: 1)
                    fallback
                    footer
                }
                .transition(.opacity)
            }
        }
        .frame(width: 620, height: 600)
        .glassSwitch { $0.glassSheetBackground() } plain: { $0.background(Color.syRaised) }
        .animation(Motion.smooth, value: state)
        .animation(Motion.smooth, value: notes)
        .task {
            if !preview.active, updater.state == .idle { await updater.check(userInitiated: true) }
        }
        .task(id: notesKey) { await loadNotes() }
        .onDisappear { preview.stop() }
    }

    @ViewBuilder
    private var loader: some View {
        if state == .checking || state == .installing {
            PYLoader(size: 16)
        }
    }

    private var title: String {
        switch state {
        case .idle, .checking: return "Checking for updates…"
        case .upToDate: return "You’re up to date"
        case .failed: return release.map { "PullYard \($0.displayVersion) is available" } ?? "Couldn’t check for updates"
        case .installing: return "Preparing update…"
        case .readyToRelaunch: return "PullYard \(release?.displayVersion ?? "") is ready to install"
        case .available, .downloading: return "PullYard \(release?.displayVersion ?? "") is available"
        }
    }

    private var subtitle: String {
        var parts = ["You have \(updater.currentDisplayVersion)"]
        if showsRelease, let date = release?.publishedAt { parts.append(Fmt.full.string(from: date)) }
        return parts.joined(separator: " · ")
    }

    private var showsRelease: Bool {
        switch state {
        case .idle, .checking, .upToDate: return false
        case .failed: return release.map { updater.isNewer($0) } ?? false
        default: return true
        }
    }

    private var notesKey: String? {
        showsRelease ? release?.identifier : nil
    }

    private func loadNotes() async {
        guard showsRelease, let release else { return }
        if preview.active {
            notes = WhatsNewPreview.release
            return
        }
        guard !release.isDev, notes?.version != release.version else { return }
        notes = await WhatsNew.load(version: release.version, exact: true).0
    }

    private var fallback: some View {
        PYScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if showsRelease, let release {
                    if release.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("No release notes").foregroundStyle(Color.syMuted)
                    } else {
                        MarkdownView(text: release.notes)
                    }
                } else if state == .upToDate {
                    Text("PullYard \(updater.currentDisplayVersion) is the newest version available.")
                        .foregroundStyle(Color.syMuted)
                    WhatsNewChangelogLink(version: updater.currentVersion)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        WhatsNewFooterBar {
            VStack(alignment: .leading, spacing: 12) {
                if case .downloading(let progress) = state {
                    progressRow(progress)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                if case .failed(let message) = state {
                    errorRow(message)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                HStack(spacing: 8) { buttons }
            }
        }
    }

    private func progressRow(_ progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.syLine)
                    Capsule()
                        .fill(LinearGradient(colors: [Color.syAccent.opacity(0.75), Color.syAccent], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, geo.size.width * progress))
                        .animation(.linear(duration: 0.2), value: progress)
                }
            }
            .frame(height: 6)
            HStack {
                Text("Downloading…")
                Spacer()
                if let size = release?.dmgSize, size > 0 {
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(Double(size) * progress), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
            }
            .font(.syCaption)
            .foregroundStyle(Color.syMuted)
        }
    }

    private func errorRow(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button("View on GitHub") { openInBrowser(updater.pageURL) }
                .buttonStyle(.link)
        }
        .font(.syCallout)
        .foregroundStyle(Color.syRed)
    }

    @ViewBuilder
    private var buttons: some View {
        switch state {
        case .available, .downloading:
            installButtons
        case .failed where showsRelease:
            installButtons
        case .installing:
            Spacer()
            Button("Later") { close() }
                .controlSize(.large)
                .disabled(true)
        case .readyToRelaunch:
            Spacer()
            Button("Later") { close() }
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
            Button("Restart to update") {
                if preview.active { close() } else { Task { await updater.relaunch() } }
            }
            .glassSheetPrimary(tint: Color.syAccentFill, plainTint: Color.syAccentFill)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        default:
            Spacer()
            if case .failed = state {
                Button("Try again") {
                    Task { await updater.check(userInitiated: true) }
                }
                .controlSize(.large)
            }
            Button("OK") { close() }
                .glassSheetPrimary(tint: Color.syAccentFill, plainTint: Color.syAccentFill)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(state == .checking)
        }
    }

    @ViewBuilder
    private var installButtons: some View {
        Button("Skip this version") {
            if !preview.active { updater.skip() }
            close()
        }
        .buttonStyle(.link)
        .disabled(busy)
        Spacer()
        Button("Later") { close() }
            .controlSize(.large)
            .keyboardShortcut(.cancelAction)
        Button("Download & install") {
            if preview.active { preview.download() } else { Task { await updater.downloadAndInstall() } }
        }
        .glassSheetPrimary(tint: Color.syAccentFill, plainTint: Color.syAccentFill)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .disabled(busy)
    }

    private func close() {
        if preview.active { preview.stop() } else { updater.later() }
        dismissWindow(id: "update")
    }
}

struct CheckForUpdatesButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Check for Updates…") {
            UpdatePreview.shared.stop()
            openWindow(id: "update")
            Task { await Updater.shared.check(userInitiated: true) }
        }
    }
}
