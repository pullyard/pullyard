import Foundation
import os

struct APIError: LocalizedError {
    let message: String
    var status: Int = 0
    var schemaError = false
    var detail: String?
    var errorDescription: String? { message }

    static func unreadable(_ service: String, _ error: Error) -> APIError {
        APIError(message: "\(service) sent a response PullYard couldn’t read. Try again; if it keeps happening, check for an update.", detail: String(describing: error))
    }

    static func http(_ service: String, status: Int, message raw: String?) -> APIError {
        let server = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let said = server?.isEmpty == false ? server : nil
        let technical = "HTTP \(status)" + (said.map { " · \($0)" } ?? "")
        let text: String
        switch status {
        case 401:
            text = "\(service) no longer accepts this account’s token. Sign in again to keep things updating."
        case 429:
            text = "\(service) rate limit reached. Try again in a minute."
        case 403 where said?.lowercased().contains("rate limit") == true:
            text = "\(service) rate limit reached. Try again in a minute."
        case 403:
            text = "\(service) didn’t allow this. The account may not have access, or its token is missing a permission."
        case 404, 410:
            text = "\(service) can’t find this. It may have been moved or deleted, or this account can’t see it."
        case 405:
            text = "\(service) won’t allow this right now."
        case 409:
            text = "\(service) reports a conflict. Refresh and try again."
        case 500...:
            text = "\(service) isn’t responding properly right now. Try again in a minute."
        default:
            text = said.map { "\(service): \($0)" } ?? "\(service) couldn’t complete the request."
        }
        technicalDetails.withLock { cache in
            if cache.count > 64 { cache.removeAll() }
            cache[text] = technical
        }
        return APIError(message: text, status: status, detail: technical)
    }

    static func technicalDetail(for message: String) -> String? {
        technicalDetails.withLock { $0[message] }
    }

    private static let technicalDetails = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
}

private struct GraphQLError: Decodable {
    struct Extensions: Decodable { let code: String? }
    let message: String
    let type: String?
    let extensions: Extensions?

    static let schemaCodes: Set<String> = ["undefinedField", "undefinedType", "argumentNotAccepted", "missingRequiredArguments", "argumentLiteralsIncompatible", "selectionMismatch", "variableNotUsed", "variableMismatch"]

    var isSchema: Bool {
        if let code = extensions?.code { return Self.schemaCodes.contains(code) }
        return message.contains("doesn't exist on type") || message.contains("doesn't accept argument")
    }
}

private struct GraphQLResponse<T: Decodable>: Decodable {
    let data: T?
    let errors: [GraphQLError]?
}

private struct RESTMessage: Decodable {
    let message: String?
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

private struct PolledEntry {
    var value: Any
    var lastModified: String?
    var etag: String?
    var fetchedAt: Date
    var pollInterval: TimeInterval
}

final class GitHubAPI {
    let token: String
    let host: String
    var onRateLimit: ((Date) -> Void)?
    private let session: URLSession
    private let gqlDecoder: JSONDecoder
    private let restDecoder: JSONDecoder
    private let lock = NSLock()
    private var polled: [String: PolledEntry] = [:]
    private var polledGeneration: [String: Int] = [:]
    private var blockedUntil: [String: Date] = [:]

    static let retryDelay: UInt64 = 1_000_000_000
    static let retryBudget: TimeInterval = 45
    static let minRetryTimeout: TimeInterval = 5
    static let retryStatuses: Set<Int> = [502, 503, 504]
    static let retryErrors: Set<URLError.Code> = [.timedOut, .networkConnectionLost]

    init(token: String, host: String = "github.com", protocolClasses: [AnyClass] = []) {
        self.token = token
        self.host = host
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.timeoutIntervalForRequest = 40
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        session = URLSession(configuration: config)
        gqlDecoder = JSONDecoder()
        gqlDecoder.dateDecodingStrategy = .custom { try GitHubAPI.decodeDate($0) }
        restDecoder = JSONDecoder()
        restDecoder.dateDecodingStrategy = .custom { try GitHubAPI.decodeDate($0) }
        restDecoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func decodeDate(_ decoder: Decoder) throws -> Date {
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        if let d = isoPlain.date(from: s) ?? isoFractional.date(from: s) { return d }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Bad date \(s)")
    }

    private func request(_ url: URL, method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("PullYard-macOS", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func perform(_ req: URLRequest, _ kind: RequestKind, _ name: @autoclosure () -> String, retry: Bool, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse, Int?) {
        let isRead = req.httpMethod == nil || req.httpMethod == "GET" || (kind == .graphql && retry)
        let bucket = Self.rateBucket(req.url, kind)
        if isRead, let until = lock.withLock({ blockedUntil[bucket] }), until > Date() {
            throw APIError(message: "GitHub rate limit reached. Requests resume at \(until.formatted(date: .omitted, time: .shortened)).", status: 429)
        }
        let start = Date()
        var attempt = req
        var retried = false
        func retryTimeout() -> TimeInterval? {
            let left = Self.retryBudget - Date().timeIntervalSince(start) - Double(Self.retryDelay) / 1_000_000_000
            return retry && !retried && left >= Self.minRetryTimeout ? min(left, session.configuration.timeoutIntervalForRequest) : nil
        }
        while true {
            do {
                let current = attempt
                let (data, response, id) = try await Diagnostics.measure(kind, name(), url: current.url) { try await session.data(for: current, delegate: delegate) }
                if let http = response as? HTTPURLResponse {
                    noteRateLimit(http, data)
                    if Self.retryStatuses.contains(http.statusCode), let timeout = retryTimeout() {
                        retried = true
                        attempt.timeoutInterval = timeout
                        try await Task.sleep(nanoseconds: Self.retryDelay)
                        continue
                    }
                }
                return (data, response, id)
            } catch let e as URLError where Self.retryErrors.contains(e.code) {
                guard let timeout = retryTimeout() else { throw e }
                retried = true
                attempt.timeoutInterval = timeout
                try await Task.sleep(nanoseconds: Self.retryDelay)
            }
        }
    }

    private func noteRateLimit(_ http: HTTPURLResponse, _ data: Data) {
        guard http.statusCode == 403 || http.statusCode == 429 else { return }
        if let until = Self.rateLimitEnd(http, data) {
            block(http.value(forHTTPHeaderField: "X-RateLimit-Resource") ?? Self.rateBucket(http.url, http.url?.path.hasSuffix("/graphql") == true ? .graphql : .rest), until: until)
        }
    }

    static func rateBucket(_ url: URL?, _ kind: RequestKind) -> String {
        if kind == .graphql { return "graphql" }
        return url?.path.contains("/search/") == true ? "search" : "core"
    }

    private func block(_ bucket: String, until: Date) {
        lock.withLock { if until > (blockedUntil[bucket] ?? .distantPast) { blockedUntil[bucket] = until } }
        onRateLimit?(until)
    }

    static func rateLimitEnd(_ http: HTTPURLResponse, _ data: Data?) -> Date? {
        if let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init) {
            return Date().addingTimeInterval(max(retryAfter, 1))
        }
        let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init).map { Date(timeIntervalSince1970: $0) }
        if http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0", let reset, reset > Date() {
            return reset
        }
        let message = data.flatMap { try? JSONDecoder().decode(RESTMessage.self, from: $0) }?.message?.lowercased() ?? ""
        if message.contains("rate limit") {
            return Date().addingTimeInterval(60)
        }
        return nil
    }

    private func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard !(200..<300).contains(http.statusCode), http.statusCode != 304 else { return }
        let msg = (try? JSONDecoder().decode(RESTMessage.self, from: data))?.message
        throw APIError.http("GitHub", status: http.statusCode, message: msg)
    }

    func graphQL<T: Decodable>(_ query: String, _ variables: [String: Any?] = [:], strict: Bool = false) async throws -> T {
        var req = request(URL(string: host == "github.com" ? "https://api.github.com/graphql" : "https://\(host)/api/graphql")!, method: "POST")
        let vars = variables.compactMapValues { $0 }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": vars])
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let isRead = !query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("mutation")
        let (data, response, recordID) = try await perform(req, .graphql, Diagnostics.graphQLName(query), retry: isRead)
        try check(response, data)
        let decoded: GraphQLResponse<T>
        do {
            decoded = try gqlDecoder.decode(GraphQLResponse<T>.self, from: data)
        } catch {
            if let errs = try? gqlDecoder.decode(GraphQLResponse<EmptyData>.self, from: data).errors, let first = errs.first {
                if let recordID { Diagnostics.shared.annotate(recordID, error: "graphql error") }
                throw APIError(message: GitHubAPI.describe(first), schemaError: errs.contains { $0.isSchema })
            }
            if let recordID { Diagnostics.shared.annotate(recordID, error: "parse error") }
            throw APIError.unreadable("GitHub", error)
        }
        if let errors = decoded.errors, errors.contains(where: { $0.type == "RATE_LIMITED" }), let http = response as? HTTPURLResponse {
            block("graphql", until: Self.rateLimitEnd(http, nil) ?? Date().addingTimeInterval(60))
        }
        if let errors = decoded.errors, let first = errors.first, strict || decoded.data == nil {
            if let recordID { Diagnostics.shared.annotate(recordID, error: "graphql error") }
            throw APIError(message: GitHubAPI.describe(first), schemaError: errors.contains { $0.isSchema })
        }
        if let recordID, decoded.errors?.isEmpty == false { Diagnostics.shared.annotate(recordID, note: "partial") }
        guard let value = decoded.data else { throw APIError(message: "Empty response from GitHub") }
        return value
    }

    private static func describe(_ e: GraphQLError) -> String {
        if e.type == "INSUFFICIENT_SCOPES" {
            return "This GitHub token is missing a permission. Sign in again with a token that has it. GitHub says: \(e.message)"
        }
        return e.message
    }

    private func url(_ path: String) -> URL {
        if path.hasPrefix("http") { return URL(string: path)! }
        return URL(string: (host == "github.com" ? "https://api.github.com" : "https://\(host)/api/v3") + path)!
    }

    func rest<T: Decodable>(_ method: String = "GET", _ path: String, body: [String: Any]? = nil) async throws -> T {
        let (data, _) = try await restRaw(method, path, body: body)
        do {
            return try restDecoder.decode(T.self, from: data)
        } catch {
            throw APIError.unreadable("GitHub", error)
        }
    }

    func send(_ method: String, _ path: String, body: [String: Any]? = nil) async throws {
        _ = try await restRaw(method, path, body: body)
    }

    @discardableResult
    func restRaw(_ method: String, _ path: String, body: [String: Any]? = nil, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var req = request(url(path), method: method)
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
        let (data, response, _) = try await perform(req, .rest, Diagnostics.restName(method, req.url), retry: method == "GET")
        try check(response, data)
        return (data, response as! HTTPURLResponse)
    }

    func restPolled<T: Decodable>(_ path: String, live: Bool) async throws -> T {
        let (cached, generation) = lock.withLock { () -> (PolledEntry?, Int) in
            let g = polledGeneration[path, default: 0]
            polledGeneration[path] = g
            return (polled[path], g)
        }
        if live, let cached, let value = cached.value as? T, Date() < cached.fetchedAt.addingTimeInterval(cached.pollInterval) {
            return value
        }
        var conditional: [String: String] = [:]
        if let cached {
            conditional["If-None-Match"] = cached.etag
            conditional["If-Modified-Since"] = cached.lastModified
        }
        let (data, http) = try await restRaw("GET", path, headers: conditional)
        let interval = http.value(forHTTPHeaderField: "X-Poll-Interval").flatMap(TimeInterval.init) ?? 0
        if http.statusCode == 304, let cached, let value = cached.value as? T {
            let current = lock.withLock { () -> Bool in
                guard polledGeneration[path] == generation else { return false }
                polled[path]?.fetchedAt = Date()
                polled[path]?.pollInterval = interval
                return true
            }
            guard current else { throw CancellationError() }
            return value
        }
        let value: T
        do {
            value = try restDecoder.decode(T.self, from: data)
        } catch {
            throw APIError.unreadable("GitHub", error)
        }
        let entry = PolledEntry(value: value, lastModified: http.value(forHTTPHeaderField: "Last-Modified"), etag: http.value(forHTTPHeaderField: "ETag"), fetchedAt: Date(), pollInterval: interval)
        let current = lock.withLock { () -> Bool in
            guard polledGeneration[path] == generation else { return false }
            polled[path] = entry
            return true
        }
        guard current else { throw CancellationError() }
        return value
    }

    func forgetPolled(prefix: String) {
        lock.withLock {
            polled = polled.filter { !$0.key.hasPrefix(prefix) }
            for key in polledGeneration.keys where key.hasPrefix(prefix) { polledGeneration[key, default: 0] += 1 }
        }
    }

    func redirectTarget(_ path: String) async throws -> URL {
        let req = request(url(path), method: "GET")
        let (data, response, _) = try await perform(req, .rest, Diagnostics.restName("GET", req.url), retry: true, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw APIError(message: "No response") }
        if (300..<400).contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location"), let u = URL(string: loc) {
            return u
        }
        try check(response, data)
        throw APIError(message: "Log unavailable")
    }

    func plainTail(_ url: URL, maxBytes: Int) async throws -> String {
        var req = URLRequest(url: url)
        req.setValue("bytes=-\(maxBytes)", forHTTPHeaderField: "Range")
        var dropped = false
        let (data, response) = try await Diagnostics.track(.rest, "GET {job-log}", url: url, authenticated: false) {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var body = Data()
                for try await b in bytes where body.count < 16_384 { body.append(b) }
                return (body, response)
            }
            var buffer = Data()
            var chunk: [UInt8] = []
            chunk.reserveCapacity(65_536)
            for try await b in bytes {
                chunk.append(b)
                guard chunk.count == 65_536 else { continue }
                try Task.checkCancellation()
                buffer.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                if buffer.count > maxBytes * 2 {
                    buffer = Data(buffer.suffix(maxBytes))
                    dropped = true
                }
            }
            buffer.append(contentsOf: chunk)
            if buffer.count > maxBytes {
                buffer = Data(buffer.suffix(maxBytes))
                dropped = true
            }
            return (buffer, response)
        }
        if (response as? HTTPURLResponse)?.statusCode == 416 { return "" }
        try check(response, data)
        var text = String(decoding: data, as: UTF8.self)
        if dropped || (response as? HTTPURLResponse)?.statusCode == 206, data.count >= maxBytes, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        return text
    }

    func plain(_ url: URL) async throws -> String {
        let (data, response) = try await Diagnostics.track(.rest, "GET {job-log}", url: url, authenticated: false) { try await URLSession.shared.data(from: url) }
        try check(response, data)
        return String(decoding: data, as: UTF8.self)
    }
}

struct EmptyData: Decodable {}
