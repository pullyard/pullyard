import Darwin
import Foundation
import StackNotesKit

/// Serves the `jira_*` tools of the `pullyard` MCP helper over `AgentSocket`, so agents reach
/// every Jira site connected in PullYard. Tokens stay in the app; the helper only sees text.
enum JiraAgentBridge {
    private static var started = false

    @MainActor static func start() {
        guard !started else { return }
        started = true
        let path = AgentSocket.path
        Thread.detachNewThread { serve(path) }
    }

    private static func serve(_ path: String) {
        guard var addr = AgentSocket.address(path) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        while AgentSocket.isServed(path) { sleep(5) }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { close(fd); return }
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            AgentSocket.configure(client, timeout: 120)
            DispatchQueue.global(qos: .userInitiated).async {
                guard let line = AgentSocket.readLine(client),
                      let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { close(client); return }
                if let account = message["remote"] as? String, let rpc = message["rpc"] as? [String: Any] {
                    relay(client, account: account, rpc: (try? JSONSerialization.data(withJSONObject: rpc)) ?? Data("{}".utf8))
                    return
                }
                guard let tool = message["tool"] as? String else { close(client); return }
                let args = message["args"] as? [String: Any] ?? [:]
                let argsData = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
                let stage = message["stage"] as? String
                Task { @MainActor in
                    if let stage, let answer = PipelineAgentRegistry.shared.answer(tool, stage: stage, args: argsData) {
                        let out = ((try? JSONSerialization.data(withJSONObject: answer)) ?? Data()) + Data("\n".utf8)
                        DispatchQueue.global().async {
                            _ = AgentSocket.writeAll(client, out)
                            close(client)
                        }
                        return
                    }
                    let args = (try? JSONSerialization.jsonObject(with: argsData)) as? [String: Any] ?? [:]
                    let reply: [String: Any]
                    do {
                        reply = ["text": try await handle(tool, args: args)]
                    } catch {
                        reply = ["text": error.localizedDescription, "error": true]
                    }
                    let out = ((try? JSONSerialization.data(withJSONObject: reply)) ?? Data()) + Data("\n".utf8)
                    DispatchQueue.global().async {
                        _ = AgentSocket.writeAll(client, out)
                        close(client)
                    }
                }
            }
        }
    }

    /// Passes one JSON-RPC request from a `pullyard-mcp --remote` helper to that Atlassian account.
    private static func relay(_ client: Int32, account: String, rpc: Data) {
        Task { @MainActor in
            let request = (try? JSONSerialization.jsonObject(with: rpc)) as? [String: Any] ?? [:]
            let reply = await AtlassianMCPAccounts.shared.forward(account, request)
            let out = ((try? JSONSerialization.data(withJSONObject: ["rpc": reply])) ?? Data()) + Data("\n".utf8)
            DispatchQueue.global().async {
                _ = AgentSocket.writeAll(client, out)
                close(client)
            }
        }
    }

    @MainActor static func handle(_ tool: String, args: [String: Any]) async throws -> String {
        let store = JiraConnections.shared
        guard store.isConfigured else { throw APIError(message: "No Jira site is connected in PullYard. The user can add one in Settings → Integrations.") }
        let site = (args["site"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        let picked = try site.map { try connection(matching: $0) }
        switch tool {
        case "jira_list_sites":
            return store.connections.map { c in
                var line = "- \(c.name): \(c.baseURL?.absoluteString ?? c.site)"
                if let who = c.displayName { line += ", signed in as \(who)" }
                if store.token(for: c.id) == nil { line += " (no token, reconnect in Settings)" }
                line += c.projectKeys.isEmpty ? "\n  projects: not loaded yet" : "\n  projects: " + c.projectKeys.joined(separator: ", ")
                return line
            }.joined(separator: "\n")
        case "jira_get_issue":
            guard let key = (args["key"] as? String)?.trimmingCharacters(in: .whitespaces).uppercased(), key.range(of: #"^[A-Z][A-Z0-9_]+-\d+$"#, options: .regularExpression) != nil else {
                throw APIError(message: "Pass key like ABC-123.")
            }
            let issue: JiraIssue
            if let picked {
                guard let client = store.client(for: picked.id) else { throw APIError(message: "\(picked.name) has no token. The user can reconnect it in Settings → Integrations.") }
                issue = try await client.issue(key)
            } else {
                issue = try await store.fetchIssue(key, repo: nil)
            }
            let name = store.connection(issue.connectionID ?? picked?.id)?.name
            return format(issue, site: name)
        case "jira_search":
            guard let jql = (args["jql"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !jql.isEmpty else {
                throw APIError(message: "Pass jql.")
            }
            let limit = min(max((args["limit"] as? Int) ?? 25, 1), 100)
            let targets = picked.map { [$0] } ?? store.connections
            var sections: [String] = []
            for c in targets {
                guard let client = store.client(for: c.id) else {
                    sections.append("## \(c.name)\nNo token. The user can reconnect it in Settings → Integrations.")
                    continue
                }
                do {
                    let issues = try await client.search(jql: jql, limit: limit)
                    let rows = issues.map { i in
                        var row = "- \(i.key) [\(i.type ?? "Item")] \(i.summary) — \(i.status)"
                        if let a = i.assignee { row += ", \(a)" }
                        return row
                    }
                    sections.append("## \(c.name) (\(c.host))\n" + (rows.isEmpty ? "No results." : rows.joined(separator: "\n")))
                } catch {
                    sections.append("## \(c.name) (\(c.host))\nError: \(error.localizedDescription)")
                }
            }
            return sections.joined(separator: "\n\n")
        default:
            throw APIError(message: "Unknown tool \(tool)")
        }
    }

    @MainActor private static func connection(matching query: String) throws -> JiraConnection {
        let q = query.lowercased()
        let all = JiraConnections.shared.connections
        if let c = all.first(where: { $0.name.lowercased() == q || $0.host.lowercased() == q || $0.id == q }) { return c }
        if let c = all.first(where: { $0.host.lowercased().contains(q) || $0.name.lowercased().contains(q) }) { return c }
        throw APIError(message: "No connected Jira site matches \"\(query)\". Sites: " + all.map(\.name).joined(separator: ", "))
    }

    static func format(_ i: JiraIssue, site: String?) -> String {
        var lines = ["\(i.key): \(i.summary)"]
        if let site { lines.append("Site: \(site)") }
        lines.append("URL: \(i.url)")
        lines.append("Type: \(i.type ?? "—")  Status: \(i.status)  Priority: \(i.priority ?? "—")")
        lines.append("Assignee: \(i.assignee ?? "Unassigned")  Reporter: \(i.reporter ?? "—")")
        if !i.labels.isEmpty { lines.append("Labels: " + i.labels.joined(separator: ", ")) }
        if let p = i.parentKey { lines.append("Parent: \(p)" + (i.parentSummary.map { " \($0)" } ?? "")) }
        lines.append("")
        lines.append(i.description.isEmpty ? "(no description)" : i.description)
        if let subs = i.subtasks, !subs.isEmpty {
            lines.append("")
            lines.append("Subtasks:")
            lines += subs.map { "- \($0.key) \($0.summary) — \($0.status)" }
        }
        if let links = i.links, !links.isEmpty {
            lines.append("")
            lines.append("Linked work items:")
            lines += links.map { "- \($0.relation) \($0.issue.key) \($0.issue.summary) — \($0.issue.status)" }
        }
        if !i.attachments.isEmpty {
            lines.append("")
            lines.append("Attachments: " + i.attachments.map(\.filename).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension JiraClient {
    func search(jql: String, limit: Int) async throws -> [JiraIssue] {
        let query = "jql=\(Self.encode(jql))&fields=\(Self.listIssueFields)&maxResults=\(limit)"
        let o: [String: Any]
        do {
            o = try json(try await request("/rest/api/3/search/jql?\(query)"))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError where error.status == 400 || error.status == 401 || error.status == 403 {
            throw error
        } catch {
            o = try json(try await request("/rest/api/2/search?\(query)"))
        }
        return (o["issues"] as? [[String: Any]] ?? []).map { Self.parseIssue($0, base: base) }
    }
}
