import SwiftUI

/// The New task form in the Agents section, filled with the user's projects, accounts and models.
struct PipelineComposeView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let center = PipelineCenter.shared
        let projects = app.claude.projects.filter(\.exists).sorted { $0.lastActivity > $1.lastActivity }
        PipelineNewTaskView(
            projects: projects.map { .init(id: $0.path, name: $0.name) },
            accounts: ClaudeProfiles.shared.visible.map { .init(id: $0.id, name: $0.label) },
            models: AgentDefaults.shared.modelChoices,
            draft: center.draft ?? PipelineDraft(text: "", project: projects.first?.path ?? "", kind: .full, profileID: ClaudeProfiles.shared.activeID),
            onStart: { await center.create($0) },
            onCancel: { center.composing = false }
        )
        // The form keeps its own state: a new draft, or projects that finished loading, start it afresh.
        .id("\(center.draft?.ticket ?? "")-\(projects.isEmpty)")
    }
}
