import CryptoKit
import Foundation
#if canImport(IrohLib)
import IrohLib
#endif
import Network
import Observation
import Security

struct PYLinkDevice: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    let key: String
    let added: Date
    var lastSeen: Date?
}

struct PYLinkAccess {
    static let revealedKey = "link.revealed"
    static let enabledKey = "link.enabled"

    private let defaults: UserDefaults
    private(set) var revealed: Bool
    private(set) var enabled: Bool

    var allowsServer: Bool { revealed && enabled }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        revealed = defaults.bool(forKey: Self.revealedKey)
        enabled = revealed && defaults.bool(forKey: Self.enabledKey)
    }

    mutating func reveal() {
        guard !revealed else { return }
        setStoredEnabled(false)
        revealed = true
        defaults.set(true, forKey: Self.revealedKey)
    }

    mutating func hide() {
        setStoredEnabled(false)
        revealed = false
        defaults.set(false, forKey: Self.revealedKey)
    }

    mutating func setEnabled(_ value: Bool) {
        guard revealed else { return }
        setStoredEnabled(value)
    }

    private mutating func setStoredEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
    }
}

struct PYLinkRevealClicks {
    static let needed = 7
    static let maxGap: TimeInterval = 2

    private var count = 0
    private var last = Date.distantPast

    mutating func click(at now: Date = .now) -> Bool {
        count = now.timeIntervalSince(last) <= Self.maxGap ? count + 1 : 1
        last = now
        guard count >= Self.needed else { return false }
        count = 0
        return true
    }
}

@Observable
@MainActor
final class PYLinkServer {
    static let shared = PYLinkServer()

    private static let devicesKey = "link.devices"
    private static let desktopIDKey = "link.desktopID"
    private static let internetKey = "link.internet"

    private var access = PYLinkAccess(defaults: .standard)
    var revealed: Bool { access.revealed }
    var enabled: Bool {
        get { access.enabled }
        set {
            access.setEnabled(newValue)
            access.allowsServer ? start() : stop()
        }
    }
    var internet: Bool = UserDefaults.standard.object(forKey: PYLinkServer.internetKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(internet, forKey: Self.internetKey)
            guard listener != nil else { return }
            internet ? startIroh() : stopIroh()
        }
    }
    private(set) var devices: [PYLinkDevice] = []
    private(set) var pairing: PYLinkPairing?
    private(set) var pairingExpires: Date?
    private(set) var port: UInt16?
    private(set) var connected: Set<String> = []
    private(set) var lastError: String?
    @ObservationIgnored private var pairingFailures = 0
    private(set) var irohID: String?
    private(set) var irohOnline = false
    private(set) var irohError: String?

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var clients: [ObjectIdentifier: PYLinkClient] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "pullyard.link")
    @ObservationIgnored private var pump: Task<Void, Never>?
    #if canImport(IrohLib)
    @ObservationIgnored private var irohEndpoint: Endpoint?
    #endif
    @ObservationIgnored private var irohTask: Task<Void, Never>?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored lazy var identity: Curve25519.KeyAgreement.PrivateKey = PYLinkServer.loadIdentity()

    let desktopID: String = {
        if let id = UserDefaults.standard.string(forKey: PYLinkServer.desktopIDKey) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: PYLinkServer.desktopIDKey)
        return id
    }()

    var desktopName: String { Host.current().localizedName ?? "Mac" }
    var isRunning: Bool { listener != nil && port != nil }
    var isListening: Bool { listener != nil }

    func attach(_ app: AppModel) {
        self.app = app
        guard revealed else { return }
        devices = Self.loadDevices()
        start()
    }

    func reveal() {
        guard !revealed else { return }
        access.reveal()
        devices = Self.loadDevices()
    }

    func hide() {
        access.hide()
        cancelPairing()
        stop()
    }

    func start() {
        guard access.allowsServer, listener == nil else { return }
        lastError = nil
        do {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let listener: NWListener
            if let preferred = NWEndpoint.Port(rawValue: PYLink.preferredPort), let candidate = try? NWListener(using: parameters, on: preferred) {
                listener = candidate
            } else {
                listener = try NWListener(using: parameters)
            }
            listener.service = NWListener.Service(name: desktopName, type: PYLink.serviceType, txtRecord: NWTXTRecord(["id": desktopID, "v": String(PYLink.version)]))
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.listener === listener else { return }
                    switch state {
                    case .ready: self.port = listener.port?.rawValue
                    case .failed(let error):
                        self.lastError = error.localizedDescription
                        self.stop()
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.listener === listener else { return connection.cancel() }
                    self.accept(PYLinkChannel(connection: connection, isServer: true, queue: self.queue))
                }
            }
            listener.start(queue: queue)
            self.listener = listener
            if internet { startIroh() }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
        for client in clients.values { client.channel.close(nil) }
        clients = [:]
        refreshConnected()
        pump?.cancel()
        pump = nil
        stopIroh()
    }

    private func startIroh() {
        guard irohTask == nil else { return }
        irohError = nil
        #if canImport(IrohLib)
        let secret = PYLinkIrohKeys.secret(service: "dev.pullyard.link")
        irohTask = Task { @MainActor [weak self] in
            do {
                let endpoint = try await Endpoint.bind(options: EndpointOptions(preset: presetN0(), secretKey: secret, alpns: [PYLink.irohALPN]))
                guard let self, !Task.isCancelled else {
                    try? await endpoint.close()
                    return
                }
                self.irohEndpoint = endpoint
                self.irohID = endpoint.id().description
                if self.pairing != nil { self.pairing?.iroh = self.irohID }
                Task { @MainActor [weak self] in
                    await endpoint.online()
                    if self?.irohEndpoint === endpoint { self?.irohOnline = true }
                }
                while !Task.isCancelled, let incoming = await endpoint.acceptNext() {
                    Task { @MainActor [weak self] in
                        guard let connection = try? await incoming.accept().connect(), let stream = try? await connection.acceptBi() else { return }
                        guard let self, self.irohEndpoint === endpoint else {
                            try? connection.close(errorCode: 0, reason: Data())
                            return
                        }
                        self.accept(PYLinkChannel(pipe: PYLinkIrohPipe(connection: connection, stream: stream), isServer: true))
                    }
                }
            } catch {
                self?.irohError = error.localizedDescription
                self?.irohTask = nil
            }
        }
        #else
        irohError = "Connecting from anywhere needs a Mac with Apple silicon."
        #endif
    }

    private func stopIroh() {
        irohTask?.cancel()
        irohTask = nil
        #if canImport(IrohLib)
        if let endpoint = irohEndpoint { Task { try? await endpoint.close() } }
        irohEndpoint = nil
        #endif
        irohID = nil
        irohOnline = false
    }

    func beginPairing() {
        guard revealed else { return }
        if !enabled { enabled = true }
        let code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        pairing = PYLinkPairing(name: desktopName, id: desktopID, key: PYLinkCrypto.publicKeyString(identity), code: code, hosts: Self.localAddresses(), port: port ?? PYLink.preferredPort, iroh: irohID)
        pairingExpires = Date().addingTimeInterval(10 * 60)
        pairingFailures = 0
        lastError = nil
    }

    func cancelPairing() {
        pairing = nil
        pairingExpires = nil
    }

    func remove(_ device: PYLinkDevice) {
        devices.removeAll { $0.id == device.id }
        saveDevices()
        for client in clients.values where client.deviceID == device.id { client.channel.close(nil) }
    }

    private func accept(_ channel: PYLinkChannel) {
        guard clients.values.filter({ !$0.authenticated }).count < 8 else {
            channel.close(nil)
            return
        }
        let client = PYLinkClient(channel: channel)
        let id = ObjectIdentifier(client)
        clients[id] = client
        channel.onFrame = { [weak self] data in
            Task { @MainActor in self?.handle(data, from: client) }
        }
        channel.onClose = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.clients[id] = nil
                self.refreshConnected()
            }
        }
        channel.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak client] in
            guard let client, !client.authenticated else { return }
            client.channel.close(nil)
        }
    }

    private func handle(_ data: Data, from client: PYLinkClient) {
        guard clients[ObjectIdentifier(client)] != nil else { return }
        guard client.authenticated else {
            guard !client.greeted else { client.channel.close(nil); return }
            client.greeted = true
            handshake(data, client: client)
            return
        }
        guard client.channel.isEncrypted, let message = try? JSONDecoder().decode(PYLinkMessage.self, from: data) else { return }
        PYLinkBridge(server: self, app: app).handle(message, client: client)
        ensurePump()
    }

    private func reject(_ client: PYLinkClient, hello: PYLinkHello?, authKey: SymmetricKey?, reason: String) {
        var reply = PYLinkHelloReply(ok: false, desktopID: desktopID, desktopName: desktopName, nonce: PYLinkCrypto.nonce(), reason: reason)
        if let hello, let authKey { reply.proof = PYLinkCrypto.proof(reply.proofParts(hello: hello), key: authKey) }
        client.channel.send(json: reply)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { client.channel.close(nil) }
    }

    private func handshake(_ data: Data, client: PYLinkClient) {
        guard let hello = try? JSONDecoder().decode(PYLinkHello.self, from: data), let peer = PYLinkCrypto.publicKey(hello.deviceKey) else {
            client.channel.close(nil)
            return
        }
        guard hello.v >= PYLink.version, let ephemeralString = hello.ephemeral, let peerEphemeral = PYLinkCrypto.publicKey(ephemeralString),
              let authKey = try? PYLinkCrypto.authKey(privateKey: identity, peer: peer) else {
            return reject(client, hello: nil, authKey: nil, reason: "Update PullYard on this iPhone to connect to \(desktopName).")
        }
        let wantsPairing = hello.pairing == true
        let activeCode = (pairingExpires ?? .distantPast) > .now ? pairing?.code : nil
        let code = wantsPairing ? (activeCode ?? "") : ""
        guard PYLinkCrypto.verify(hello.proof, parts: hello.proofParts(code: code), key: authKey) else {
            if wantsPairing, activeCode != nil {
                pairingFailures += 1
                if pairingFailures >= 5 {
                    cancelPairing()
                    lastError = "Pairing stopped after too many wrong attempts. Show a new code to try again."
                }
            }
            return reject(client, hello: hello, authKey: authKey, reason: wantsPairing ? "The pairing code didn’t match. Scan the code on \(desktopName) again." : "This iPhone isn’t paired with \(desktopName). Pair it again from PullYard Settings → iPhone.")
        }
        var index = devices.firstIndex { $0.key == hello.deviceKey }
        if wantsPairing {
            if index == nil {
                devices.append(PYLinkDevice(id: hello.deviceID, name: hello.deviceName, key: hello.deviceKey, added: .now))
                index = devices.count - 1
            }
            cancelPairing()
        }
        guard let index else {
            return reject(client, hello: hello, authKey: authKey, reason: "This iPhone isn’t paired with \(desktopName). Pair it again from PullYard Settings → iPhone.")
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        var reply = PYLinkHelloReply(ok: true, desktopID: desktopID, desktopName: desktopName, nonce: PYLinkCrypto.nonce(), ephemeral: PYLinkCrypto.publicKeyString(ephemeral))
        guard let key = try? PYLinkCrypto.sessionKey(identity: identity, peer: peer, ephemeral: ephemeral, peerEphemeral: peerEphemeral, clientNonce: hello.nonce, serverNonce: reply.nonce) else {
            return reject(client, hello: hello, authKey: authKey, reason: "Couldn’t set up an encrypted connection.")
        }
        reply.proof = PYLinkCrypto.proof(reply.proofParts(hello: hello), key: authKey)
        devices[index].lastSeen = .now
        devices[index].name = String(hello.deviceName.prefix(80))
        saveDevices()
        client.channel.send(json: reply)
        client.channel.encrypt(with: key)
        client.authenticated = true
        client.deviceID = devices[index].id
        refreshConnected()
    }

    private func refreshConnected() {
        connected = Set(clients.values.compactMap(\.deviceID))
        if connected.isEmpty {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
        } else if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "PullYard for iPhone is connected")
        }
    }

    private func ensurePump() {
        guard pump == nil else { return }
        pump = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                let bridge = PYLinkBridge(server: self, app: self.app)
                for client in self.clients.values where client.authenticated {
                    bridge.pushSessions(to: client)
                    bridge.pushPrefs(to: client)
                    if !client.subscriptions.isEmpty { bridge.pushUpdates(to: client) }
                }
            }
        }
    }

    private func saveDevices() {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        Self.storeSecret(data, account: "devices")
        UserDefaults.standard.removeObject(forKey: Self.devicesKey)
    }

    private static func loadDevices() -> [PYLinkDevice] {
        if let data = loadSecret(account: "devices"), let items = try? JSONDecoder().decode([PYLinkDevice].self, from: data) { return items }
        guard let data = UserDefaults.standard.data(forKey: devicesKey), let items = try? JSONDecoder().decode([PYLinkDevice].self, from: data) else { return [] }
        storeSecret(data, account: "devices")
        UserDefaults.standard.removeObject(forKey: devicesKey)
        return items
    }

    private static func loadSecret(account: String) -> Data? {
        Keychain.loadData(account: account, service: "dev.pullyard.link")
    }

    private static func storeSecret(_ data: Data, account: String) {
        try? Keychain.saveData(data, account: account, service: "dev.pullyard.link")
    }

    private static func loadIdentity() -> Curve25519.KeyAgreement.PrivateKey {
        if let data = loadSecret(account: "identity"), let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        storeSecret(key.rawRepresentation, account: "identity")
        return key
    }

    static func localAddresses() -> [String] {
        var result: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !result.contains(ip) { result.append(ip) }
            }
        }
        return result
    }
}

final class PYLinkClient {
    let channel: PYLinkChannel
    var authenticated = false
    var greeted = false
    var deviceID: String?
    var subscriptions: Set<String> = []
    var sentItems: [String: [String: PYLinkItem]] = [:]
    var sentOrder: [String: [String]] = [:]
    var sentState: [String: PYLinkSessionState] = [:]
    var sentSessions: [PYLinkSession]?
    var sentPrefs: PYLinkPrefs?

    init(channel: PYLinkChannel) { self.channel = channel }
}
