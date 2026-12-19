import SwiftUI

struct ResolveConflictsSheet: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @AppStorage("claudeTarget.v2") private var target: ClaudeTarget = .app
    @AppStorage("claudeMode") private var mode: ClaudePermissionMode = .standard
    @AppStorage("agentFix.isolatedWorktree") private var isolate = true
    @State private var worktreePath: String?
    @AppStorage("agentFix.profile") private var profileID = ""
    @State private var launching = false
    @State private var push = true
    @State private var custom: String?
    @State private var folder: String?
    @State private var detecting = true
    @State private var error: String?

    private var files: [String] { model.conflicts?.files ?? [] }
    private var generated: String { ConflictPrompt.build(pr: pr, repo: model.ref.repo, files: files, push: push) }
    private var prompt: String { custom ?? generated }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(systemImage: "arrow.triangle.merge", color: .syCoral, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Resolve conflicts with agent").font(.syHeadline).foregroundStyle(Color.syText)
                    HStack(spacing: 6) {
                        Text(verbatim: "#\(pr.number)").foregroundStyle(Color.syDim).monospaced()
                        Text(pr.title).foregroundStyle(Color.syMuted).lineLimit(1)
                    }
                    .font(.syCallout)
                }
                Spacer()
                HStack(spacing: 6) {
                    BranchChip(name: pr.baseRefName)
                    Image(systemName: "arrow.left").font(.syCaption).foregroundStyle(Color.syDim)
                    BranchChip(name: pr.headRefName)
                }
            }
            fileList
            Toggle("Push when done", isOn: $push).toggleStyle(.checkbox)
            promptEditor
            ClaudeFolderRow(repo: model.ref.repo, folder: $folder, detecting: detecting, clone: CloneRoot.remote(fromPR: pr.url).map { CloneSource(remote: $0, isGitHub: model.provider.isGitHub) })
            ClaudeWorktreeRow(folder: folder, number: pr.number, target: target, isolate: $isolate, worktreePath: $worktreePath)
            if let error { Text(error).font(.syCaption).foregroundStyle(Color.syRed) }
            ClaudeLaunchRow(target: $target, mode: $mode, profileID: Binding(get: { ClaudeProfiles.shared.profile(id: profileID).map { p in ClaudeProfiles.shared.visible.contains(p) ? p.id : ClaudeProfiles.shared.activeID } ?? ClaudeProfiles.shared.activeID }, set: { profileID = $0 }), canLaunch: !launching && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (target == .copy || folder != nil), onLaunch: launch)
        }
        .padding(20)
        .frame(width: 780, height: 640)
        .glassSheetBackground()
        .onChange(of: push) { custom = nil }
        .onChange(of: files) { custom = nil }
        .task {
            folder = await LocalRepoStore.detect(model.ref.repo)
            detecting = false
        }
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(files.isEmpty ? "Conflicting files" : "Conflicting files (\(files.count))")
                    .font(.syCaption.weight(.semibold))
                    .foregroundStyle(Color.syMuted)
                Spacer()
                if model.conflicts == .checking { PYLoader(size: 12) }
            }
            PYScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if files.isEmpty {
                        Text(model.conflicts == .checking ? "Checking which files conflict…" : "File list unavailable. The agent finds the conflicts while merging.")
                            .font(.syCallout)
                            .foregroundStyle(Color.syDim)
                    }
                    ForEach(files, id: \.self) { f in
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.syCaption2).foregroundStyle(Color.syRed)
                            Text(f)
                                .font(.syCaption.monospaced())
                                .foregroundStyle(Color.sySky)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(maxHeight: 110)
            .glassCardOr(radius: 8)
        }
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Prompt").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                if custom != nil {
                    ChipView(text: "edited", color: .syAmber)
                    Button("Reset") { custom = nil }.buttonStyle(.link).font(.syCaption)
                }
                Spacer()
                Text("\(prompt.count)").font(.syCaption2.monospacedDigit()).foregroundStyle(Color.syDim)
            }
            TextEditor(text: Binding(get: { prompt }, set: { custom = $0 }))
                .font(.sy(size: 11.5, design: .monospaced))
                .foregroundStyle(Color.syText)
                .scrollContentBackground(.hidden)
                .padding(8)
                .glassCardOr(radius: 10, fill: .sySunken)
        }
    }

    private func launch() {
        launching = true
        error = nil
        Task {
            defer { launching = false }
            do {
                try await ClaudeLauncher.startForPR(app: app, prompt: prompt, folder: folder, isolate: isolate, worktreePath: worktreePath, pr: pr, repo: model.ref.repo, target: target, mode: mode, name: "Resolve conflicts PR #\(pr.number): \(pr.title)", profileID: ClaudeProfiles.shared.profile(id: profileID).flatMap { ClaudeProfiles.shared.visible.contains($0) ? $0.id : nil })
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
