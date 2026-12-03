import Foundation

struct PendingComment: Identifiable, Hashable {
    let id = UUID()
    let path: String
    let line: Int
    let side: String
    let body: String
}

extension GitHubAPI {
    func currentUser() async throws -> (RESTUser, [String]) {
        let (data, response) = try await restRaw("GET", "/user")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let user = try decoder.decode(RESTUser.self, from: data)
        let scopes = (response.value(forHTTPHeaderField: "X-OAuth-Scopes") ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return (user, scopes)
    }

    func search(_ query: String, after: String? = nil) async throws -> SearchConnection {
        let r: SearchResponse = try await graphQL(Q.search, ["q": query, "after": after])
        return r.search
    }

    func repoPullRequests(_ repo: RepoRef, headRefName: String? = nil, states: [String], first: Int = 30) async throws -> [SearchItem] {
        struct R: Decodable {
            struct Repo: Decodable {
                struct Conn: Decodable { let nodes: [SearchItem] }
                let pullRequests: Conn
            }
            let repository: Repo?
        }
        let r: R = try await graphQL(Q.repoPullRequests, ["o": repo.owner, "n": repo.name, "b": headRefName, "states": states, "first": first])
        return r.repository?.pullRequests.nodes ?? []
    }

    func pullRequestItem(_ ref: ItemRef) async throws -> SearchItem? {
        struct R: Decodable {
            struct Repo: Decodable { let pullRequest: SearchItem? }
            let repository: Repo?
        }
        let r: R = try await graphQL(Q.prItem, ["o": ref.repo.owner, "n": ref.repo.name, "num": ref.number])
        return r.repository?.pullRequest
    }

    func openStackNodes(_ repo: RepoRef, pages: Int = 3) async throws -> [StackNode] {
        struct R: Decodable {
            struct Commit: Decodable {
                struct Rollup: Decodable { let state: String }
                let abbreviatedOid: String
                let messageHeadline: String
                let statusCheckRollup: Rollup?
            }
            struct CommitNode: Decodable { let commit: Commit }
            struct Login: Decodable { let login: String }
            struct HeadRepo: Decodable { let nameWithOwner: String }
            struct PR: Decodable {
                let number: Int
                let title: String
                let state: String
                let isDraft: Bool
                let headRefName: String
                let baseRefName: String
                let updatedAt: Date?
                let reviewDecision: String?
                let author: Login?
                let headRepository: HeadRepo?
                let commits: Nodes<CommitNode>
            }
            struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }
            struct Page: Decodable { let pageInfo: PageInfo; let nodes: [PR] }
            struct Repo: Decodable { let pullRequests: Page }
            let repository: Repo?
        }
        var out: [StackNode] = []
        var after: String?
        for _ in 0..<pages {
            let r: R = try await graphQL(Q.repoStack, ["o": repo.owner, "n": repo.name, "after": after])
            guard let page = r.repository?.pullRequests else { throw APIError(message: "Can’t read pull requests of \(repo.full)") }
            out += page.nodes.map { pr in
                let c = pr.commits.nodes.first?.commit
                return StackNode(number: pr.number, title: pr.title, state: pr.state, isDraft: pr.isDraft,
                                 headRefName: pr.headRefName, baseRefName: pr.baseRefName, headRepo: pr.headRepository?.nameWithOwner,
                                 author: pr.author?.login, updatedAt: pr.updatedAt, reviewDecision: pr.reviewDecision,
                                 ci: c?.statusCheckRollup?.state, commitOid: c?.abbreviatedOid, commitHeadline: c?.messageHeadline)
            }
            guard page.pageInfo.hasNextPage, let cursor = page.pageInfo.endCursor else { break }
            after = cursor
        }
        return out
    }

    func badges() async throws -> BadgeResponse {
        try await graphQL(Q.badges)
    }

    func pullRequestStates(ids: [String]) async throws -> [PRStateNode] {
        struct R: Decodable { let nodes: [PRStateNode?] }
        guard !ids.isEmpty else { return [] }
        let r: R = try await graphQL(Q.mergedNodes, ["ids": ids])
        return r.nodes.compactMap { $0 }
    }

    func pullRequestStates(urls: [String]) async throws -> [String: VisualState] {
        struct Node: Decodable { let state: String?; let isDraft: Bool? }
        guard !urls.isEmpty else { return [:] }
        let decls = urls.indices.map { "$u\($0): URI!" }.joined(separator: ", ")
        let fields = urls.indices.map { "r\($0): resource(url: $u\($0)) { ... on PullRequest { state isDraft } }" }.joined(separator: " ")
        var vars: [String: Any?] = [:]
        for (i, url) in urls.enumerated() { vars["u\(i)"] = url }
        let r: [String: Node?] = try await graphQL("query PRStates(\(decls)) { \(fields) }", vars)
        var out: [String: VisualState] = [:]
        for (i, url) in urls.enumerated() {
            guard let node = r["r\(i)"] ?? nil, let state = node.state else { continue }
            out[url] = .pr(state: state, draft: node.isDraft ?? false)
        }
        return out
    }

    func focusCounts(_ scope: String) async throws -> (reviews: Int, mine: Int) {
        struct Count: Decodable { let issueCount: Int }
        struct R: Decodable { let rr: Count; let mine: Count }
        let r: R = try await graphQL(Q.focusCounts, [
            "rr": "is:pr is:open review-requested:@me archived:false \(scope)",
            "mine": "is:pr is:open author:@me archived:false \(scope)"
        ])
        return (r.rr.issueCount, r.mine.issueCount)
    }

    func pullRequest(_ ref: ItemRef) async throws -> PRDetailResponse {
        let vars: [String: Any?] = ["owner": ref.repo.owner, "name": ref.repo.name, "number": ref.number]
        do {
            return try await graphQL(Q.pullRequest, vars)
        } catch let error as APIError where error.schemaError {
            return try await graphQL(Q.pullRequestLegacy, vars)
        }
    }

    func pullRequestFilesPage(_ ref: ItemRef, after: String) async throws -> FileViewedPage? {
        struct R: Decodable {
            struct PR: Decodable { let files: FileViewedPage? }
            struct Repo: Decodable { let pullRequest: PR? }
            let repository: Repo?
        }
        let r: R = try await graphQL(Q.pullRequestFiles, ["owner": ref.repo.owner, "name": ref.repo.name, "number": ref.number, "after": after])
        return r.repository?.pullRequest?.files
    }

    func codeOwners(_ repo: RepoRef, ref: String) async throws -> CodeOwners? {
        struct Blob: Decodable { let text: String?; let isTruncated: Bool? }
        struct R: Decodable {
            struct Repo: Decodable { let a: Blob?; let b: Blob?; let c: Blob? }
            let repository: Repo?
        }
        let paths = CodeOwners.paths
        let r: R = try await graphQL(Q.codeOwners, ["owner": repo.owner, "name": repo.name, "a": "\(ref):\(paths[0])", "b": "\(ref):\(paths[1])", "c": "\(ref):\(paths[2])"])
        let blobs = [r.repository?.a, r.repository?.b, r.repository?.c]
        for (path, blob) in zip(paths, blobs) {
            if let text = blob?.text { return CodeOwners(text: text, path: path) }
        }
        return nil
    }

    func branchRules(_ repo: RepoRef, branch: String, admin: Bool) async throws -> BranchRules {
        let encoded = branch.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? branch
        let rules = try await optionalREST("/repos/\(repo.full)/rules/branches/\(encoded)")
        let info = try await optionalREST("/repos/\(repo.full)/branches/\(encoded)")
        var protection: Data?
        if admin, BranchRules.isClassicProtected(info) {
            protection = try await optionalREST("/repos/\(repo.full)/branches/\(encoded)/protection")
        }
        return BranchRules.parse(rules: rules, branch: info, protection: protection)
    }

    private func optionalREST(_ path: String) async throws -> Data? {
        do {
            return try await restRaw("GET", path).0
        } catch let error as APIError where [403, 404].contains(error.status) {
            return nil
        }
    }

    func pullRequestPulse(_ ref: ItemRef) async throws -> PRPulse? {
        let vars: [String: Any?] = ["owner": ref.repo.owner, "name": ref.repo.name, "number": ref.number]
        do {
            let r: PRPulseResponse = try await graphQL(Q.prPulse, vars)
            return r.repository?.pullRequest
        } catch let error as APIError where error.schemaError {
            let r: PRPulseResponse = try await graphQL(Q.prPulseLegacy, vars)
            return r.repository?.pullRequest
        }
    }

    func issue(_ ref: ItemRef) async throws -> IssueDetailResponse {
        try await graphQL(Q.issue, ["owner": ref.repo.owner, "name": ref.repo.name, "number": ref.number])
    }

    func pullRequestFiles(_ ref: ItemRef) async throws -> [PRFile] {
        var all: [PRFile] = []
        var page = 1
        while page <= 30 {
            let batch: [PRFile] = try await rest("GET", "/repos/\(ref.repo.full)/pulls/\(ref.number)/files?per_page=100&page=\(page)")
            all += batch
            if batch.count < 100 { break }
            page += 1
        }
        return all
    }

    func compare(_ repo: RepoRef, base: String, head: String) async throws -> CompareResult {
        try await rest("GET", "/repos/\(repo.full)/compare/\(base)...\(head)")
    }

    func commit(_ repo: RepoRef, sha: String) async throws -> CommitDetailREST {
        try await rest("GET", "/repos/\(repo.full)/commits/\(sha)")
    }

    func repos(after: String?) async throws -> RepoConnection {
        let r: ReposResponse = try await graphQL(Q.repos, ["after": after])
        return r.viewer.repositories
    }

    /// Organizations you belong to.
    func organizations() async throws -> [GitHubOwner] {
        let r: OrganizationsResponse = try await graphQL(Q.organizations)
        return r.viewer.organizations.nodes
    }

    /// Repositories of a user or organization, newest push first.
    func ownerRepos(_ login: String, after: String?) async throws -> RepoConnection? {
        let r: OwnerReposResponse = try await graphQL(Q.ownerRepos, ["login": login, "after": after])
        return r.repositoryOwner?.repositories
    }

    func repoInfo(_ repo: RepoRef) async throws -> RepoInfoResponse.R? {
        let r: RepoInfoResponse = try await graphQL(Q.repoInfo, ["owner": repo.owner, "name": repo.name])
        return r.repository
    }

    func projects() async throws -> [ProjectSummary] {
        let r: ProjectsResponse = try await graphQL(Q.projects)
        var seen = Set<String>()
        let all = r.viewer.projectsV2.nodes + r.viewer.organizations.nodes.flatMap { $0.projectsV2?.nodes ?? [] }
        return all.filter { seen.insert($0.id).inserted }
    }

    func project(_ id: String) async throws -> (ProjectDetail, [ProjectItem]) {
        var after: String?
        var items: [ProjectItem] = []
        var detail: ProjectDetail?
        for _ in 0..<10 {
            let r: ProjectDetailResponse = try await graphQL(Q.project, ["id": id, "after": after])
            guard let node = r.node else { throw APIError(message: "Project not found") }
            detail = detail ?? node
            items += node.items.nodes
            guard node.items.pageInfo.hasNextPage else { break }
            after = node.items.pageInfo.endCursor
        }
        return (detail!, items)
    }

    func moveProjectItem(project: String, item: String, field: String, option: String?) async throws {
        if let option {
            let _: EmptyData = try await graphQL(Q.moveProjectItem, ["p": project, "i": item, "f": field, "o": option], strict: true)
        } else {
            let _: EmptyData = try await graphQL(Q.clearProjectItem, ["p": project, "i": item, "f": field], strict: true)
        }
    }

    static let notificationPageSize = 100

    func notifications(all: Bool, live: Bool = false) async throws -> [NotificationThread] {
        if Demo.isOn { return [] }
        return try await restPolled("/notifications?all=\(all)&per_page=\(Self.notificationPageSize)", live: live)
    }

    func unreadNotificationCount(live: Bool = false) async throws -> Int {
        try await notifications(all: false, live: live).count
    }

    func markNotificationRead(_ id: String) async throws {
        defer { forgetPolled(prefix: "/notifications") }
        try await send("PATCH", "/notifications/threads/\(id)")
    }

    func markNotificationDone(_ id: String) async throws {
        defer { forgetPolled(prefix: "/notifications") }
        try await send("DELETE", "/notifications/threads/\(id)")
    }

    func markAllNotificationsRead() async throws {
        defer { forgetPolled(prefix: "/notifications") }
        try await send("PUT", "/notifications", body: ["read": true])
    }

    func mutate(_ query: String, _ vars: [String: Any?]) async throws {
        let _: EmptyData = try await graphQL(query, vars, strict: true)
    }

    func addComment(subject: String, body: String) async throws {
        try await mutate(Q.addComment, ["id": subject, "b": body])
    }

    func addReview(pr: String, event: String, body: String?, comments: [PendingComment]) async throws {
        let threads: [[String: Any]] = comments.map { ["path": $0.path, "line": $0.line, "side": $0.side, "body": $0.body] }
        try await mutate(Q.addReview, ["id": pr, "e": event, "b": body?.isEmpty == true ? nil : body, "th": threads.isEmpty ? nil : threads])
    }

    func requestReviewers(_ ref: ItemRef, logins: [String]) async throws {
        let teams = logins.filter { $0.contains("/") }.compactMap { $0.split(separator: "/").last.map(String.init) }
        let users = logins.filter { !$0.contains("/") }
        var body: [String: [String]] = [:]
        if !users.isEmpty { body["reviewers"] = users }
        if !teams.isEmpty { body["team_reviewers"] = teams }
        try await send("POST", "/repos/\(ref.repo.full)/pulls/\(ref.number)/requested_reviewers", body: body)
    }

    func deleteBranch(repo: String, branch: String) async throws {
        let encoded = branch.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        try await send("DELETE", "/repos/\(repo)/git/refs/heads/\(encoded)")
    }

    func restoreBranch(repo: String, branch: String, sha: String) async throws {
        try await send("POST", "/repos/\(repo)/git/refs", body: ["ref": "refs/heads/\(branch)", "sha": sha])
    }

    func rerunFailedJobs(repo: RepoRef, runId: Int) async throws {
        try await send("POST", "/repos/\(repo.full)/actions/runs/\(runId)/rerun-failed-jobs")
    }

    func jobLog(repo: RepoRef, jobId: Int) async throws -> String {
        let target = try await redirectTarget("/repos/\(repo.full)/actions/jobs/\(jobId)/logs")
        return try await plain(target)
    }

    func jobLogTail(repo: RepoRef, jobId: Int, maxBytes: Int) async throws -> String {
        let target = try await redirectTarget("/repos/\(repo.full)/actions/jobs/\(jobId)/logs")
        return try await plainTail(target, maxBytes: maxBytes)
    }
}
