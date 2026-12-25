import SwiftUI

struct FilesTab: View {
    @Bindable var model: PRDetailModel
    @Environment(AppModel.self) private var app
    @AppStorage("pr.files.showList") private var showList = true
    @State private var filter = ""
    @State private var navigator = DiffNavigator()
    @State private var splitFits = false
    @State private var focus = FileFocus()
    @State private var cache = DiffRowsCache()
    @AppStorage(DiffPrefs.wrapKey) private var wrap = true
    @AppStorage(DiffPrefs.splitKey) private var split = false
    @AppStorage(DiffPrefs.filesWidthKey) private var listWidth: Double = 260
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var glass: Bool { PRGlass.isOn(reduceTransparency) }

    var body: some View {
        Group {
            if model.filesLoaded {
                HStack(spacing: 0) {
                    if showList {
                        HStack(spacing: 0) {
                            FileListPane(model: model, focus: focus, filter: $filter, files: visibleFiles).frame(width: CGFloat(listWidth)).surface(.list)
                            ColumnResizeHandle(width: $listWidth, range: 200...420, edge: .leading, reset: 260)
                        }
                    }
                    VStack(spacing: 0) {
                        reviewBar
                        if let e = model.filesError {
                            diffNotice(icon: "exclamationmark.triangle.fill", color: .syAmber, text: "Couldn’t refresh the diff — it may be out of date", help: e, action: "Retry") {
                                Task { await model.loadFiles(force: true) }
                            }
                        }
                        if model.hiddenThreadCount > 0, let pr = model.pr {
                            diffNotice(icon: "text.bubble", color: .sySky, text: "Showing the first \(pr.reviewThreads.nodes.count) review threads — \(model.hiddenThreadCount) more are only on the web", help: nil, action: "Open in browser") {
                                openInBrowser(pr.url + "/files")
                            }
                        }
                        if model.diffScope == .sinceReview { interdiffBanner }
                        DiffRefreshHost(model: model) { diff }
                            .overlay {
                                if model.displayedFiles.isEmpty, !(model.diffScope == .sinceReview && model.interdiffLoading) {
                                    ListEmptyNote(title: model.diffScope == .sinceReview ? "No changes since your review" : "No files changed", message: model.diffScope == .sinceReview ? "Switch to All changes to see the whole diff." : "This pull request doesn’t change any files.")
                                } else if visibleFiles.isEmpty {
                                    ListEmptyNote(title: "No files match", message: "No changed file matches the filter.", filter: filter) { filter = "" }
                                }
                            }
                    }
                    .background(GeometryReader { g in
                        Color.clear
                            .onAppear { measure(g.size.width) }
                            .onChange(of: g.size.width) { _, w in measure(w) }
                    })
                }
            } else if let e = model.filesError {
                ErrorStateView(title: "Couldn’t load the changed files", message: e) { Task { await model.loadFiles(force: true) } }
            } else {
                LoadingView()
            }
        }
        .task { await model.loadFiles() }
    }

    private var splitAvailable: Bool { splitFits }

    private func measure(_ width: CGFloat) {
        let fits = width >= DiffPrefs.splitMinWidth - (splitFits ? 40 : 0)
        if fits != splitFits { splitFits = fits }
    }
    private var splitActive: Bool { split && splitAvailable }

    private var reviewOptions: DiffReviewOptions {
        DiffReviewOptions(wrap: wrap, split: splitActive, splitAvailable: splitAvailable) { key in perform(key) }
    }

    private var blameAction: ((DiffFile) -> Void)? {
        guard model.features.blame, let head = model.filesOid ?? model.pr?.headRefOid else { return nil }
        let app = app
        let repo = model.ref.repo
        return { file in app.openCode(repo, ref: head, path: file.id, blame: true) }
    }

    private var visibleFiles: [DiffFile] {
        filter.isEmpty ? model.displayedFiles : model.displayedFiles.filter { $0.id.localizedCaseInsensitiveContains(filter) }
    }

    private var currentFile: String? {
        if let id = navigator.currentGroupID(), id.hasPrefix("h:") { return String(id.dropFirst(2)) }
        return visibleFiles.first?.id
    }

    @discardableResult
    private func perform(_ key: String) -> Bool {
        switch key {
        case "n": stepFile(1)
        case "p": stepFile(-1)
        case "]": navigator.jumpHunk(1)
        case "[": navigator.jumpHunk(-1)
        case "c": navigator.jumpThread(1)
        case "C": navigator.jumpThread(-1)
        case "v":
            guard model.features.viewedFiles, let path = currentFile else { return false }
            let markingViewed = !model.viewedPaths.contains(path)
            Task { await model.toggleViewed(path, scroll: !markingViewed) }
            if markingViewed { stepFile(1) }
        case "w": wrap.toggle()
        case "s":
            guard splitAvailable else { return false }
            split = !splitActive
        default: return false
        }
        return true
    }

    private func stepFile(_ step: Int) {
        let files = visibleFiles
        guard !files.isEmpty else { return }
        let index = currentFile.flatMap { current in files.firstIndex { $0.id == current } }
        let path = files[index.map { min(max($0 + step, 0), files.count - 1) } ?? 0].id
        navigator.scroll(to: "h:" + path)
        model.revealFile(path)
    }

    private func diffNotice(icon: String, color: Color, text: String, help: String?, action: String, run: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).foregroundStyle(Color.syText).lineLimit(2)
            Spacer(minLength: 8)
            Button(action, action: run).prGlassSecondary().controlSize(.small)
        }
        .font(.syCallout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .unlessGlass(glass) { $0.background(color.opacity(0.08)).overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) } }
        .modifier(GlassInsetBanner(color: color, on: glass))
        .help(help ?? "")
    }

    private var reviewBar: some View {
        HStack(spacing: 10) {
            Button { withAnimation(Motion.quick) { showList.toggle() } } label: {
                Image(systemName: "sidebar.left").frame(width: 22, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(showList ? "Hide file list" : "Show file list")
            .accessibilityLabel(showList ? "Hide file list" : "Show file list")
            navGroup("File") {
                navButton("chevron.up", "Previous file", key: "P") { perform("p") }
                navButton("chevron.down", "Next file", key: "N") { perform("n") }
            }
            navGroup("Change") {
                navButton("chevron.up", "Previous change", key: "[") { perform("[") }
                navButton("chevron.down", "Next change", key: "]") { perform("]") }
            }
            if model.pr?.reviewThreads.nodes.contains(where: { !$0.isOutdated }) == true {
                navGroup("Comment") {
                    navButton("chevron.up", "Previous comment", key: "⇧C") { perform("C") }
                    navButton("chevron.down", "Next comment", key: "C") { perform("c") }
                }
            }
            if let reviewed = model.lastReviewed, glass {
                GlassSegmented(selection: $model.diffScope, options: [(DiffScope.all, "All changes"), (DiffScope.sinceReview, sinceTitle(reviewed))], height: 24)
                    .fixedSize()
                    .help("Show only what changed since your last review")
                    .accessibilityLabel("Changes to show")
            } else if let reviewed = model.lastReviewed {
                Picker("Changes", selection: $model.diffScope) {
                    Text("All changes").tag(DiffScope.all)
                    Text(sinceTitle(reviewed)).tag(DiffScope.sinceReview)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Show only what changed since your last review")
                .accessibilityLabel("Changes to show")
            }
            Spacer()
            Toggle("Wrap lines", isOn: $wrap)
                .toggleStyle(.checkbox)
                .help("Wrap long lines (W)")
                .accessibilityLabel("Wrap lines")
            Group {
                if glass {
                    GlassSegmented(selection: Binding(get: { splitActive }, set: { split = $0 }), options: [(false, "Unified"), (true, "Split")], height: 24)
                        .fixedSize()
                        .opacity(splitAvailable ? 1 : 0.5)
                } else {
                    Picker("Diff layout", selection: Binding(get: { splitActive }, set: { split = $0 })) {
                        Text("Unified").tag(false)
                        Text("Split").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .disabled(!splitAvailable)
            .help(splitAvailable ? "Unified or side-by-side diff (S)" : "Widen the window to use split view")
            .accessibilityLabel("Diff layout")
        }
        .font(.syCaption)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(minHeight: 28)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) }
    }

    private func navGroup<Content: View>(_ title: String, @ViewBuilder _ buttons: () -> Content) -> some View {
        HStack(spacing: 0) {
            Text(title).foregroundStyle(Color.syMuted).padding(.trailing, 2)
            buttons()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func sinceTitle(_ r: ReviewedCommit) -> String {
        guard let n = r.commitsSince else { return "Since your review" }
        return n == 1 ? "Since your review · 1 commit" : "Since your review · \(n) commits"
    }

    @ViewBuilder
    private var interdiffBanner: some View {
        let text: String? = {
            if model.interdiffLoading { return "Comparing with the commit you reviewed…" }
            if let e = model.interdiffError { return "Couldn’t load changes since your review: \(e)" }
            if model.interdiffRebased { return "The branch was rebased or force-pushed after your review, so this can include changes from \(model.pr?.baseRefName ?? "the base branch")." }
            if model.interdiffFiles.isEmpty { return "No file changes since your review" }
            return nil
        }()
        if let text {
            HStack(spacing: 8) {
                Image(systemName: model.interdiffError == nil ? "info.circle" : "exclamationmark.triangle")
                    .foregroundStyle(model.interdiffError == nil ? Color.syMuted : Color.syAmber)
                    .accessibilityHidden(true)
                Text(text).font(.syCaption).foregroundStyle(Color.syMuted)
                Spacer()
                if model.interdiffError != nil {
                    Button("Retry") { Task { await model.loadInterdiff(force: true) } }.prGlassSecondary().controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .unlessGlass(glass) { $0.background(Color.syAmber.opacity(Tint.banner)).overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) } }
            .modifier(GlassInsetBanner(color: .syAmber, on: glass))
        } else {
            Text("Read-only: comments are hidden while comparing with your last review. Switch to All changes to comment.")
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) }
        }
    }

    private func navButton(_ symbol: String, _ title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("\(title) (\(key))")
        .accessibilityLabel(title)
    }

    private var diff: some View {
        let flat = model.flatRows(filter: filter)
        let key = "\(model.flatCacheKey)|\(splitActive)|\(wrap)|\(splitAvailable)|\(model.filesOid ?? "")"
        if key != cache.key {
            let built = tableRows(flat, split: splitActive)
            cache.key = key
            cache.version += 1
            cache.rows = built.rows
            cache.fileOf = built.fileOf
        }
        let fileOf = cache.fileOf
        let focus = focus
        return DiffTableView(
            rows: cache.rows,
            version: cache.version,
            scrollTarget: model.scrollTarget.map { "h:" + $0 },
            scrollToken: model.scrollToken,
            active: model.tab == .files,
            wrap: wrap,
            navigator: navigator,
            onTopGroup: { id in focus.current = id.flatMap { $0.hasPrefix("h:") ? String($0.dropFirst(2)) : nil } },
            onKey: { perform($0) },
            onComment: { id, line in
                guard model.diffScope == .all, let path = fileOf[id], let n = line.anchorLine else { return }
                let anchor = DiffAnchor(path: path, line: n, side: line.anchorSide)
                if model.composer == anchor { return }
                if let open = model.composer, open != anchor, !model.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    app.showToast("Finish or cancel the comment on line \(open.line) first", isError: true)
                    model.scrollTarget = open.path
                    model.scrollToken += 1
                    return
                }
                model.composerDraft = ""
                model.composer = anchor
            }
        )
    }

    private func tableRows(_ flat: [FlatDiffRow], split: Bool) -> (rows: [DiffTableRow], fileOf: [String: String]) {
        var rows: [DiffTableRow] = []
        rows.reserveCapacity(flat.count)
        var fileOf: [String: String] = [:]
        var ext = ""
        var segmentFile: DiffFile?
        var segment: [(line: DiffLine, extras: [FlatDiffRow])] = []
        let options = reviewOptions

        func appendExtra(_ row: FlatDiffRow) {
            guard case .row(let file, let r) = row else { return }
            rows.append(.view(id: row.id, group: false) { AnyView(rowView(r, file: file)) })
        }

        func flush() {
            defer { segment = [] }
            guard let file = segmentFile, !segment.isEmpty else { return }
            let extras = Dictionary(segment.map { ($0.line.id, $0.extras) }, uniquingKeysWith: { a, _ in a })
            for pair in DiffSplit.pair(segment.map(\.line)) {
                switch pair {
                case .full(let line):
                    let id = "r:" + file.id + ":l\(line.id)"
                    fileOf[id] = file.id
                    rows.append(.line(id: id, line: line, commentable: true, ext: ext))
                    extras[line.id]?.forEach(appendExtra)
                case .pair(let left, let right):
                    let id = "s:" + file.id + ":\(left?.id ?? -1):\(right?.id ?? -1)"
                    fileOf[id] = file.id
                    rows.append(.split(id: id, left: left, right: right, commentable: true, ext: ext))
                    if let left { extras[left.id]?.forEach(appendExtra) }
                    if let right, right.id != left?.id { extras[right.id]?.forEach(appendExtra) }
                }
            }
        }

        for row in flat {
            switch row {
            case .header(let file):
                flush()
                ext = file.syntaxExt
                rows.append(.view(id: row.id, group: true) { AnyView(FileHeader(model: model, file: file, showList: $showList, review: options, onBlame: blameAction)) })
            case .row(let file, let r):
                if case .line(let line) = r {
                    if split {
                        if segmentFile?.id != file.id {
                            flush()
                            segmentFile = file
                        }
                        segment.append((line, []))
                    } else {
                        fileOf[row.id] = file.id
                        rows.append(.line(id: row.id, line: line, commentable: true, ext: ext))
                    }
                } else if split, segmentFile?.id == file.id, !segment.isEmpty {
                    segment[segment.count - 1].extras.append(row)
                } else {
                    flush()
                    appendExtra(row)
                }
            }
        }
        flush()
        return (rows, fileOf)
    }

    @ViewBuilder
    private func rowView(_ row: DiffRow, file: DiffFile) -> some View {
        switch row {
        case .line(let line):
            DiffLineView(line: line) {
                guard model.diffScope == .all, let n = line.anchorLine else { return }
                model.composer = DiffAnchor(path: file.id, line: n, side: line.anchorSide)
            }
            .equatable()
        case .thread(let t):
            InlineThreadView(model: model, thread: t)
        case .pending(let p):
            PendingCommentView(model: model, comment: p)
        case .composer(let anchor):
            InlineComposer(model: model, anchor: anchor)
        case .note(let text):
            Text(text).font(.syCaption).foregroundStyle(Color.syMuted).padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}

@Observable
final class FileFocus {
    var current: String?
}

final class DiffRowsCache {
    var key = ""
    var version = 0
    var rows: [DiffTableRow] = []
    var fileOf: [String: String] = [:]
}

private struct DiffRefreshHost<Content: View>: View {
    let model: PRDetailModel
    @ViewBuilder let content: Content

    var body: some View {
        content
            .liveRefresh(updated: model.lastUpdated, refreshing: model.loading, footer: false, button: false) { await model.load(full: true) }
    }
}

private struct FileListPane: View {
    @Bindable var model: PRDetailModel
    let focus: FileFocus
    @Binding var filter: String
    let files: [DiffFile]
    @Environment(AppModel.self) private var app
    @AppStorage(DiffPrefs.filesTreeKey) private var tree = false
    @State private var mineOnly = false
    @State private var mine: Set<String> = []
    @State private var allViewedMoment = false

    private var mineKey: String {
        let owners: String
        switch model.codeOwners {
        case .loaded(let c): owners = c.path
        default: owners = "-"
        }
        return "\(app.user?.login ?? "")|\(owners)|\(model.filesOid ?? "")|\(model.displayedFiles.count)"
    }

    private func computeMine() {
        guard let me = app.user?.login.lowercased(), let summary = model.ownership else {
            mine = []
            return
        }
        mine = Set(summary.groups.filter { $0.owners.contains { $0.handle.lowercased() == me } }.flatMap(\.files))
    }

    private var shown: [DiffFile] {
        mineOnly ? files.filter { mine.contains($0.id) } : files
    }

    private var folders: [(dir: String, files: [DiffFile])] {
        var order: [String] = []
        var map: [String: [DiffFile]] = [:]
        for f in shown {
            let dir = (f.id as NSString).deletingLastPathComponent
            if map[dir] == nil { order.append(dir) }
            map[dir, default: []].append(f)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    var body: some View {
        let total = model.displayedFiles.count
        let viewed = model.viewedPaths.intersection(model.displayedFiles.map(\.id)).count
        let ownMine = mine
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    TextField("Filter files", text: $filter).textFieldStyle(.roundedBorder).controlSize(.small)
                    Button { tree.toggle() } label: {
                        Image(systemName: tree ? "folder" : "list.bullet").frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("t", modifiers: .option)
                    .help(tree ? "Show as a flat list (⌥T)" : "Group by folder (⌥T)")
                    .accessibilityLabel(tree ? "Show as a flat list" : "Group by folder")
                }
                HStack(spacing: 6) {
                    if model.features.viewedFiles, total > 0, viewed == total {
                        CompletionMark(size: 12, color: .ghGreen, play: allViewedMoment)
                        Text(total == 1 ? "Viewed" : "All \(total) viewed")
                            .font(.syCaption.weight(.medium))
                            .foregroundStyle(Color.syText)
                            .fixedSize()
                        Spacer(minLength: 4)
                        if model.pr?.isOpen == true, model.pr?.viewerDidAuthor == false {
                            Button("Review…") { model.reviewNudge += 1 }
                                .buttonStyle(.link)
                                .font(.syCaption.weight(.semibold))
                                .help("Write your review (⇧⌘R)")
                                .transition(.opacity)
                        }
                    } else if model.features.viewedFiles {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.syLineStrong)
                                Capsule().fill(Color.syAccent).frame(width: total > 0 ? geo.size.width * CGFloat(viewed) / CGFloat(total) : 0)
                            }
                        }
                        .frame(height: 4)
                        .animation(Motion.settle, value: viewed)
                        Text("\(viewed)/\(total) viewed")
                            .countTransition(viewed)
                            .font(.syCaption.monospacedDigit())
                            .foregroundStyle(Color.syMuted)
                            .fixedSize()
                    } else {
                        Text(plural(total, "file", "files"))
                            .font(.syCaption.monospacedDigit())
                            .foregroundStyle(Color.syMuted)
                            .fixedSize()
                        Spacer(minLength: 0)
                    }
                    if !ownMine.isEmpty {
                        Button { mineOnly.toggle() } label: {
                            StatusChip(text: "Mine \(ownMine.count)", icon: "person.crop.circle", color: mineOnly ? .syAccentFill : .syMuted)
                        }
                        .buttonStyle(PYPress())
                        .help(mineOnly ? "Show all files" : "Show only files you own (CODEOWNERS)")
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(model.features.viewedFiles ? "\(viewed) of \(total) files viewed" : plural(total, "file", "files"))
                .animation(Motion.settle, value: total > 0 && viewed == total)
                .onChange(of: total > 0 && viewed == total) { was, now in allViewedMoment = !was && now }
            }
            .padding(8)
            List(selection: Binding(get: { focus.current ?? model.scrollTarget }, set: { p in if let p { model.revealFile(p) } })) {
                if tree {
                    ForEach(folders, id: \.dir) { folder in
                        Section {
                            ForEach(folder.files) { row($0, showDir: false) }
                        } header: {
                            Text(folder.dir.isEmpty ? "/" : folder.dir)
                                .font(.syCaption.monospaced())
                                .foregroundStyle(Color.syMuted)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .help(folder.dir)
                        }
                    }
                } else {
                    ForEach(shown) { row($0, showDir: true) }
                }
            }
            .listStyle(.inset)
            .surface(.list)
            .onChange(of: mineKey, initial: true) { computeMine() }
            .overlay {
                if shown.isEmpty {
                    ListEmptyNote(title: model.displayedFiles.isEmpty ? "No files" : "No files match", compact: true)
                }
            }
        }
    }

    private func row(_ f: DiffFile, showDir: Bool) -> some View {
        HStack(spacing: 6) {
            Text(f.statusLetter)
                .font(.syCaption2.weight(.semibold).monospaced())
                .foregroundStyle(statusColor(f.status))
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 0) {
                Text((f.id as NSString).lastPathComponent).font(.syBody).lineLimit(1)
                if showDir {
                    Text((f.id as NSString).deletingLastPathComponent).font(.syCaption2).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 2)
            if model.threadCount(f.id) > 0 {
                Image(systemName: "text.bubble").font(.syCaption2).foregroundStyle(Color.syMuted).accessibilityLabel("Has comments")
            }
            if model.viewedPaths.contains(f.id) {
                Image(systemName: "checkmark.circle.fill").font(.syCaption).foregroundStyle(Color.ghGreen).accessibilityLabel("Viewed")
            } else {
                DiffStat(additions: f.additions, deletions: f.deletions).font(.syCaption2)
            }
        }
        .help(f.id)
        .rowAppear(f.id, model.fileRows)
        .tag(f.id)
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "added": return .ghGreen
        case "removed": return .ghRed
        case "renamed": return .ghPurple
        default: return .ghYellow
        }
    }
}

struct DiffReviewOptions {
    var wrap: Bool
    var split: Bool
    var splitAvailable: Bool
    var perform: (String) -> Void
}

struct FileHeader: View {
    @Bindable var model: PRDetailModel
    let file: DiffFile
    @Binding var showList: Bool
    var review: DiffReviewOptions?
    var onBlame: ((DiffFile) -> Void)?

    var body: some View {
        let collapsed = model.collapsed.contains(file.id)
        let viewed = model.viewedPaths.contains(file.id)
        HStack(spacing: 8) {
            Button {
                if collapsed { model.collapsed.remove(file.id) } else { model.collapsed.insert(file.id) }
            } label: {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down").frame(width: 12)
            }
            .buttonStyle(PYPress())
            .help(collapsed ? "Expand file" : "Collapse file")
            .accessibilityLabel(collapsed ? "Expand file" : "Collapse file")
            Group {
                if let prev = file.previousFilename {
                    Text("\(prev) → \(file.id)")
                } else {
                    Text(file.id)
                }
            }
            .font(.syCallout.monospaced().weight(.medium))
            .lineLimit(1)
            .truncationMode(.head)
            .textSelection(.enabled)
            DiffStat(additions: file.additions, deletions: file.deletions)
            if let owners = model.ownership?.owners(of: file.id), !owners.isEmpty {
                let approved = owners.contains { $0.status == .approved }
                Label(owners.prefix(2).map { "@" + $0.handle }.joined(separator: ", ") + (owners.count > 2 ? " +\(owners.count - 2)" : ""), systemImage: approved ? "checkmark.seal.fill" : "person.2")
                    .font(.syCaption)
                    .foregroundStyle(approved ? Color.ghGreen : Color.syMuted)
                    .lineLimit(1)
                    .help("Code owners: " + owners.map { "@" + $0.handle }.joined(separator: ", ") + (approved ? " · approved" : ""))
                    .accessibilityLabel("Code owners " + owners.map(\.handle).joined(separator: ", "))
            }
            Spacer()
            if model.api != nil, model.diffScope != .sinceReview, file.hasPatch, file.status != "removed" {
                if model.expandingFiles.contains(file.id) {
                    PYLoader(size: 12, label: "Loading the full file")
                } else if model.expandedFiles[file.id] != nil {
                    Button("Show changes only") { model.collapseFile(file.id) }
                        .buttonStyle(.link)
                        .font(.syCaption)
                } else {
                    Button { Task { await model.expandFile(file) } } label: {
                        Label("Full file", systemImage: "arrow.up.and.down.text.horizontal")
                    }
                    .buttonStyle(.borderless)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .help("Show the whole file with the changes in place")
                }
            }
            if model.features.viewedFiles {
                Toggle("Viewed", isOn: Binding(get: { viewed }, set: { _ in Task { await model.toggleViewed(file.id) } }))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help(review == nil ? "Mark file as viewed" : "Mark file as viewed (V)")
            }
            Menu {
                Button("Copy Path") { copyToPasteboard(file.id) }
                if file.status != "removed", let onBlame {
                    Button("Blame") { onBlame(file) }
                }
                Button(showList ? "Hide file list" : "Show file list") { showList.toggle() }
                Button("Collapse All") { model.collapsed = Set(model.files.map(\.id)) }
                Button("Expand All") { model.collapsed = [] }
                if let review {
                    Divider()
                    Button("Next File (N)") { review.perform("n") }
                    Button("Previous File (P)") { review.perform("p") }
                    Button("Next Hunk (])") { review.perform("]") }
                    Button("Previous Hunk ([)") { review.perform("[") }
                    if model.features.viewedFiles {
                        Button(viewed ? "Mark as not viewed (V)" : "Mark as viewed (V)") { Task { await model.toggleViewed(file.id) } }
                    }
                    Divider()
                    Toggle("Wrap Lines (W)", isOn: Binding(get: { review.wrap }, set: { _ in review.perform("w") }))
                    Toggle("Split View (S)", isOn: Binding(get: { review.split }, set: { _ in review.perform("s") }))
                        .disabled(!review.splitAvailable)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .modifier(FileHeaderBackground())
        .padding(.top, 8)
    }
}

struct DiffLineView: View, Equatable {
    let line: DiffLine
    var onComment: (() -> Void)?

    private static var font: Font { .sy(size: 12, design: .monospaced) }
    private static let addBG = Color.syAddBG
    private static let delBG = Color.syDelBG
    private static let hunkBG = Color(nsColor: .syHunkBG)

    static func == (a: DiffLineView, b: DiffLineView) -> Bool {
        a.line.id == b.line.id && a.line.text == b.line.text && a.line.kind == b.line.kind && (a.onComment == nil) == (b.onComment == nil)
    }

    var body: some View {
        if line.kind == .hunk {
            Text(line.text)
                .font(Self.font)
                .foregroundStyle(Color.syMuted)
                .padding(.leading, TextZoom.shared.size(104))
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Self.hunkBG)
        } else {
            HStack(alignment: .top, spacing: 0) {
                Rectangle()
                    .fill(line.kind == .add ? Color.syGreen : line.kind == .del ? Color.syRed : Color.clear)
                    .frame(width: 3)
                Text(gutterText)
                    .foregroundStyle(Color(nsColor: .syGutter))
                    .frame(width: TextZoom.shared.size(105), alignment: .trailing)
                    .onTapGesture { if line.commentable { onComment?() } }
                Text(sign + line.text)
                    .foregroundStyle(line.kind == .meta ? .secondary : .primary)
                    .padding(.leading, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(Self.font)
            .background(background)
        }
    }

    private var gutterText: String {
        let o = line.oldLine.map(String.init) ?? ""
        let n = line.newLine.map(String.init) ?? ""
        let pad = { (s: String) in String(repeating: " ", count: max(0, 5 - s.count)) + s }
        return pad(o) + " " + pad(n) + (line.commentable && onComment != nil ? " +" : "  ")
    }

    private var sign: String {
        switch line.kind {
        case .add: return "+"
        case .del: return "-"
        case .context: return " "
        default: return ""
        }
    }

    private var background: Color {
        switch line.kind {
        case .add: return Self.addBG
        case .del: return Self.delBG
        default: return .clear
        }
    }
}

struct InlineThreadView: View {
    @Bindable var model: PRDetailModel
    let thread: ReviewThread
    @State private var expanded: Bool?

    private var replying: Bool { model.replyDrafts[thread.id] != nil }
    private var reply: Binding<String> {
        Binding(get: { model.replyDrafts[thread.id] ?? "" }, set: { model.replyDrafts[thread.id] = $0 })
    }

    var body: some View {
        let open = expanded ?? !thread.isResolved
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { expanded = !open } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right").frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .help(open ? "Collapse thread" : "Expand thread")
                .accessibilityLabel(open ? "Collapse thread" : "Expand thread")
                Image(systemName: "text.bubble")
                Text(plural(thread.comments.nodes.count, "comment", "comments")).font(.syCaption)
                if thread.isOutdated { Text("outdated").font(.syCaption2).foregroundStyle(Color.syMuted) }
                if thread.isResolved { Text("resolved").font(.syCaption2).foregroundStyle(Color.ghGreen) }
                Spacer()
                if thread.isResolved, thread.viewerCanUnresolve {
                    Button("Unresolve") { Task { await model.setResolved(thread.id, false) } }.prGlassSecondary().controlSize(.small)
                } else if !thread.isResolved, thread.viewerCanResolve {
                    Button("Resolve") { Task { await model.setResolved(thread.id, true) } }.prGlassSecondary().controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                    ForEach(thread.comments.nodes) { c in
                        HStack(alignment: .top, spacing: 8) {
                            Avatar(url: c.author?.avatarUrl, size: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(c.author?.login ?? "ghost").fontWeight(.semibold)
                                    Text("· \(Fmt.rel(c.createdAt))").foregroundStyle(Color.syMuted)
                                }
                                .font(.syCaption)
                                MarkdownView(text: c.body, baseStyle: .callout)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    if thread.viewerCanReply {
                        Divider()
                        if replying {
                            VStack(alignment: .trailing, spacing: 6) {
                                ComposerBox(text: reply, placeholder: "Reply", minHeight: 50).frame(maxHeight: 120)
                                HStack {
                                    Button("Cancel") { model.replyDrafts[thread.id] = nil }
                                    if !thread.isResolved, thread.viewerCanResolve {
                                        Button("Reply and resolve") {
                                            let body = reply.wrappedValue
                                            Task {
                                                if await model.reply(thread.id, body: body) {
                                                    model.replyDrafts[thread.id] = nil
                                                    await model.setResolved(thread.id, true)
                                                }
                                            }
                                        }
                                        .disabled(reply.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
                                    }
                                    Button("Reply") {
                                        let body = reply.wrappedValue
                                        Task { if await model.reply(thread.id, body: body) { model.replyDrafts[thread.id] = nil } }
                                    }
                                    .prGlassPrimary()
                                    .buttonStyle(.borderedProminent)
                                    .keyboardShortcut(.return, modifiers: .command)
                                    .disabled(reply.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
                                }
                                .prGlassSecondary()
                                .controlSize(.small)
                            }
                            .padding(8)
                        } else {
                            Button("Reply…") { model.replyDrafts[thread.id] = "" }
                                .buttonStyle(.borderless)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                    }
                }
            }
        }
        .font(.syCallout)
        .prGlassCard(radius: 12, fallback: .syRaised, fallbackRadius: 10)
        .padding(.horizontal, 12)
        .padding(.leading, 96)
        .padding(.vertical, 6)
        .frame(maxWidth: 900, alignment: .leading)
    }
}

struct PendingCommentView: View {
    let model: PRDetailModel
    let comment: PendingComment
    @Environment(AppModel.self) private var app
    @State private var confirmDelete = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("pending").font(.syCaption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(Color.ghYellow.opacity(0.25)))
            MarkdownView(text: comment.body, baseStyle: .callout)
            Spacer()
            Button(action: edit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit pending comment")
            .accessibilityLabel("Edit pending comment")
            Button {
                confirmDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete pending comment")
            .accessibilityLabel("Delete pending comment")
            .confirmationDialog("Delete this pending comment?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { model.pending.removeAll { $0.id == comment.id } }
                Button("Cancel", role: .cancel) {}
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.ghYellow.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.ghYellow.opacity(0.4)))
        .padding(.horizontal, 12)
        .padding(.leading, 96)
        .padding(.vertical, 6)
        .frame(maxWidth: 900, alignment: .leading)
    }
}

extension PendingCommentView {
    fileprivate func edit() {
        let anchor = DiffAnchor(path: comment.path, line: comment.line, side: comment.side)
        if let open = model.composer, !model.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            app.showToast("Finish or cancel the comment on line \(open.line) first", isError: true)
            return
        }
        model.pending.removeAll { $0.id == comment.id }
        model.composerDraft = comment.body
        model.composer = anchor
    }
}

struct InlineComposer: View {
    @Bindable var model: PRDetailModel
    let anchor: DiffAnchor
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var focused: Bool
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ComposerBox(text: $model.composerDraft, placeholder: "Comment on line \(anchor.line) (Markdown)", minHeight: 70)
                .frame(maxHeight: 160)
                .focused($focused)
            HStack {
                Button("Cancel") {
                    if empty { cancel() } else { confirmDiscard = true }
                }
                .keyboardShortcut(.cancelAction)
                .confirmationDialog("Discard this comment?", isPresented: $confirmDiscard) {
                    Button("Discard", role: .destructive) { cancel() }
                    Button("Keep editing", role: .cancel) {}
                }
                Spacer()
                if anchor.side == "RIGHT", let original = suggestionSource {
                    Button("Suggest change") { insertSuggestion(original) }
                        .keyboardShortcut("g", modifiers: .command)
                        .help("Insert a suggestion block GitHub can apply (⌘G)")
                }
                Button("Add to review") { submit(immediately: false) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(empty)
                    .help("Save as pending and submit with the review")
                Button("Add single comment") { submit(immediately: true) }
                    .prGlassPrimary()
                    .buttonStyle(.borderedProminent)
                    .disabled(empty || model.busy)
            }
            .prGlassSecondary()
            .controlSize(.small)
        }
        .padding(10)
        .prGlassCard(radius: 12, fallback: .syRaised)
        .overlay(RoundedRectangle(cornerRadius: PRGlass.isOn(reduceTransparency) ? 12 : 10, style: PRGlass.isOn(reduceTransparency) ? .continuous : .circular).strokeBorder(Color.syAccent.opacity(0.5)))
        .padding(.horizontal, 12)
        .padding(.leading, 96)
        .padding(.vertical, 6)
        .frame(maxWidth: 900, alignment: .leading)
        .onAppear { focused = true }
    }

    private var empty: Bool { model.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var suggestionSource: String? {
        let lines = model.expandedFiles[anchor.path] ?? model.files.first { $0.id == anchor.path }?.lines ?? []
        return lines.first { $0.newLine == anchor.line && $0.kind != .del }?.text
    }

    private func insertSuggestion(_ original: String) {
        let block = "```suggestion\n\(original)\n```"
        let current = model.composerDraft
        model.composerDraft = current.isEmpty ? block : current + "\n\n" + block
    }

    private func cancel() {
        model.composerDraft = ""
        model.composer = nil
    }

    private func submit(immediately: Bool) {
        let body = model.composerDraft
        Task { _ = await model.addInline(anchor, body: body, immediately: immediately) }
    }
}

/// Notice/banner above the diff: full-bleed strip with glass off; under glass an inset rounded
/// tinted banner (design rules: no full-bleed strips).
private struct GlassInsetBanner: ViewModifier {
    let color: Color
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content
                .prGlassBanner(color, radius: 10)
                .padding(.horizontal, 10)
                .padding(.top, 6)
        } else {
            content
        }
    }
}

/// Per-file header in the diff (pinned while its file scrolls). Glass off: bar material /
/// raised fill with hairlines as before. Under glass: an opaque, flat lift of the content
/// layer colour (it floats over scrolling diff lines, so it must stay opaque but cheap).
private struct FileHeaderBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            let dark = scheme == .dark
            content
                .background {
                    ZStack {
                        GlassChrome.contentColor(dark: dark)
                        Color.syText.opacity(dark ? 0.05 : 0.04)
                    }
                }
                .overlay(alignment: .bottom) { Rectangle().fill(PRGlass.cardRing(dark: dark)).frame(height: 0.5) }
                .overlay(alignment: .top) { Rectangle().fill(PRGlass.cardRing(dark: dark)).frame(height: 0.5) }
        } else {
            content
                .background(Theme.isBrand ? AnyShapeStyle(Color.syRaised) : AnyShapeStyle(.bar))
                .overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) }
                .overlay(alignment: .top) { Rectangle().fill(Color.syLine).frame(height: 1) }
        }
    }
}
