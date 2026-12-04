import CryptoKit
import Foundation
import IrohLib
import Network
import Security
import SwiftUI
import UIKit

struct PairedMac: Codable, Equatable {
    let id: String
    var name: String
    let key: String
    var hosts: [String]
    var port: UInt16
    var manualHost: String?
    var iroh: String?
}

struct AgentChat: Identifiable, Equatable {
    let id: String
    var title: String
    var items: [PYLinkItem] = []
    var state = PYLinkSessionState(running: false, busy: false, status: nil, error: nil, pending: [])
    var aliases: [String: String] = [:]
    var received = false
    var older: [PYLinkItem] = []
    var hasOlder = false
    var loadingOlder = false

    func remoteID(_ displayID: String) -> String {
        aliases.first { $0.value == displayID }?.key ?? displayID
    }
}

extension PYLinkItem {
    func with(id: String) -> PYLinkItem {
        PYLinkItem(id: id, kind: kind, text: text, tool: tool, status: status, permission: permission, files: files, media: media, steps: steps, at: at, duration: duration, queued: queued)
    }
}

@MainActor
final class AgentBadge: ObservableObject {
    static let shared = AgentBadge()
    @Published var count = 0
}

@MainActor
final class LinkClient: ObservableObject {
    enum Status: Equatable { case unpaired, offline, connecting, connected(String), failed(String) }

    static let shared = LinkClient()

    @Published private(set) var mac: PairedMac? = LinkClient.loadMac()
    @Published private(set) var status: Status = .unpaired
    @Published private(set) var sessions: [PYLinkSession] = [] {
        didSet {
            let waiting = sessions.filter { $0.state == "waiting" }.count
            if AgentBadge.shared.count != waiting { AgentBadge.shared.count = waiting }
            AgentNotifier.update(sessions, titles: prefs, viewing: viewing, mac: macName)
        }
    }
    @Published private(set) var chats: [String: AgentChat] = [:]
    @Published private(set) var viaInternet = false
    @Published private(set) var history: [PYLinkSession] = []
    @Published private(set) var options: PYLinkOptions?
    @Published private(set) var prefs = PYLinkPrefs(pinned: [], titles: [:])
    var viewing: String?

    private var channel: PYLinkChannel?
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "pullyard.link.client")
    private var waiting: [String: CheckedContinuation<PYLinkMessage, Error>] = [:]
    private var subscriptions: Set<String> = []
    private var outbox: [PYLinkMessage] = []
    @Published private(set) var queued: Set<String> = []
    private var connectTask: Task<Void, Error>?
    private var irohEndpoint: Endpoint?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTimer: Task<Void, Never>?
    private var irohBinding: Task<Endpoint, Error>?
    private let pathMonitor = NWPathMonitor()
    private var onLocalNetwork = true
    private lazy var identity: Curve25519.KeyAgreement.PrivateKey = LinkClient.loadIdentity()

    private init() {
        status = mac == nil ? .unpaired : .offline
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let local = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in self?.onLocalNetwork = local }
        }
        pathMonitor.start(queue: queue)
    }

    var connectTaskRunning: Bool { connectTask != nil }

    var isConnected: Bool { if case .connected = status { return true }; return false }
    var macName: String { mac?.name ?? "Mac" }

    func pair(_ pairing: PYLinkPairing) async throws {
        disconnect()
        connectTask?.cancel()
        connectTask = nil
        let candidate = PairedMac(id: pairing.id, name: pairing.name, key: pairing.key, hosts: pairing.hosts, port: pairing.port, manualHost: mac?.manualHost, iroh: pairing.iroh)
        try await connect(to: candidate, pairingCode: pairing.code)
        mac = candidate
        save()
    }

    func unpair() {
        disconnect()
        mac = nil
        sessions = []
        history = []
        chats = [:]
        options = nil
        prefs = PYLinkPrefs(pinned: [], titles: [:])
        UserDefaults.standard.removeObject(forKey: "link.mac")
        status = .unpaired
        if let endpoint = irohEndpoint { Task { try? await endpoint.close() } }
        irohEndpoint = nil
        irohBinding = nil
    }

    func setManualHost(_ host: String) {
        guard var current = mac else { return }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        current.manualHost = trimmed.isEmpty ? nil : trimmed
        mac = current
        save()
    }

    func connectIfNeeded() {
        Task { try? await ensureConnected() }
    }

    func ensureConnected() async throws {
        if channel != nil, isConnected { return }
        if let running = connectTask { return try await running.value }
        guard let mac else { throw LinkError.notPaired }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try await self.connect(to: mac, pairingCode: nil)
        }
        connectTask = task
        defer { if connectTask == task { connectTask = nil } }
        try await task.value
    }

    func enterBackground() {
        guard AgentActivities.hasActive, channel != nil else { disconnect(); return }
        endBackground(disconnect: false)
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "pullyard.agent.activity") { [weak self] in
            Task { @MainActor in self?.endBackground(disconnect: true) }
        }
        backgroundTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled else { return }
            self?.endBackground(disconnect: true)
        }
    }

    func enterForeground() {
        endBackground(disconnect: false)
    }

    private func endBackground(disconnect shouldDisconnect: Bool) {
        backgroundTimer?.cancel()
        backgroundTimer = nil
        if shouldDisconnect { disconnect() }
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    func disconnect() {
        channel?.close(nil)
        channel = nil
        browser?.cancel()
        browser = nil
        viaInternet = false
        if mac != nil { status = .offline }
        for continuation in waiting.values { continuation.resume(throwing: LinkError.disconnected) }
        waiting = [:]
    }

    func refreshSessions() async {
        if !isConnected { try? await ensureConnected() }
        guard let reply = try? await request(PYLinkMessage(type: "list")) else { return }
        sessions = reply.sessions ?? []
    }

    func loadHistory() async {
        if !isConnected { try? await ensureConnected() }
        guard let reply = try? await request(PYLinkMessage(type: "history"), timeout: 30) else { return }
        if let next = reply.prefs { prefs = next }
        history = reply.sessions ?? history
    }

    func loadOptions() async {
        if !isConnected { try? await ensureConnected() }
        guard let reply = try? await request(PYLinkMessage(type: "options"), timeout: 20), reply.error == nil, let next = reply.options else { return }
        options = next
        if let next = reply.prefs { prefs = next }
    }

    func title(_ session: PYLinkSession) -> String { prefs.title(for: session) }

    func isPinned(_ session: PYLinkSession) -> Bool { prefs.isPinned(session) }

    func canPin(_ session: PYLinkSession) -> Bool { !(session.sessionID ?? session.id).isEmpty }

    func account(_ id: String?) -> PYLinkAccount? {
        options?.accounts.first { $0.id == (id ?? "default") }
    }

    func setPinned(_ session: PYLinkSession, _ pinned: Bool) async throws {
        if !isConnected { try await ensureConnected() }
        let key = session.sessionID ?? session.id
        let previous = prefs
        if pinned, !prefs.pinned.contains(key) { prefs.pinned.insert(key, at: 0) }
        if !pinned { prefs.pinned.removeAll { $0 == key } }
        var message = PYLinkMessage(type: "pin")
        message.session = session.id
        message.pinned = pinned
        do {
            let reply = try await request(message, timeout: 20)
            if let error = reply.error { throw LinkError.remote(error) }
            apply(reply)
        } catch {
            prefs = previous
            throw error
        }
    }

    func rename(_ session: PYLinkSession, to title: String) async throws {
        if !isConnected { try await ensureConnected() }
        let key = session.sessionID ?? session.id
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = prefs
        if !key.isEmpty { prefs.titles[key] = trimmed.isEmpty ? nil : trimmed }
        var message = PYLinkMessage(type: "rename")
        message.session = session.id
        message.text = trimmed
        do {
            let reply = try await request(message, timeout: 20)
            if let error = reply.error { throw LinkError.remote(error) }
            apply(reply)
        } catch {
            prefs = previous
            throw error
        }
    }

    private func apply(_ reply: PYLinkMessage) {
        if let next = reply.prefs { prefs = next }
        if let next = reply.sessions { sessions = next }
    }

    func startSession(folder: String?, account: String?, environment: String?, prompt: String?) async throws -> String {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "new")
        message.folder = folder
        message.account = account
        message.environment = environment
        message.text = prompt
        let reply = try await request(message, timeout: 60)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let session = reply.session else { throw LinkError.remote("Update PullYard on your Mac to start sessions from the iPhone.") }
        sessions = reply.sessions ?? sessions
        subscriptions.insert(session)
        AgentActivities.track(session)
        AgentNotifier.prepare()
        let name = prompt.map { String($0.prefix(48)) } ?? "New session"
        if chats[session] == nil { chats[session] = AgentChat(id: session, title: sessions.first { $0.id == session }?.title ?? name) }
        return session
    }

    func reply(_ text: String, to session: String, requestID: String?) async throws {
        if !isConnected { try await ensureConnected() }
        guard let channel else { throw LinkError.disconnected }
        var message = PYLinkMessage(type: "send")
        message.session = session
        message.text = text
        message.requestID = requestID
        channel.send(json: message)
        AgentActivities.track(session)
        if let requestID {
            chats[session]?.state.pending.removeAll { $0.id == requestID }
            AgentActivities.answered(session)
        } else {
            chats[session]?.items.append(PYLinkItem(id: "local-\(UUID().uuidString)", kind: "user", text: text))
        }
    }

    func fork(_ id: String) async throws -> String {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "fork")
        message.session = id
        let reply = try await request(message, timeout: 60)
        if let error = reply.error { throw LinkError.remote(error) }
        guard reply.type == "started", let session = reply.session else { throw LinkError.remote(L("Update PullYard on your Mac to fork sessions.")) }
        sessions = reply.sessions ?? sessions
        subscriptions.insert(session)
        AgentActivities.track(session)
        if chats[session] == nil { chats[session] = AgentChat(id: session, title: chats[id]?.title ?? "Agent") }
        return session
    }

    func resume(_ id: String) async throws -> String {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "resume")
        message.session = id
        let reply = try await request(message, timeout: 60)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let session = reply.session else { throw LinkError.remote("The Mac didn't return a session.") }
        sessions = reply.sessions ?? sessions
        subscriptions.insert(session)
        AgentActivities.track(session)
        AgentNotifier.prepare()
        if chats[session] == nil { chats[session] = AgentChat(id: session, title: history.first { $0.id == id }?.title ?? "Agent") }
        return session
    }

    func previewFix(repo: String, number: Int, kind: String, text: String?) async throws -> (name: String, prompt: String) {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "preview")
        message.repo = repo
        message.number = number
        message.kind = kind
        message.text = text
        let reply = try await request(message, timeout: 60)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let prompt = reply.prompt else { throw LinkError.remote("The Mac didn't return a prompt.") }
        return (reply.text ?? "", prompt)
    }

    func startFix(repo: String, number: Int, kind: String, text: String?, prompt: String? = nil, account: String? = nil, environment: String? = nil) async throws -> String {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "fix")
        message.repo = repo
        message.number = number
        message.kind = kind
        message.text = text
        message.prompt = prompt
        message.account = account
        message.environment = environment
        let reply = try await request(message, timeout: 90)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let session = reply.session else { throw LinkError.remote("The Mac didn't return a session.") }
        sessions = reply.sessions ?? sessions
        subscriptions.insert(session)
        AgentActivities.track(session)
        AgentNotifier.prepare()
        if chats[session] == nil { chats[session] = AgentChat(id: session, title: "Agent") }
        return session
    }

    func subscribe(_ session: String) {
        subscriptions.insert(session)
        if chats[session] == nil { chats[session] = AgentChat(id: session, title: sessions.first { $0.id == session }?.title ?? "Agent") }
        var message = PYLinkMessage(type: "subscribe")
        message.session = session
        channel?.send(json: message)
    }

    func unsubscribe(_ session: String) {
        subscriptions.remove(session)
        var message = PYLinkMessage(type: "unsubscribe")
        message.session = session
        channel?.send(json: message)
    }

    func send(_ text: String, attachments: [AgentAttachment] = [], localID: String? = nil, to session: String) {
        var message = PYLinkMessage(type: "send")
        message.session = session
        message.text = text
        if !attachments.isEmpty { message.attachments = attachments.map(\.payload) }
        let id = localID ?? "local-\(UUID().uuidString)"
        if let channel, isConnected {
            channel.send(json: message)
        } else {
            message.id = id
            outbox.append(message)
            queued.insert(id)
            connectIfNeeded()
        }
        AgentActivities.track(session)
        do {
            if !attachments.isEmpty { AgentMediaStore.shared.remember(attachments, for: id) }
            chats[session]?.items.append(PYLinkItem(id: id, kind: "user", text: text, files: attachments.isEmpty ? nil : attachments.map { $0.isImage ? "image" : $0.name }))
        }
    }

    func respondRemote(session: String, requestID: String, allow: Bool) async throws {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "permission")
        message.session = session
        message.requestID = requestID
        message.allow = allow
        message.always = false
        guard let channel else { throw LinkError.disconnected }
        channel.send(json: message)
        chats[session]?.state.pending.removeAll { $0.id == requestID }
        AgentActivities.answered(session)
    }

    func respond(_ permission: PYLinkPermission, allow: Bool, always: Bool = false, answers: [String: String]? = nil, mode: String? = nil, in session: String) {
        var message = PYLinkMessage(type: "permission")
        message.session = session
        message.requestID = permission.id
        message.allow = allow
        message.always = always
        message.answers = answers
        message.mode = mode
        channel?.send(json: message)
        chats[session]?.state.pending.removeAll { $0.id == permission.id }
    }

    func close(_ session: String) async throws {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "close")
        message.session = session
        let reply = try await request(message, timeout: 20)
        if let error = reply.error { throw LinkError.remote(error) }
        subscriptions.remove(session)
        sessions = reply.sessions ?? sessions.filter { $0.id != session }
        chats[session] = nil
        AgentActivities.close(session)
    }

    func edit(_ item: PYLinkItem, text: String, in session: String) async throws -> String {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "edit")
        message.session = session
        message.text = text
        message.replacesItem = chats[session]?.remoteID(item.id) ?? item.id
        let reply = try await request(message, timeout: 30)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let next = reply.session else { throw LinkError.remote("The Mac didn't return the edited session.") }
        sessions = reply.sessions ?? sessions
        subscriptions.remove(session)
        subscriptions.insert(next)
        AgentActivities.track(next)
        if chats[next] == nil, let old = chats[session] {
            var copy = AgentChat(id: next, title: old.title)
            if let index = old.items.firstIndex(where: { $0.id == item.id }) {
                copy.items = old.items[..<index].map { $0.id.hasPrefix("local-") ? $0.with(id: old.remoteID($0.id)) : $0 } + [PYLinkItem(id: "local-\(UUID().uuidString)", kind: "user", text: text)]
            }
            chats[next] = copy
        }
        return next
    }

    func importJira() async throws -> Int {
        if !isConnected { try await ensureConnected() }
        let reply = try await request(PYLinkMessage(type: "jira"), timeout: 20)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let bundle = reply.jira else { throw LinkError.remote("Update PullYard on your Mac to share Jira.") }
        JiraStore.shared.importBundle(bundle)
        return bundle.connections.count
    }

    func diff(_ item: PYLinkItem, in session: String) async throws -> PYLinkDiff {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "diff")
        message.session = session
        message.replacesItem = item.id
        let reply = try await request(message, timeout: 30)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let diff = reply.diff else { throw LinkError.remote("Update PullYard on your Mac to see changes.") }
        return diff
    }

    func projectFiles(_ query: String, in session: String) async -> [String] {
        guard isConnected else { return [] }
        var message = PYLinkMessage(type: "files")
        message.session = session
        message.text = query
        guard let reply = try? await request(message, timeout: 15), reply.type == "files" else { return [] }
        return reply.paths ?? []
    }

    func queue(_ item: PYLinkItem, now: Bool, in session: String) {
        var message = PYLinkMessage(type: "queue")
        message.session = session
        message.replacesItem = chats[session]?.remoteID(item.id) ?? item.id
        message.kind = now ? "now" : "remove"
        channel?.send(json: message)
        if !now { chats[session]?.items.removeAll { $0.id == item.id } }
    }

    func discardQueued(_ itemID: String, in session: String) {
        outbox.removeAll { $0.id == itemID }
        queued.remove(itemID)
        chats[session]?.items.removeAll { $0.id == itemID }
    }

    private func flushOutbox() {
        guard let channel, !outbox.isEmpty else { return }
        let pending = outbox
        outbox = []
        for var message in pending {
            if let id = message.id { queued.remove(id) }
            message.id = nil
            channel.send(json: message)
        }
    }

    func loadOlder(_ session: String) async {
        guard var chat = chats[session], chat.hasOlder, !chat.loadingOlder, isConnected else { return }
        guard let first = chat.older.first ?? chat.items.first(where: { !$0.id.hasPrefix("local-") || chat.aliases.values.contains($0.id) }) else { return }
        chat.loadingOlder = true
        chats[session] = chat
        var message = PYLinkMessage(type: "older")
        message.session = session
        message.replacesItem = chat.remoteID(first.id)
        let reply = try? await request(message, timeout: 20)
        guard var current = chats[session] else { return }
        current.loadingOlder = false
        if let reply, reply.type == "older" {
            let known = Set(current.older.map(\.id) + current.items.map(\.id))
            current.older = (reply.items ?? []).filter { !known.contains($0.id) } + current.older
            current.hasOlder = reply.more ?? false
        } else if reply != nil {
            current.hasOlder = false
        }
        chats[session] = current
    }

    func configure(_ session: String, model: String? = nil, effort: String? = nil, mode: String? = nil, worktree: Bool? = nil) {
        var message = PYLinkMessage(type: "configure")
        message.session = session
        message.model = model
        message.effort = effort
        message.mode = mode
        message.worktree = worktree
        channel?.send(json: message)
        guard var config = chats[session]?.state.config else { return }
        if let model {
            config.model = model
            if let efforts = config.models.first(where: { $0.id == model })?.efforts, !config.effort.isEmpty, !efforts.contains(config.effort) { config.effort = "" }
        }
        if let effort { config.effort = effort }
        if let mode { config.mode = mode }
        if let worktree, config.worktree != nil { config.worktree = worktree }
        chats[session]?.state.config = config
    }

    func media(_ media: PYLinkMedia, item: String, in session: String, thumb: Bool) async throws -> PYLinkAttachment {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "media")
        message.session = session
        message.replacesItem = chats[session]?.remoteID(item) ?? item
        message.media = media.id
        message.thumb = thumb
        let reply = try await request(message, timeout: thumb ? 30 : 120)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let attachment = reply.attachments?.first else { throw LinkError.remote(L("Update PullYard on your Mac to open files from the chat.")) }
        return attachment
    }

    func toolDetail(_ item: PYLinkItem, in session: String) async throws -> (input: String, output: String, children: [PYLinkItem]) {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "tool")
        message.session = session
        message.replacesItem = item.id
        let reply = try await request(message, timeout: 30)
        if let error = reply.error { throw LinkError.remote(error) }
        guard reply.type == "tool" else { throw LinkError.remote(L("Update PullYard on your Mac to see step details.")) }
        return (reply.prompt ?? "", reply.text ?? "", reply.items ?? [])
    }

    func transcribe(_ audio: Data, mediaType: String, language: String?) async throws -> String {
        if !isConnected { try await ensureConnected() }
        var message = PYLinkMessage(type: "transcribe")
        message.audio = PYLinkAttachment(name: "dictation.m4a", mediaType: mediaType, data: audio)
        message.language = language
        let reply = try await request(message, timeout: 120)
        if let error = reply.error { throw LinkError.remote(error) }
        guard let text = reply.text, !text.isEmpty else { throw LinkError.remote(L("Update PullYard on your Mac to dictate with Whisper.")) }
        return text
    }

    func stop(_ session: String) {
        var message = PYLinkMessage(type: "stop")
        message.session = session
        channel?.send(json: message)
    }

    private func request(_ message: PYLinkMessage, timeout: Double = 15) async throws -> PYLinkMessage {
        guard let channel else { throw LinkError.disconnected }
        var message = message
        let id = UUID().uuidString
        message.id = id
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            channel.send(json: message)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, let pending = self.waiting.removeValue(forKey: id) else { return }
                pending.resume(throwing: LinkError.timeout)
            }
        }
    }

    private func connect(to mac: PairedMac, pairingCode: String?) async throws {
        status = .connecting
        var lastError: Error = LinkError.unreachable
        for route in await routes(for: mac) {
            do {
                let timeout: Double = if case .internet = route { 15 } else { 5 }
                try await handshake(channel: channel(for: route), mac: mac, pairingCode: pairingCode, timeout: timeout)
                if case .internet = route { viaInternet = true } else { viaInternet = false }
                status = .connected(mac.name)
                for session in subscriptions { subscribe(session) }
                flushOutbox()
                if let reply = try? await request(PYLinkMessage(type: "list")) { sessions = reply.sessions ?? sessions }
                Task { await loadOptions() }
                return
            } catch let error as LinkError {
                lastError = error
                if case .rejected = error { break }
            } catch {
                lastError = error
            }
        }
        status = .failed(lastError.localizedDescription)
        throw lastError
    }

    private enum Route {
        case local(NWEndpoint)
        case internet(String)
    }

    private func routes(for mac: PairedMac) async -> [Route] {
        var result: [Route] = []
        if !onLocalNetwork, let iroh = mac.iroh { result.append(.internet(iroh)) }
        if onLocalNetwork, let found = await discover(macID: mac.id) { result.append(.local(found)) }
        if let manual = mac.manualHost {
            let parts = manual.split(separator: ":")
            let host = String(parts.first ?? "")
            let port = parts.count > 1 ? UInt16(parts[1]) ?? mac.port : mac.port
            if let nwPort = NWEndpoint.Port(rawValue: port), !host.isEmpty { result.append(.local(.hostPort(host: NWEndpoint.Host(host), port: nwPort))) }
        }
        if onLocalNetwork, let iroh = mac.iroh { result.append(.internet(iroh)) }
        if onLocalNetwork, let port = NWEndpoint.Port(rawValue: mac.port) {
            result += mac.hosts.map { .local(.hostPort(host: NWEndpoint.Host($0), port: port)) }
        }
        return result
    }

    private func channel(for route: Route) async throws -> PYLinkChannel {
        switch route {
        case let .local(endpoint):
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            return PYLinkChannel(connection: NWConnection(to: endpoint, using: parameters), isServer: false, queue: queue)
        case let .internet(id):
            let endpoint = try await irohClient()
            let target = try EndpointId.fromString(s: id)
            let connection = try await Self.withTimeout(20) {
                try await endpoint.connect(addr: EndpointAddr(id: target, relayUrl: nil, addresses: []), alpn: PYLink.irohALPN)
            }
            let stream = try await connection.openBi()
            return PYLinkChannel(pipe: PYLinkIrohPipe(connection: connection, stream: stream), isServer: false)
        }
    }

    private func irohClient() async throws -> Endpoint {
        if let irohEndpoint { return irohEndpoint }
        if let irohBinding { return try await irohBinding.value }
        let binding = Task { try await Endpoint.bind(options: EndpointOptions(preset: presetN0())) }
        irohBinding = binding
        do {
            let endpoint = try await binding.value
            irohEndpoint = endpoint
            irohBinding = nil
            return endpoint
        } catch {
            irohBinding = nil
            throw error
        }
    }

    private static func withTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw LinkError.unreachable
            }
            guard let first = try await group.next() else { throw LinkError.unreachable }
            group.cancelAll()
            return first
        }
    }

    private func discover(macID: String) async -> NWEndpoint? {
        await withCheckedContinuation { continuation in
            let parameters = NWParameters()
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: PYLink.serviceType, domain: nil), using: parameters)
            var finished = false
            let finish: (NWEndpoint?) -> Void = { endpoint in
                guard !finished else { return }
                finished = true
                browser.cancel()
                continuation.resume(returning: endpoint)
            }
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    if case let .bonjour(record) = result.metadata, record["id"] == macID { finish(result.endpoint); return }
                }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.5) { finish(nil) }
        }
    }

    private func handshake(channel: PYLinkChannel, mac: PairedMac, pairingCode: String?, timeout: Double) async throws {
        guard let macKey = PYLinkCrypto.publicKey(mac.key) else {
            channel.close(nil)
            throw LinkError.rejected("Invalid pairing key.")
        }
        let identity = self.identity
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let authKey: SymmetricKey
        do { authKey = try PYLinkCrypto.authKey(privateKey: identity, peer: macKey) } catch {
            channel.close(nil)
            throw LinkError.rejected("Invalid pairing key.")
        }
        var greeting = PYLinkHello(v: PYLink.version, deviceID: Self.deviceID, deviceName: UIDevice.current.name, deviceKey: PYLinkCrypto.publicKeyString(identity), nonce: PYLinkCrypto.nonce(), ephemeral: PYLinkCrypto.publicKeyString(ephemeral), pairing: pairingCode != nil ? true : nil)
        greeting.proof = PYLinkCrypto.proof(greeting.proofParts(code: pairingCode ?? ""), key: authKey)
        let hello: Result<PYLinkHelloReply, Error> = await withCheckedContinuation { continuation in
            var done = false
            let complete: (Result<PYLinkHelloReply, Error>) -> Void = { result in
                guard !done else { return }
                done = true
                continuation.resume(returning: result)
            }
            channel.onFrame = { data in
                guard let reply = try? JSONDecoder().decode(PYLinkHelloReply.self, from: data) else { complete(.failure(LinkError.unreachable)); return }
                complete(.success(reply))
            }
            channel.onClose = { _ in complete(.failure(LinkError.unreachable)) }
            channel.start()
            channel.send(json: greeting)
            self.queue.asyncAfter(deadline: .now() + timeout) { complete(.failure(LinkError.timeout)) }
        }
        guard case let .success(reply) = hello else {
            channel.close(nil)
            if case let .failure(error) = hello { throw error }
            throw LinkError.unreachable
        }
        guard PYLinkCrypto.verify(reply.proof, parts: reply.proofParts(hello: greeting), key: authKey) else {
            channel.close(nil)
            throw LinkError.rejected(reply.proof == nil ? "Update PullYard on your Mac to connect." : "Couldn't verify your Mac. Pair again from Settings → Mac.")
        }
        guard reply.ok, reply.desktopID == mac.id else {
            channel.close(nil)
            throw LinkError.rejected(reply.reason ?? "The Mac refused the connection.")
        }
        guard let peerEphemeral = reply.ephemeral.flatMap(PYLinkCrypto.publicKey),
              let key = try? PYLinkCrypto.sessionKey(identity: identity, peer: macKey, ephemeral: ephemeral, peerEphemeral: peerEphemeral, clientNonce: greeting.nonce, serverNonce: reply.nonce) else {
            channel.close(nil)
            throw LinkError.rejected("Couldn't set up an encrypted connection.")
        }
        channel.onFrame = { [weak self] data in
            Task { @MainActor in self?.receive(data) }
        }
        channel.encrypt(with: key)
        channel.onClose = { [weak self, weak channel] _ in
            Task { @MainActor in
                guard let self, let channel, self.channel === channel else { return }
                self.channel = nil
                if self.mac != nil { self.status = .offline }
            }
        }
        self.channel?.close(nil)
        self.channel = channel
        if var current = self.mac, current.id == mac.id, current.name != reply.desktopName {
            current.name = reply.desktopName
            self.mac = current
            save()
        }
    }

    private func receive(_ data: Data) {
        guard let message = try? JSONDecoder().decode(PYLinkMessage.self, from: data) else { return }
        if let id = message.id, let continuation = waiting.removeValue(forKey: id) {
            continuation.resume(returning: message)
            if message.type != "started" { return }
        }
        switch message.type {
        case "snapshot", "update":
            guard let session = message.session else { return }
            var chat = chats[session] ?? AgentChat(id: session, title: message.text ?? "Agent")
            if let title = message.text { chat.title = title }
            let previous = chat
            var aliases = chat.aliases
            let reverse = Dictionary(aliases.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            var byID: [String: PYLinkItem] = [:]
            var existing: [String] = []
            var pendingLocals: [PYLinkItem] = []
            for item in chat.items {
                if item.id.hasPrefix("local-") {
                    if let remote = reverse[item.id] {
                        byID[remote] = item.with(id: remote)
                        existing.append(remote)
                    } else {
                        pendingLocals.append(item)
                    }
                } else {
                    byID[item.id] = item
                    existing.append(item.id)
                }
            }
            for item in message.items ?? [] {
                if byID[item.id] == nil, item.kind == "user", aliases[item.id] == nil,
                   let local = pendingLocals.first(where: { Self.echoes(item, $0) }) {
                    aliases[item.id] = local.id
                    pendingLocals.removeAll { $0.id == local.id }
                }
                byID[item.id] = item
            }
            let composed: [PYLinkItem]
            if let order = message.order {
                let kept = Set(order)
                let remoteBefore = existing
                let hadOlder = !chat.older.isEmpty
                if let firstKept = remoteBefore.firstIndex(where: { kept.contains($0) }) {
                    let dropped = remoteBefore[..<firstKept].compactMap { id in byID[id].map { item in aliases[id].map { item.with(id: $0) } ?? item } }
                    let known = Set(chat.older.map(\.id))
                    chat.older += dropped.filter { !known.contains($0.id) }
                } else if !remoteBefore.isEmpty {
                    chat.older = []
                }
                if let more = message.more, !hadOlder { chat.hasOlder = more }
                composed = order.compactMap { byID[$0] }
                aliases = aliases.filter { order.contains($0.key) }
            } else {
                let added = (message.items ?? []).map(\.id).filter { !existing.contains($0) }
                composed = (existing + added).compactMap { byID[$0] }
            }
            chat.items = composed.map { item in aliases[item.id].map { item.with(id: $0) } ?? item } + pendingLocals
            chat.aliases = aliases
            if let state = message.state { chat.state = state }
            chat.received = true
            let inserted = chat.items.count - previous.items.count
            let stateMoved = previous.state.busy != chat.state.busy || previous.state.pending.count != chat.state.pending.count
            if !previous.items.isEmpty, inserted >= 0, inserted <= 3, inserted > 0 || stateMoved {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.88)) { chats[session] = chat }
            } else {
                chats[session] = chat
            }
            AgentActivities.sync(session: session, chat: chat, mac: macName)
        case "sessions":
            sessions = message.sessions ?? sessions
        case "prefs":
            if let next = message.prefs { prefs = next }
            if let next = message.sessions { sessions = next }
        default:
            break
        }
    }

    private static func echoes(_ remote: PYLinkItem, _ local: PYLinkItem) -> Bool {
        let text = local.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return local.files != nil && remote.files != nil || remote.text.hasPrefix("Files attached from the iPhone") }
        return remote.text == text || remote.text.hasPrefix(text)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(mac) { UserDefaults.standard.set(data, forKey: "link.mac") }
    }

    private static func loadMac() -> PairedMac? {
        guard let data = UserDefaults.standard.data(forKey: "link.mac") else { return nil }
        return try? JSONDecoder().decode(PairedMac.self, from: data)
    }

    private static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "link.deviceID") { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "link.deviceID")
        return id
    }

    private static func loadIdentity() -> Curve25519.KeyAgreement.PrivateKey {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.pullyard.mobile.link", kSecAttrAccount as String: "identity"]
        var query = base
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data, let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        var add = base
        add[kSecValueData as String] = key.rawRepresentation
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
        return key
    }
}

enum LinkError: LocalizedError {
    case notPaired, disconnected, timeout, unreachable, rejected(String), remote(String)

    var errorDescription: String? {
        switch self {
        case .notPaired: "Pair this iPhone with PullYard on your Mac first: Settings → Mac."
        case .disconnected: "The connection to your Mac was lost."
        case .timeout: "Your Mac didn't answer in time."
        case .unreachable: "Can't reach your Mac. Make sure PullYard is open on it with iPhone access on. Without Connect from anywhere both need the same Wi‑Fi or VPN."
        case let .rejected(reason): reason
        case let .remote(reason): reason
        }
    }
}
