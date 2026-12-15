import AppKit
import CryptoKit
import Foundation
import Network
import StackNotesKit

/// An Atlassian account signed in through the browser (OAuth) to Atlassian's remote MCP server.
/// Each one is handed to agent sessions as its own MCP server (`atlassian-<slug>`), so agents can
/// read and write Jira and Confluence on several accounts at once — Claude's own connector allows one.
struct AtlassianMCPAccount: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var slug: String
    var serverURL: String
    var email: String?
    var displayName: String?
    var sites: [String] = []
    var atlassianID: String?
    var added = Date()

    var serverName: String { "atlassian-\(slug)" }
}

/// OAuth client and tokens for one account, kept as one Keychain item.
struct AtlassianMCPCredentials: Codable {
    var clientID: String
    var clientSecret: String?
    var tokenEndpoint: String
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var resource: String?
}

@Observable
@MainActor
final class AtlassianMCPAccounts {
    static let shared = AtlassianMCPAccounts()
    static let defaultServerURL = "https://mcp.atlassian.com/v2/mcp"
    private static let listKey = "atlassian.mcp.accounts"
    private static let protocolVersion = "2025-06-18"

    private(set) var accounts: [AtlassianMCPAccount]
    @ObservationIgnored private var credentials: [String: AtlassianMCPCredentials] = [:]
    @ObservationIgnored private var refreshing: [String: Task<AtlassianMCPCredentials, Error>] = [:]
    @ObservationIgnored private var sessions: [String: (id: String?, initialize: [String: Any])] = [:]
    @ObservationIgnored private var connecting: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var nextRequestID = 1

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.listKey), let list = try? JSONDecoder().decode([AtlassianMCPAccount].self, from: data) {
            accounts = list
        } else {
            accounts = []
        }
        migrateFromV1()
        Task { await self.describeUnknown() }
    }

    /// Accounts signed in before profiles were read get their email and sites now, and a second
    /// entry for the same Atlassian account folds into the first one.
    private func describeUnknown() async {
        for a in accounts where a.atlassianID == nil && hasCredentials(a.id) {
            await describe(a.id)
            _ = mergeDuplicate(of: a.id)
        }
    }

    /// Atlassian retires /v1/mcp on 2027-03-01. Its tokens don't work on /v2/mcp, so accounts that
    /// used it move to v2 signed out and ask for one more browser sign-in.
    private func migrateFromV1() {
        var changed = false
        for i in accounts.indices where accounts[i].serverURL.contains("mcp.atlassian.com/v1/") {
            Keychain.deleteData(account: Self.keychainAccount(accounts[i].id))
            accounts[i].serverURL = Self.defaultServerURL
            changed = true
        }
        if changed { save() }
    }

    static func keychainAccount(_ id: String) -> String { "atlassian-mcp.\(id)" }

    func account(_ id: String) -> AtlassianMCPAccount? { accounts.first { $0.id == id } }

    func hasCredentials(_ id: String) -> Bool { storedCredentials(id) != nil }

    /// `mcpServers` entries for `--mcp-config`: one stdio relay per signed-in account.
    func mcpServers(command: String?) -> [String: Any] {
        guard let command else { return [:] }
        var out: [String: Any] = [:]
        for a in accounts where hasCredentials(a.id) {
            out[a.serverName] = ["type": "stdio", "command": command, "args": ["--remote", a.id]]
        }
        return out
    }

    // MARK: Sign in

    /// Opens the browser on Atlassian's consent page and waits for the redirect back to a loopback
    /// port. With `replacing`, the account keeps its id and name and only gets fresh tokens.
    @discardableResult
    /// `anotherLogin` signs the browser out of Atlassian first, so the user can sign in as a
    /// different Atlassian account than the one the browser already remembers.
    func signIn(replacing id: String? = nil, anotherLogin: Bool = false) async throws -> AtlassianMCPAccount {
        let serverURL = id.flatMap { account($0)?.serverURL } ?? Self.defaultServerURL
        guard let server = URL(string: serverURL) else { throw APIError(message: "Bad MCP address \(serverURL)") }
        let meta = try await Self.discover(server)
        let redirect = try await LoopbackRedirect.start()
        defer { redirect.stop() }
        let redirectURI = "http://localhost:\(redirect.port)/callback"

        let reg: [String: Any] = [
            "client_name": "PullYard",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ]
        let client = try await Self.postJSON(meta.registration, body: reg)
        guard let clientID = client["client_id"] as? String else { throw APIError(message: "Atlassian didn't register PullYard as an MCP client.") }
        let clientSecret = client["client_secret"] as? String

        let verifier = Self.randomURLSafe(32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)
        var auth = URLComponents(url: meta.authorize, resolvingAgainstBaseURL: false)
        let existing = auth?.queryItems ?? []
        auth?.queryItems = existing + [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        if let resource = meta.resource { auth?.queryItems?.append(URLQueryItem(name: "resource", value: resource)) }
        if !meta.scopes.isEmpty { auth?.queryItems?.append(URLQueryItem(name: "scope", value: meta.scopes.joined(separator: " "))) }
        if meta.resource != nil { auth?.queryItems?.append(URLQueryItem(name: "prompt", value: "consent")) }
        guard let authURL = auth?.url else { throw APIError(message: "Couldn't build the Atlassian sign-in address.") }
        if anotherLogin, var logout = URLComponents(string: "https://id.atlassian.com/logout") {
            logout.queryItems = [URLQueryItem(name: "continue", value: authURL.absoluteString)]
            NSWorkspace.shared.open(logout.url ?? authURL)
        } else {
            NSWorkspace.shared.open(authURL)
        }

        let query = try await redirect.waitForCallback(timeout: 600)
        if let error = query["error"] {
            throw APIError(message: "Atlassian sign-in failed: \(query["error_description"] ?? error)")
        }
        guard query["state"] == state, let code = query["code"] else { throw APIError(message: "Atlassian sign-in returned an unexpected answer. Try again.") }

        var form = ["grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI, "client_id": clientID, "code_verifier": verifier]
        if let clientSecret { form["client_secret"] = clientSecret }
        if let resource = meta.resource { form["resource"] = resource }
        let tokens = try await Self.postForm(meta.token, form: form)
        var creds = try Self.credentials(from: tokens, clientID: clientID, clientSecret: clientSecret, tokenEndpoint: meta.token.absoluteString, previousRefresh: nil)
        creds.resource = meta.resource

        let accountID = id ?? UUID().uuidString.lowercased()
        try store(creds, for: accountID)
        sessions[accountID] = nil
        if let index = accounts.firstIndex(where: { $0.id == accountID }) {
            accounts[index].serverURL = serverURL
            save()
            await describe(accountID)
            return accounts[index]
        }
        let account = AtlassianMCPAccount(id: accountID, name: "Atlassian", slug: uniqueSlug("account"), serverURL: serverURL)
        accounts.append(account)
        save()
        await describe(accountID)
        if let merged = mergeDuplicate(of: accountID) { return merged }
        if let i = accounts.firstIndex(where: { $0.id == accountID }) {
            let guess = accounts[i].sites.first.flatMap { URL(string: $0)?.host }.map(JiraConnections.shortName) ?? accounts[i].email?.split(separator: "@").first.map(String.init)
            if let guess { rename(accountID, to: guess) }
        }
        return self.account(accountID) ?? account
    }

    func rename(_ id: String, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[i].name = name
        accounts[i].slug = uniqueSlug(name, excluding: id)
        save()
    }

    func remove(_ id: String) {
        Keychain.deleteData(account: Self.keychainAccount(id))
        credentials[id] = nil
        sessions[id] = nil
        accounts.removeAll { $0.id == id }
        save()
    }

    /// Fills in who signed in and which sites the grant reaches, using the server's own tools.
    func describe(_ id: String) async {
        guard account(id) != nil else { return }
        var accountID: String?
        var email: String?
        var name: String?
        if let me = try? await callTool(id, "atlassianUserInfo"), let o = Self.unwrap(Self.firstJSON(me)) as? [String: Any] {
            accountID = (o["accountId"] as? String) ?? (o["account_id"] as? String)
            email = o["email"] as? String
            name = (o["name"] as? String) ?? (o["nickname"] as? String)
        }
        var sites: [(url: String, cloudID: String?)] = []
        if let res = try? await callTool(id, "getAccessibleAtlassianResources") {
            let raw = Self.unwrap(Self.firstJSON(res))
            let list = (raw as? [[String: Any]]) ?? ((raw as? [String: Any])?["resources"] as? [[String: Any]]) ?? []
            for r in list {
                guard let url = r["url"] as? String, !sites.contains(where: { $0.url == url }) else { continue }
                sites.append((url, (r["cloudId"] as? String) ?? (r["id"] as? String)))
            }
        }
        // v2 only returns the account id here; the profile comes from getPeopleInfo.
        if email == nil || name == nil, let cloud = sites.first?.cloudID ?? sites.first?.url,
           let people = try? await callTool(id, "getPeopleInfo", arguments: ["cloudId": cloud, "name": "me"]),
           let o = Self.unwrap(Self.firstJSON(people)) as? [String: Any] {
            let identity = ((o["facets"] as? [String: Any])?["identity"] as? [String: Any])?["data"] as? [String: Any]
            let person = o["person"] as? [String: Any]
            email = email ?? (identity?["email"] as? String) ?? (person?["email"] as? String)
            name = name ?? (identity?["name"] as? String) ?? (person?["name"] as? String)
            accountID = accountID ?? (person?["accountId"] as? String)
        }
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        if let email { accounts[i].email = email }
        if let name { accounts[i].displayName = name }
        if let accountID { accounts[i].atlassianID = accountID }
        if !sites.isEmpty { accounts[i].sites = sites.map(\.url) }
        save()
    }

    /// Signing in again as an account that's already listed refreshes that entry instead of
    /// adding a second copy: the new tokens move to the existing one, which keeps its name.
    private func mergeDuplicate(of id: String) -> AtlassianMCPAccount? {
        guard let fresh = account(id) else { return nil }
        let same = accounts.first { other in
            guard other.id != id else { return false }
            if let a = other.atlassianID, let b = fresh.atlassianID { return a == b }
            if let a = other.email?.lowercased(), let b = fresh.email?.lowercased() { return a == b }
            return false
        }
        guard let existing = same, let creds = storedCredentials(id), (try? store(creds, for: existing.id)) != nil else { return nil }
        Keychain.deleteData(account: Self.keychainAccount(id))
        credentials[id] = nil
        sessions[id] = nil
        sessions[existing.id] = nil
        accounts.removeAll { $0.id == id }
        if let i = accounts.firstIndex(where: { $0.id == existing.id }) {
            accounts[i].serverURL = fresh.serverURL
            accounts[i].atlassianID = fresh.atlassianID ?? accounts[i].atlassianID
            accounts[i].email = fresh.email ?? accounts[i].email
            accounts[i].displayName = fresh.displayName ?? accounts[i].displayName
            if !fresh.sites.isEmpty { accounts[i].sites = fresh.sites }
        }
        save()
        return account(existing.id)
    }

    // MARK: Relay

    /// Answers one JSON-RPC request from a `pullyard-mcp --remote` helper by sending it to the
    /// account's remote server. Always returns a JSON-RPC response, never throws.
    func forward(_ id: String, _ rpc: [String: Any]) async -> [String: Any] {
        let method = rpc["method"] as? String ?? ""
        let requestID = rpc["id"] ?? NSNull()
        func failure(_ message: String) -> [String: Any] {
            if method == "tools/call" {
                return ["jsonrpc": "2.0", "id": requestID, "result": ["content": [["type": "text", "text": message]], "isError": true]]
            }
            return ["jsonrpc": "2.0", "id": requestID, "error": ["code": -32000, "message": message]]
        }
        guard let account = account(id) else { return failure("This Atlassian account was removed from PullYard.") }
        do {
            if method == "initialize" {
                var result = try await initialized(id)
                let who = [account.displayName, account.email].compactMap { $0 }.joined(separator: ", ")
                let sites = account.sites.isEmpty ? "" : " Sites: " + account.sites.joined(separator: ", ") + "."
                let note = "This server is the Atlassian account \(account.name)\(who.isEmpty ? "" : " (\(who))") connected in PullYard.\(sites) Other atlassian-* servers are other accounts; pick the one whose sites own the work item."
                result["instructions"] = [note, result["instructions"] as? String].compactMap { $0 }.joined(separator: "\n\n")
                if let asked = (rpc["params"] as? [String: Any])?["protocolVersion"] as? String, StackNotesMCPServer.Server.versions.contains(asked) {
                    result["protocolVersion"] = asked
                }
                return ["jsonrpc": "2.0", "id": requestID, "result": result]
            }
            var reply = try await send(id, method: method, params: rpc["params"] as? [String: Any])
            reply["id"] = requestID
            return reply
        } catch {
            return failure(error.localizedDescription)
        }
    }

    func callTool(_ id: String, _ name: String, arguments: [String: Any] = [:]) async throws -> [String: Any] {
        let reply = try await send(id, method: "tools/call", params: ["name": name, "arguments": arguments])
        if let error = reply["error"] as? [String: Any] { throw APIError(message: error["message"] as? String ?? "Atlassian MCP error") }
        return reply["result"] as? [String: Any] ?? [:]
    }

    private func initialized(_ id: String) async throws -> [String: Any] {
        if let s = sessions[id] { return s.initialize }
        if let pending = connecting[id] {
            try await pending.value
        } else {
            let task = Task { try await self.connect(id) }
            connecting[id] = task
            defer { connecting[id] = nil }
            try await task.value
        }
        guard let s = sessions[id] else { throw APIError(message: "Atlassian MCP didn't start a session.") }
        return s.initialize
    }

    private func connect(_ id: String) async throws {
        let params: [String: Any] = [
            "protocolVersion": Self.protocolVersion,
            "capabilities": [String: Any](),
            "clientInfo": ["name": "PullYard", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"],
        ]
        let (reply, session) = try await post(id, body: ["jsonrpc": "2.0", "id": takeID(), "method": "initialize", "params": params], session: nil)
        guard let result = reply?["result"] as? [String: Any] else {
            let message = (reply?["error"] as? [String: Any])?["message"] as? String
            throw APIError(message: message ?? "Atlassian MCP didn't accept the connection.")
        }
        sessions[id] = (session, result)
        _ = try? await post(id, body: ["jsonrpc": "2.0", "method": "notifications/initialized"], session: session)
    }

    private func send(_ id: String, method: String, params: [String: Any]?, retried: Bool = false) async throws -> [String: Any] {
        _ = try await initialized(id)
        var body: [String: Any] = ["jsonrpc": "2.0", "id": takeID(), "method": method]
        if let params { body["params"] = params }
        do {
            let (reply, _) = try await post(id, body: body, session: sessions[id]?.id)
            guard let reply else { throw APIError(message: "Atlassian MCP sent no answer.") }
            return reply
        } catch let error as APIError where !retried && (error.status == 404 || error.status == 400) && sessions[id]?.id != nil {
            sessions[id] = nil
            return try await send(id, method: method, params: params, retried: true)
        }
    }

    private func takeID() -> Int {
        defer { nextRequestID += 1 }
        return nextRequestID
    }

    /// One Streamable HTTP round trip. Answers come back as JSON or as a short SSE stream.
    private func post(_ id: String, body: [String: Any], session: String?, retried: Bool = false) async throws -> (reply: [String: Any]?, session: String?) {
        guard let account = account(id), let url = URL(string: account.serverURL) else { throw APIError(message: "Unknown Atlassian account.") }
        let token = try await accessToken(id, forceRefresh: retried)
        var req = URLRequest(url: url, timeoutInterval: 110)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let session { req.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        if body["method"] as? String != "initialize" { req.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError(message: "Atlassian MCP sent no HTTP response.") }
        if http.statusCode == 401, !retried {
            return try await post(id, body: body, session: session, retried: true)
        }
        if http.statusCode == 401 {
            throw APIError(message: "Atlassian sign-in for \(account.name) expired. The user can sign in again in PullYard Settings → Integrations → Atlassian MCP.", status: 401)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http("Atlassian MCP", status: http.statusCode, message: String(data: data.prefix(400), encoding: .utf8))
        }
        let newSession = http.value(forHTTPHeaderField: "Mcp-Session-Id") ?? session
        guard body["id"] != nil, !data.isEmpty else { return (nil, newSession) }
        let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let messages: [[String: Any]]
        if type.contains("text/event-stream") {
            messages = Self.sseMessages(data)
        } else if let one = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            messages = [one]
        } else if let many = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            messages = many
        } else {
            throw APIError.unreadable("Atlassian MCP", APIError(message: String(data: data.prefix(200), encoding: .utf8) ?? ""))
        }
        let wanted = "\(body["id"]!)"
        let reply = messages.first { m in m["id"].map { "\($0)" == wanted } ?? false } ?? messages.last { $0["result"] != nil || $0["error"] != nil }
        return (reply, newSession)
    }

    // MARK: Tokens

    private func storedCredentials(_ id: String) -> AtlassianMCPCredentials? {
        if let c = credentials[id] { return c }
        guard let data = Keychain.loadData(account: Self.keychainAccount(id)), let c = try? JSONDecoder().decode(AtlassianMCPCredentials.self, from: data) else { return nil }
        credentials[id] = c
        return c
    }

    private func store(_ c: AtlassianMCPCredentials, for id: String) throws {
        try Keychain.saveData(try JSONEncoder().encode(c), account: Self.keychainAccount(id))
        credentials[id] = c
    }

    private func accessToken(_ id: String, forceRefresh: Bool) async throws -> String {
        guard let c = storedCredentials(id) else {
            throw APIError(message: "\(account(id)?.name ?? "This Atlassian account") isn't signed in. The user can sign in in PullYard Settings → Integrations → Atlassian MCP.", status: 401)
        }
        let fresh = c.expiresAt.map { $0.timeIntervalSinceNow > 60 } ?? true
        if fresh && !forceRefresh { return c.accessToken }
        return try await refresh(id, from: c).accessToken
    }

    private func refresh(_ id: String, from c: AtlassianMCPCredentials) async throws -> AtlassianMCPCredentials {
        if let pending = refreshing[id] { return try await pending.value }
        guard let refreshToken = c.refreshToken, let endpoint = URL(string: c.tokenEndpoint) else {
            throw APIError(message: "Atlassian sign-in for \(account(id)?.name ?? "this account") expired. The user can sign in again in PullYard Settings → Integrations → Atlassian MCP.", status: 401)
        }
        let task = Task { () throws -> AtlassianMCPCredentials in
            var form = ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": c.clientID]
            if let secret = c.clientSecret { form["client_secret"] = secret }
            if let resource = c.resource { form["resource"] = resource }
            let tokens: [String: Any]
            do {
                tokens = try await Self.postForm(endpoint, form: form)
            } catch let error as APIError where (400..<500).contains(error.status) {
                throw APIError(message: "Atlassian sign-in for \(self.account(id)?.name ?? "this account") expired. The user can sign in again in PullYard Settings → Integrations → Atlassian MCP.", status: 401)
            }
            var next = try Self.credentials(from: tokens, clientID: c.clientID, clientSecret: c.clientSecret, tokenEndpoint: c.tokenEndpoint, previousRefresh: refreshToken)
            next.resource = c.resource
            try self.store(next, for: id)
            return next
        }
        refreshing[id] = task
        defer { refreshing[id] = nil }
        return try await task.value
    }

    private static func credentials(from o: [String: Any], clientID: String, clientSecret: String?, tokenEndpoint: String, previousRefresh: String?) throws -> AtlassianMCPCredentials {
        guard let access = o["access_token"] as? String else {
            throw APIError(message: "Atlassian didn't return an access token: \(o["error_description"] as? String ?? o["error"] as? String ?? "unknown error")")
        }
        let expires = (o["expires_in"] as? Double) ?? (o["expires_in"] as? Int).map(Double.init) ?? (o["expires_in"] as? String).flatMap(Double.init)
        return AtlassianMCPCredentials(clientID: clientID, clientSecret: clientSecret, tokenEndpoint: tokenEndpoint, accessToken: access,
                                       refreshToken: (o["refresh_token"] as? String) ?? previousRefresh,
                                       expiresAt: expires.map { Date().addingTimeInterval($0) })
    }

    // MARK: Helpers

    private func save() {
        if let data = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(data, forKey: Self.listKey) }
    }

    private func uniqueSlug(_ raw: String, excluding id: String? = nil) -> String {
        let cleaned = raw.lowercased().map { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII ? $0 : "-" }
        var base = String(cleaned).split(separator: "-").joined(separator: "-")
        base = String(base.prefix(24))
        if base.isEmpty { base = "account" }
        let taken = Set(accounts.filter { $0.id != id }.map(\.slug))
        var slug = base
        var n = 2
        while taken.contains(slug) { slug = "\(base)-\(n)"; n += 1 }
        return slug
    }

    private struct ServerMetadata {
        let authorize: URL
        let token: URL
        let registration: URL
        var resource: String? = nil
        var scopes: [String] = []
    }

    /// Scopes PullYard asks for: who you are, refresh, and the Jira, Confluence and search tools.
    static func wantedScopes(_ supported: [String]) -> [String] {
        let basics: Set = ["read:me", "read:account", "email", "offline_access"]
        let products = [":jira:", ":confluence:", ":rovo:", ":jsm:", ":all:twg"]
        return supported.filter { scope in basics.contains(scope) || products.contains { scope.contains($0) || scope.hasSuffix($0) } }
    }

    /// MCP auth discovery: the server's protected-resource metadata names its authorization server
    /// (v2: auth.atlassian.com). Servers without it (v1) keep the metadata at their own origin.
    private static func discover(_ server: URL) async throws -> ServerMetadata {
        var origin = URLComponents()
        origin.scheme = server.scheme
        origin.host = server.host
        origin.port = server.port
        origin.path = "/.well-known/oauth-protected-resource" + server.path
        if let prmURL = origin.url,
           let (data, response) = try? await URLSession.shared.data(from: prmURL),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let prm = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let issuer = (prm["authorization_servers"] as? [String])?.first,
           let issuerURL = URL(string: issuer) {
            var meta = try await authorizationServer(issuerURL)
            meta.resource = prm["resource"] as? String ?? server.absoluteString
            meta.scopes = wantedScopes(prm["scopes_supported"] as? [String] ?? [])
            return meta
        }
        origin.path = ""
        guard let base = origin.url else { throw APIError(message: "Bad MCP address \(server)") }
        return try await authorizationServer(base)
    }

    private static func authorizationServer(_ issuer: URL) async throws -> ServerMetadata {
        var candidates: [URL] = []
        let path = issuer.path == "/" ? "" : issuer.path
        if !path.isEmpty, var c = URLComponents(url: issuer, resolvingAgainstBaseURL: false) {
            c.path = "/.well-known/oauth-authorization-server" + path
            if let u = c.url { candidates.append(u) }
        }
        candidates.append(issuer.appendingPathComponent(".well-known/oauth-authorization-server"))
        for url in candidates {
            if let meta = try? await authorizationMetadata(url) { return meta }
        }
        throw APIError(message: "\(issuer.host ?? "The MCP server") doesn't offer browser sign-in for new apps.")
    }

    private static func authorizationMetadata(_ url: URL) async throws -> ServerMetadata {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let a = (o["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let t = (o["token_endpoint"] as? String).flatMap(URL.init(string:)),
              let r = (o["registration_endpoint"] as? String).flatMap(URL.init(string:))
        else { throw APIError(message: "\(url.host ?? "The MCP server") doesn't offer browser sign-in for new apps.") }
        return ServerMetadata(authorize: a, token: t, registration: r)
    }

    private static func postJSON(_ url: URL, body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await decode(URLSession.shared.data(for: req), service: "Atlassian sign-in")
    }

    private static func postForm(_ url: URL, form: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        req.httpBody = Data(form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
        return try await decode(URLSession.shared.data(for: req), service: "Atlassian sign-in")
    }

    private static func decode(_ pair: (Data, URLResponse), service: String) throws -> [String: Any] {
        let (data, response) = pair
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let o else {
            let message = (o?["error_description"] as? String) ?? (o?["error"] as? String) ?? String(data: data.prefix(300), encoding: .utf8)
            throw APIError.http(service, status: status, message: message)
        }
        return o
    }

    static func sseMessages(_ data: Data) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var buffer: [String] = []
        func flush() {
            guard !buffer.isEmpty else { return }
            if let d = buffer.joined(separator: "\n").data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { out.append(o) }
            buffer = []
        }
        for raw in String(decoding: data, as: UTF8.self).components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("data:") { buffer.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
        }
        flush()
        return out
    }

    /// v2 wraps tool answers in `{"data": …}`; v1 doesn't.
    static func unwrap(_ value: Any?) -> Any? {
        if let o = value as? [String: Any], o.count == 1, let inner = o["data"] { return inner }
        return value
    }

    /// The JSON inside a tool result's first text block.
    static func firstJSON(_ result: [String: Any]) -> Any? {
        guard let content = result["content"] as? [[String: Any]] else { return nil }
        for block in content {
            if let text = block["text"] as? String, let d = text.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) { return o }
        }
        return nil
    }

    private static func randomURLSafe(_ bytes: Int) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        return Data(raw).base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// A one-shot HTTP listener on a loopback port that catches the OAuth redirect from the browser.
final class LoopbackRedirect: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pullyard.oauth.loopback")
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var result: Result<[String: String], Error>?
    private(set) var port: UInt16 = 0
    private var readyResumed = false

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> LoopbackRedirect {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let server = LoopbackRedirect(listener: try NWListener(using: params, on: .any))
        try await server.begin()
        return server
    }

    private func begin() async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.readyResumed else { return }
                switch state {
                case .ready:
                    self.readyResumed = true
                    self.port = self.listener.port?.rawValue ?? 0
                    ready.resume()
                case .failed(let error):
                    self.readyResumed = true
                    ready.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    func waitForCallback(timeout: TimeInterval) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[String: String], Error>) in
                queue.async {
                    if let result = self.result { c.resume(with: result); return }
                    self.continuation = c
                    self.queue.asyncAfter(deadline: .now() + timeout) {
                        self.finish(.failure(APIError(message: "Atlassian sign-in timed out. Try again.")))
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    func stop() { listener.cancel() }

    private func finish(_ r: Result<[String: String], Error>) {
        guard result == nil else { return }
        result = r
        continuation?.resume(with: r)
        continuation = nil
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let target = request.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            guard target.hasPrefix("/callback"), let comps = URLComponents(string: "http://localhost" + target) else {
                self.respond(connection, status: "404 Not Found", body: "Not found")
                return
            }
            var query: [String: String] = [:]
            for item in comps.queryItems ?? [] { query[item.name] = item.value ?? "" }
            let ok = query["code"] != nil
            self.respond(connection, status: "200 OK", body: ok
                ? "<h2>PullYard is connected to Atlassian.</h2><p>You can close this tab and return to PullYard.</p>"
                : "<h2>Sign-in didn't finish.</h2><p>\(Self.escape(query["error_description"] ?? query["error"] ?? "Return to PullYard and try again."))</p>")
            self.finish(.success(query))
        }
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func respond(_ connection: NWConnection, status: String, body: String) {
        let html = "<!doctype html><meta charset=utf-8><title>PullYard</title><body style=\"font:15px -apple-system;margin:15vh auto;max-width:440px;text-align:center\">\(body)</body>"
        let payload = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        connection.send(content: Data(payload.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
