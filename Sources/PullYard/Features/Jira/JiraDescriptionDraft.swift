import Foundation
import Observation

@MainActor
@Observable
final class JiraDescriptionDraft {
    enum Phase: Equatable { case loading, ready, failed(String), locked(String) }

    private(set) var phase = Phase.loading
    private(set) var saving = false
    var text = ""
    var error: String?
    var conflict = false
    private var original = ""

    var changed: Bool { phase == .ready && text != original }
    var canSave: Bool { changed && !saving }

    func load(_ key: String, client: JiraClient?) async {
        phase = .loading
        guard let client else {
            phase = .failed("The Jira connection for this work item isn’t available. Reconnect Jira in Settings.")
            return
        }
        do {
            let info = try await client.editInfo(key)
            guard info.can("description") else {
                phase = .locked(info.editable.isEmpty ? "Jira didn’t confirm that you can edit this work item." : "Your Jira account can’t edit this description.")
                return
            }
            text = info.rawDescription
            original = info.rawDescription
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func save(_ key: String, client: JiraClient?, overwrite: Bool = false) async -> Bool {
        guard canSave, let client else { return false }
        saving = true
        error = nil
        defer { saving = false }
        let written = text
        do {
            if !overwrite, try await client.rawDescription(key) != original {
                conflict = true
                return false
            }
            try await client.update(key, fields: ["description": written])
            original = written
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
