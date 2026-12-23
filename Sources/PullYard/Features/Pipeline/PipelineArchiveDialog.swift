import SwiftUI

/// What the user is asked before a task is archived.
struct PipelineArchiveRequest: Identifiable {
    enum Place { case list, task }

    let run: PipelineRun
    let left: PipelineLeftovers
    /// Where it was asked for, so that only one view shows the question.
    let place: Place
    var id: UUID { run.id }
}

extension View {
    func pipelineArchiveDialog(_ center: PipelineCenter, place: PipelineArchiveRequest.Place) -> some View {
        let request = center.archiveRequest.flatMap { $0.place == place ? $0 : nil }
        return confirmationDialog(
            "\(request?.run.canStop == true ? "Stop and archive" : "Archive") “\(request?.run.title ?? "")”?",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { center.archiveRequest = nil } }),
            presenting: request
        ) { request in
            if request.left.asksAboutCode {
                Button("Archive and Keep Code") { center.archive(request.run.id, keepCode: true) }
                Button("Delete Code Too", role: .destructive) { center.archive(request.run.id, keepCode: false) }
            } else {
                Button(request.run.canStop ? "Stop and Archive" : "Archive", role: .destructive) { center.archive(request.run.id, keepCode: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.left.summary(stopping: request.run.canStop))
        }
    }
}
