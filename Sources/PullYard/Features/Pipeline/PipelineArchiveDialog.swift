import SwiftUI

/// What the user is asked before a task or a session is archived.
struct PipelineArchiveRequest {
    enum Place { case list, task, sessions }
    enum Subject {
        case task(UUID)
        case session(ClaudeSessionInfo)
    }

    let subject: Subject
    let title: String
    /// An agent works on it right now.
    let stopping: Bool
    let left: PipelineLeftovers
    /// Where it was asked for, so that only one view shows the question.
    let place: Place
}

extension View {
    func pipelineArchiveDialog(_ center: PipelineCenter, place: PipelineArchiveRequest.Place) -> some View {
        let request = center.archiveRequest.flatMap { $0.place == place ? $0 : nil }
        return confirmationDialog(
            "\(request?.stopping == true ? "Stop and archive" : "Archive") “\(request?.title ?? "")”?",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { center.archiveRequest = nil } }),
            presenting: request
        ) { request in
            if request.left.asksAboutCode {
                Button("Archive and Keep Code") { center.archive(request, keepCode: true) }
                Button("Delete Code Too", role: .destructive) { center.archive(request, keepCode: false) }
            } else {
                Button(request.stopping ? "Stop and Archive" : "Archive", role: .destructive) { center.archive(request, keepCode: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.left.summary(stopping: request.stopping))
        }
    }
}
