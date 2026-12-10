import AVFoundation
import CryptoKit
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AgentMediaEntry: Identifiable, Equatable {
    let id: String
    var name: String
    var mediaType: String
    var remote: PYLinkMedia?
    var local: AgentAttachment?

    private var nameType: UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }
    var isImage: Bool { mediaType.hasPrefix("image/") || name == "image" || nameType?.conforms(to: .image) == true }
    var isVideo: Bool { mediaType.hasPrefix("video/") || nameType?.conforms(to: .movie) == true }
    var isVisual: Bool { isImage || isVideo }

    var symbol: String {
        if isImage { return "photo" }
        if isVideo { return "film" }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "zip", "gz", "tar", "rar", "7z": return "doc.zipper"
        case "json", "yml", "yaml", "xml", "plist", "toml": return "curlybraces"
        case "swift", "ts", "tsx", "js", "jsx", "py", "rb", "go", "rs", "kt", "java", "dart", "c", "cpp", "h", "m", "sh", "css", "html": return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "log", "csv": return "doc.plaintext"
        case "mp3", "m4a", "wav", "aac", "caf": return "waveform"
        default: return "doc"
        }
    }

    @MainActor static func entries(for item: PYLinkItem) -> [AgentMediaEntry] {
        if let local = AgentMediaStore.shared.localAttachments(item.id) {
            return local.enumerated().map { index, attachment in
                AgentMediaEntry(id: "l\(index)", name: attachment.name, mediaType: attachment.mediaType, local: attachment)
            }
        }
        return (item.media ?? []).map { AgentMediaEntry(id: $0.id, name: $0.name, mediaType: $0.mediaType, remote: $0) }
    }
}

@MainActor
final class AgentMediaStore {
    static let shared = AgentMediaStore()

    private var local: [String: [AgentAttachment]] = [:]
    private let thumbnails = NSCache<NSString, UIImage>()
    private var files: [String: URL] = [:]
    private var thumbTasks: [String: Task<UIImage?, Never>] = [:]
    private var fileTasks: [String: Task<URL, Error>] = [:]

    private init() {
        thumbnails.countLimit = 300
        try? FileManager.default.removeItem(at: Self.root)
    }

    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("AgentMedia", isDirectory: true)
    }

    func remember(_ attachments: [AgentAttachment], for itemID: String) {
        local[itemID] = attachments
    }

    func localAttachments(_ itemID: String) -> [AgentAttachment]? {
        local[itemID]
    }

    func cachedThumbnail(_ entry: AgentMediaEntry, item: String, session: String) -> UIImage? {
        if let thumbnail = entry.local?.thumbnail { return thumbnail }
        return thumbnails.object(forKey: key(entry, item: item, session: session) as NSString)
    }

    func thumbnail(_ entry: AgentMediaEntry, item: String, session: String) async -> UIImage? {
        if let cached = cachedThumbnail(entry, item: item, session: session) { return cached }
        guard let media = entry.remote else { return nil }
        let key = key(entry, item: item, session: session)
        if let running = thumbTasks[key] { return await running.value }
        let task = Task<UIImage?, Never> {
            guard let attachment = try? await LinkClient.shared.media(media, item: item, in: session, thumb: true) else { return nil }
            return UIImage(data: attachment.data)
        }
        thumbTasks[key] = task
        let image = await task.value
        thumbTasks[key] = nil
        if let image { thumbnails.setObject(image, forKey: key as NSString) }
        return image
    }

    func file(_ entry: AgentMediaEntry, item: String, session: String) async throws -> URL {
        let key = key(entry, item: item, session: session)
        if let url = files[key], FileManager.default.fileExists(atPath: url.path) { return url }
        if let running = fileTasks[key] { return try await running.value }
        let task = Task<URL, Error> {
            if let attachment = entry.local {
                return try Self.write(attachment.data, name: attachment.name, key: key)
            }
            guard let media = entry.remote else { throw AgentAttachmentError.unreadable(entry.name) }
            let attachment = try await LinkClient.shared.media(media, item: item, in: session, thumb: false)
            return try Self.write(attachment.data, name: Self.fileName(entry, mediaType: attachment.mediaType), key: key)
        }
        fileTasks[key] = task
        defer { fileTasks[key] = nil }
        let url = try await task.value
        files[key] = url
        return url
    }

    private func key(_ entry: AgentMediaEntry, item: String, session: String) -> String {
        "\(session)|\(item)|\(entry.id)"
    }

    private static func fileName(_ entry: AgentMediaEntry, mediaType: String) -> String {
        var name = (entry.name as NSString).lastPathComponent
        if name.isEmpty || name == "image" { name = "Image" }
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: mediaType)?.preferredFilenameExtension {
            name += "." + ext
        }
        return name
    }

    private static func write(_ data: Data, name: String, key: String) throws -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent(digest, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name.isEmpty ? "file" : name)
        try data.write(to: url, options: .atomic)
        return url
    }
}

@MainActor
enum AgentMediaPresenter {
    private static var source: PreviewSource?

    static func preview(_ urls: [URL], at index: Int) {
        guard !urls.isEmpty, let top = topController() else { return }
        let source = PreviewSource(urls: urls)
        self.source = source
        let controller = QLPreviewController()
        controller.dataSource = source
        controller.currentPreviewItemIndex = min(max(index, 0), urls.count - 1)
        top.present(controller, animated: true)
    }

    static func share(_ urls: [URL]) {
        guard !urls.isEmpty, let top = topController() else { return }
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = top.view
        top.present(controller, animated: true)
    }

    static func share(text: String) {
        guard let top = topController() else { return }
        top.present(UIActivityViewController(activityItems: [text], applicationActivities: nil), animated: true)
    }

    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    private final class PreviewSource: NSObject, QLPreviewControllerDataSource {
        let urls: [URL]
        init(urls: [URL]) { self.urls = urls }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { urls[index] as NSURL }
    }
}

struct AgentMediaGrid: View {
    let entries: [AgentMediaEntry]
    let item: String
    let session: String
    var trailing = false
    var compact = false
    @EnvironmentObject private var feedback: FeedbackCenter
    @State private var opening: String?

    private var visual: [AgentMediaEntry] { entries.filter(\.isVisual) }
    private var documents: [AgentMediaEntry] { entries.filter { !$0.isVisual } }

    var body: some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 6) {
            if !visual.isEmpty { tiles }
            ForEach(documents) { entry in
                AgentFileChip(entry: entry, loading: opening == entry.id, trailing: trailing) { open(entry, among: [entry]) }
                    .contextMenu { menu(entry) }
            }
        }
    }

    @ViewBuilder private var tiles: some View {
        if visual.count == 1, !compact, let entry = visual.first {
            tile(entry, size: CGSize(width: 220, height: 220), fit: true)
        } else {
            let side: CGFloat = compact ? 64 : (visual.count == 2 || visual.count == 4 ? 112 : 84)
            let columns = compact ? max(1, min(visual.count, 5)) : (visual.count == 2 || visual.count == 4 ? 2 : 3)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 4), count: columns), alignment: trailing ? .trailing : .leading, spacing: 4) {
                ForEach(visual) { entry in tile(entry, size: CGSize(width: side, height: side), fit: false) }
            }
            .fixedSize()
        }
    }

    private func tile(_ entry: AgentMediaEntry, size: CGSize, fit: Bool) -> some View {
        Button { open(entry, among: visual) } label: {
            AgentMediaThumb(entry: entry, item: item, session: session, size: size, fit: fit, loading: opening == entry.id)
        }
        .buttonStyle(.pyPlain)
        .contextMenu { menu(entry) }
        .accessibilityLabel(entry.isVideo ? L("Video") : entry.isImage ? L("Photo") : entry.name)
        .accessibilityHint("Opens a full-screen preview")
    }

    @ViewBuilder private func menu(_ entry: AgentMediaEntry) -> some View {
        Button { open(entry, among: entry.isVisual ? visual : [entry]) } label: { Label("Open", systemImage: "arrow.up.left.and.arrow.down.right") }
        Button { share(entry) } label: { Label("Share or save…", systemImage: "square.and.arrow.up") }
        if entry.isImage {
            Button { copyImage(entry) } label: { Label("Copy", systemImage: "doc.on.doc") }
        }
    }

    private func open(_ entry: AgentMediaEntry, among group: [AgentMediaEntry]) {
        guard opening == nil else { return }
        opening = entry.id
        Task {
            defer { opening = nil }
            do {
                let store = AgentMediaStore.shared
                let first = try await store.file(entry, item: item, session: session)
                var urls: [URL] = []
                var index = 0
                for other in group {
                    if other.id == entry.id {
                        index = urls.count
                        urls.append(first)
                    } else if let url = try? await store.file(other, item: item, session: session) {
                        urls.append(url)
                    }
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                AgentMediaPresenter.preview(urls, at: index)
            } catch {
                feedback.error(error, key: "agent-media")
            }
        }
    }

    private func share(_ entry: AgentMediaEntry) {
        Task {
            do {
                let url = try await AgentMediaStore.shared.file(entry, item: item, session: session)
                AgentMediaPresenter.share([url])
            } catch {
                feedback.error(error, key: "agent-media")
            }
        }
    }

    private func copyImage(_ entry: AgentMediaEntry) {
        Task {
            do {
                let url = try await AgentMediaStore.shared.file(entry, item: item, session: session)
                if let image = UIImage(contentsOfFile: url.path) {
                    UIPasteboard.general.image = image
                    feedback.info(L("Image copied"))
                }
            } catch {
                feedback.error(error, key: "agent-media")
            }
        }
    }
}

struct AgentMediaThumb: View {
    let entry: AgentMediaEntry
    let item: String
    let session: String
    let size: CGSize
    var fit = false
    var loading = false
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: frame.width, height: frame.height)
                    .clipped()
                    .transition(.opacity)
            } else {
                MobileTheme.sunken
                if failed {
                    Image(systemName: entry.isVideo ? "film" : "photo").font(.system(size: 20)).foregroundStyle(MobileTheme.muted)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            if entry.isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            if loading {
                Color.black.opacity(0.35)
                ProgressView().tint(.white)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MobileTheme.line))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: entry.id) {
            if image == nil { image = AgentMediaStore.shared.cachedThumbnail(entry, item: item, session: session) }
            guard image == nil else { return }
            let loaded = await AgentMediaStore.shared.thumbnail(entry, item: item, session: session)
            image = loaded
            failed = loaded == nil
        }
    }

    private var frame: CGSize {
        guard fit, let image, image.size.width > 0, image.size.height > 0 else { return size }
        let ratio = image.size.width / image.size.height
        if ratio >= 1 { return CGSize(width: size.width, height: max(90, (size.width / ratio).rounded())) }
        return CGSize(width: max(90, (size.height * ratio).rounded()), height: size.height)
    }
}

struct AgentFileChip: View {
    let entry: AgentMediaEntry
    var loading = false
    var trailing = false
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(MobileTheme.accent.opacity(0.12))
                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: entry.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(MobileTheme.accent)
                    }
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name).mobileFont(size: 14, weight: .semibold).foregroundStyle(MobileTheme.ink).lineLimit(1).truncationMode(.middle)
                    Text(kind).mobileFont(size: 11).foregroundStyle(MobileTheme.muted)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(MobileTheme.muted)
            }
            .padding(.leading, 6).padding(.trailing, 12).padding(.vertical, 6)
            .frame(maxWidth: 260, alignment: .leading)
            .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MobileTheme.line))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.pyPlain)
        .accessibilityLabel(entry.name)
        .accessibilityHint("Opens the file")
    }

    private var kind: String {
        let ext = (entry.name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? L("File") : String(format: L("%@ file"), ext)
    }
}

struct AgentCameraPicker: UIViewControllerRepresentable {
    let done: (AgentAttachment?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeMedium
        picker.videoMaximumDuration = 60
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (AgentAttachment?) -> Void
        init(done: @escaping (AgentAttachment?) -> Void) { self.done = done }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL {
                Task { @MainActor in done(try? await AgentAttachmentLoader.video(at: url)) }
            } else if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.9) {
                done(AgentAttachmentLoader.image(data, name: "photo"))
            } else {
                done(nil)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}

struct AgentPickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("pick-\(UUID().uuidString).\(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return AgentPickedMovie(url: copy)
        }
    }
}
