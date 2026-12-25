import Foundation

/// Runs on disk: `<directory>/<run id>/run.json` plus the plan. Lives outside the worktree, so it
/// never shows up in the diff.
struct PipelineStore {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PullYard/pipelines", isDirectory: true)
    }

    let directory: URL

    init(directory: URL = PipelineStore.defaultDirectory) {
        self.directory = directory
    }

    func folder(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }
    func file(_ id: UUID) -> URL { folder(id).appendingPathComponent("run.json") }

    /// Save before carrying out the effects, so a crash never loses a decision.
    func save(_ run: PipelineRun) throws {
        try FileManager.default.createDirectory(at: folder(run.id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(run).write(to: file(run.id), options: .atomic)
        // run.json holds stage tokens.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(run.id).path)
    }

    func load(_ id: UUID) throws -> PipelineRun {
        let data = try Data(contentsOf: file(id))
        struct Header: Decodable { let version: Int }
        let version = try JSONDecoder().decode(Header.self, from: data).version
        guard version <= PipelineRun.currentVersion else { throw PipelineError(message: "This run was saved by a newer PullYard.") }
        return Self.recovered(try JSONDecoder().decode(PipelineRun.self, from: data))
    }

    /// Every readable run, newest first. Unreadable ones stay on disk untouched.
    func loadAll() -> [PipelineRun] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { UUID(uuidString: $0) }.compactMap { try? load($0) }.sorted { $0.createdAt > $1.createdAt }
    }

    func delete(_ id: UUID) throws { try FileManager.default.removeItem(at: folder(id)) }

    /// No agent survives the app, so nothing loads as running. Cards stay as they were; `pid` and
    /// `processStarted` stay too, for finding an orphan.
    static func recovered(_ run: PipelineRun) -> PipelineRun {
        var run = run
        if let i = run.stages.indices.last, run.stages[i].isActive { run.stages[i].state = .interrupted }
        if run.state == .running || run.state == .checking { run.state = .interrupted }
        return run
    }

    /// Writes the next `plan-vN.md` and returns it as read back from disk.
    func writePlan(_ markdown: String, run id: UUID) throws -> PipelinePlanFile {
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var n = 1
        while FileManager.default.fileExists(atPath: folder(id).appendingPathComponent("plan-v\(n).md").path) { n += 1 }
        let url = folder(id).appendingPathComponent("plan-v\(n).md")
        try Data(markdown.utf8).write(to: url, options: .atomic)
        guard let plan = PipelinePlanFile.check(url) else { throw PipelineError(message: "The plan is empty.") }
        return plan
    }
}
