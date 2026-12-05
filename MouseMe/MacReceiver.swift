//
//  MacReceiver.swift
//  MouseMe (macOS receiver)
//
//  Replaces the Python helper for the Mac case. Hosts an NWListener on
//  `_mouseme._tcp` so MouseMe on iPhone discovers it automatically, reads
//  newline-framed JSON `MouseEvent`s, and dispatches via `MacEventInjector`.
//

#if os(macOS)

import Foundation
import Network
import Observation

@MainActor
@Observable
final class MacReceiver {

    enum State: Equatable {
        case stopped
        case starting
        case listening(port: UInt16)
        case failed(String)
    }

    struct ConnectedClient: Identifiable, Equatable {
        let id = UUID()
        var label: String
        var address: String?
        var since: Date
    }

    private(set) var state: State = .stopped
    private(set) var clients: [ConnectedClient] = []
    private(set) var lastEventSummary: String?
    private(set) var lastEventAt: Date?
    private(set) var eventsThisSession: Int = 0
    private(set) var eventLog: [LoggedEvent] = []
    private(set) var reviewDemoClients: [ConnectedClient] = []
    private(set) var isReviewDemo = false
    private(set) var loopbackTestResult: String?
    var preferredPort: UInt16 = 8237

    private let injector = MacEventInjector()
    let tv = TVController()
    /// Bluetooth LE central (phone "Pair via Bluetooth", no Wi-Fi).
    let ble = MacBLECentral()
    /// Whether macOS will deliver synthetic clicks/scroll/keys to other
    /// apps. Movement (cursor warp) works regardless; clicks don't.
    private(set) var inputTrusted: Bool = MacInputPermission.isTrusted

    struct HostPhone: Identifiable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }
    /// Phones advertising "Host on this phone" (`_mousemehost._tcp`),
    /// which this Mac can dial out to (Personal Hotspot / USB tether).
    private(set) var hostPhones: [HostPhone] = []
    private(set) var phoneHostLabel: String?
    private var hostBrowser: NWBrowser?
    private var phoneHostConnection: ClientConnection?

    private var listener: NWListener?
    /// True once we've already retried on a fallback port — prevents a
    /// retry loop if listening is impossible for another reason.
    private var triedFallbackPort = false
    private var fallbackAttempts = 0
    /// User-facing note when the preferred port was taken and we moved.
    private(set) var portNote: String?
    private var connections: [ObjectIdentifier: ClientConnection] = [:]
    private var loopbackConnection: NWConnection?
    private let queue = DispatchQueue(label: "MouseMe.macReceiver")
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init() {
        ble.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handle(event, onHello: { _ in }, reply: nil)
            }
        }
    }

    func refreshInputPermission() {
        inputTrusted = MacInputPermission.isTrusted
    }

    // MARK: - Phone Host mode (this Mac dials the phone)

    func startPhoneHostBrowser() {
        hostBrowser?.cancel()
        let browser = NWBrowser(for: .bonjour(type: "_mousemehost._tcp", domain: nil),
                                using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hostPhones = results.compactMap { r in
                    if case let .service(name, type, domain, _) = r.endpoint {
                        return HostPhone(id: "\(name).\(type).\(domain)", name: name, endpoint: r.endpoint)
                    }
                    return nil
                }.sorted { $0.name < $1.name }
            }
        }
        hostBrowser = browser
        browser.start(queue: queue)
    }

    func connectToPhoneHost(_ phone: HostPhone) {
        disconnectPhoneHost()
        let raw = NWConnection(to: phone.endpoint, using: .tcp)
        let conn = ClientConnection(
            connection: raw,
            onReceive: { [weak self] event, c in
                Task { @MainActor [weak self] in
                    self?.handle(event,
                                 onHello: { name in self?.phoneHostLabel = name },
                                 reply: { c.send($0) })
                }
            },
            onState: { [weak self] state, _ in
                Task { @MainActor [weak self] in
                    if case .cancelled = state { self?.phoneHostLabel = nil }
                    if case .failed = state { self?.phoneHostLabel = nil }
                }
            })
        phoneHostConnection = conn
        phoneHostLabel = phone.name
        conn.start(queue: queue)
    }

    func disconnectPhoneHost() {
        phoneHostConnection?.cancel()
        phoneHostConnection = nil
        phoneHostLabel = nil
    }

    struct LoggedEvent: Identifiable, Equatable {
        let id = UUID()
        let at: Date
        let summary: String
    }

    var advertisedName: String {
        "MouseMe \(Self.machineName())"
    }

    var visibleClients: [ConnectedClient] {
        clients + reviewDemoClients
    }

    var listeningPort: UInt16? {
        if case .listening(let port) = state { return port }
        return nil
    }

    // MARK: - Lifecycle

    func start() {
        switch state {
        case .stopped, .failed: break
        default: return
        }
        state = .starting
        triedFallbackPort = false
        fallbackAttempts = 0
        portNote = nil

        let picked = TCPPortPicker.firstFree(preferred: preferredPort)
        if picked != preferredPort {
            triedFallbackPort = true
            portNote = "Port \(preferredPort) was already in use (another MouseMe or Helper window), so this receiver moved to port \(picked == 0 ? "an open port" : "\(picked)"). Scan the QR on this page — the iPhone uses the new port automatically."
        }
        let nwPort: NWEndpoint.Port = picked == 0
            ? .any
            : (NWEndpoint.Port(rawValue: picked) ?? .any)
        if let l = makeListener(port: nwPort) {
            attach(l)
            return
        }
        if let l = makeListener(port: .any) {
            triedFallbackPort = true
            attach(l)
            return
        }
        state = .failed(Self.busyPortMessage)
    }

    /// Stop and bind again on the next free port. Use after Address already in use.
    func restart() {
        stop()
        start()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        triedFallbackPort = false
        fallbackAttempts = 0
        portNote = nil
        loopbackConnection?.cancel()
        loopbackConnection = nil
        for (_, c) in connections { c.cancel() }
        connections.removeAll()
        clients.removeAll()
        state = .stopped
    }

    func toggle() {
        switch state {
        case .stopped, .failed: start()
        default: stop()
        }
    }

    /// Connects this Mac to its own listener so App Review can see
    /// `com.apple.security.network.server` accept an inbound TCP session.
    func testIncomingConnection() {
        guard case .listening(let port) = state else {
            loopbackTestResult = "Turn Receiving on first — the TCP server must be listening."
            return
        }
        loopbackConnection?.cancel()
        loopbackTestResult = "Connecting to 127.0.0.1:\(port)…"

        let conn = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port) ?? .any,
            using: .tcp
        )
        loopbackConnection = conn
        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    var hello = MouseEvent.hello(name: "Loopback test (this Mac)", style: "review")
                    hello.id = 1
                    if var data = try? self.encoder.encode(hello) {
                        data.append(0x0A)
                        conn.send(content: data, completion: .contentProcessed { _ in })
                    }
                    self.loopbackTestResult = "Inbound TCP accepted on port \(port). The network.server entitlement is in use."
                case .failed(let err):
                    self.loopbackTestResult = "Inbound test failed: \(err.localizedDescription)"
                case .cancelled:
                    break
                default:
                    break
                }
            }
        }
        conn.start(queue: queue)
    }

    func loadReviewDemo() {
        isReviewDemo = true
        reviewDemoClients = [
            ConnectedClient(label: "Review iPhone 16 Pro",
                            address: "192.168.1.24:51234",
                            since: Date().addingTimeInterval(-320)),
            ConnectedClient(label: "Review iPad",
                            address: "192.168.1.31:49821",
                            since: Date().addingTimeInterval(-86))
        ]
        let samples: [(TimeInterval, String)] = [
            (-280, "Paired with Review iPhone 16 Pro"),
            (-240, "Move"),
            (-210, "Left click"),
            (-180, "Scroll"),
            (-140, "Key space"),
            (-110, "Type \"hello reviewer\""),
            (-70, "Media play_pause"),
            (-40, "TV ok"),
            (-12, "Move")
        ]
        eventLog = samples.map { LoggedEvent(at: Date().addingTimeInterval($0.0), summary: $0.1) }
        lastEventSummary = "Move"
        lastEventAt = Date().addingTimeInterval(-12)
        eventsThisSession = max(eventsThisSession, 184)
        if tv.rokuIP.trimmingCharacters(in: .whitespaces).isEmpty {
            tv.rokuIP = "192.168.1.50"
            tv.deviceName = "Living Room Roku (demo)"
        }
        loopbackTestResult = "Review demo loaded. Use Receiver → Test Incoming Connection to exercise the live TCP server."
    }

    func clearReviewDemo() {
        isReviewDemo = false
        reviewDemoClients = []
        if loopbackTestResult?.contains("Review demo") == true {
            loopbackTestResult = nil
        }
    }

    // MARK: - Listener wiring

    private func makeListener(port: NWEndpoint.Port) -> NWListener? {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 10
        }
        // Exclusive bind so a second MouseMe cannot silently share 8237.
        params.allowLocalEndpointReuse = false
        do {
            let l = try NWListener(using: params, on: port)
            l.service = NWListener.Service(
                name: advertisedName,
                type: "_mouseme._tcp"
            )
            return l
        } catch {
            return nil
        }
    }

    private func attach(_ l: NWListener) {
        listener = l
        l.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    if let p = self.listener?.port?.rawValue {
                        self.state = .listening(port: p)
                        if self.triedFallbackPort {
                            self.portNote = "Port \(self.preferredPort) was already in use (usually another MouseMe copy), so this receiver moved to port \(p). Bonjour and the pairing QR below carry the correct port — the iPhone connects exactly the same."
                        }
                    }
                case .failed(let err):
                    // Bind failure is async (EADDRINUSE). Cancel, wait for
                    // the socket to drop, then bind the next free port.
                    if self.isAddressInUse(err), self.fallbackAttempts < 8 {
                        self.fallbackAttempts += 1
                        self.triedFallbackPort = true
                        let dead = self.listener
                        self.listener = nil
                        dead?.cancel()
                        let next = TCPPortPicker.firstFree(preferred: self.preferredPort &+ UInt16(self.fallbackAttempts))
                        let nwPort: NWEndpoint.Port = next == 0
                            ? .any
                            : (NWEndpoint.Port(rawValue: next) ?? .any)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            guard self.listener == nil else { return }
                            if let fallback = self.makeListener(port: nwPort) {
                                self.portNote = "Port \(self.preferredPort) was busy, so this receiver moved to a free port. Scan the QR on this page."
                                self.attach(fallback)
                            } else if let fallback = self.makeListener(port: .any) {
                                self.attach(fallback)
                            } else {
                                self.state = .failed(Self.busyPortMessage)
                            }
                        }
                    } else if self.isAddressInUse(err) {
                        self.state = .failed(Self.busyPortMessage)
                    } else {
                        self.state = .failed(err.localizedDescription)
                    }
                case .cancelled:
                    // A cancelled listener we replaced during fallback
                    // must not clobber the new listener's state.
                    if self.listener === l {
                        self.state = .stopped
                    }
                default: break
                }
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor [weak self] in
                self?.accept(conn)
            }
        }
        l.start(queue: queue)
    }

    private func accept(_ raw: NWConnection) {
        let c = ClientConnection(connection: raw,
                                 onReceive: { [weak self] event, c in
                                     Task { @MainActor [weak self] in
                                         self?.dispatch(event, from: c)
                                     }
                                 },
                                 onState: { [weak self] _, c in
                                     Task { @MainActor [weak self] in
                                         self?.refreshClients()
                                         if case .cancelled = c.connection.state {
                                             self?.connections.removeValue(forKey: ObjectIdentifier(c))
                                             self?.refreshClients()
                                         }
                                     }
                                 })
        connections[ObjectIdentifier(c)] = c
        c.start(queue: queue)
    }

    private func refreshClients() {
        clients = connections.values.map { c in
            ConnectedClient(label: c.label ?? "Phone",
                            address: c.peer,
                            since: c.connectedAt)
        }
    }

    // MARK: - Event dispatch

    private func dispatch(_ event: MouseEvent, from client: ClientConnection) {
        handle(event,
               onHello: { name in
                   client.label = name
                   refreshClients()
               },
               reply: { client.send($0) })
    }

    /// Shared event handling for TCP clients, Bluetooth, and phones in
    /// Host mode. `reply` sends a pong where the transport supports it
    /// (Bluetooth is one-way, so it passes nil).
    private func handle(_ event: MouseEvent,
                        onHello: (String?) -> Void,
                        reply: ((MouseEvent) -> Void)?) {
        eventsThisSession &+= 1
        lastEventAt = Date()

        switch event.t {
        case .hello:
            onHello(event.name)
            record("Paired with \(event.name ?? "phone")")

        case .move:
            injector.move(dx: event.dx ?? 0, dy: event.dy ?? 0)
            record("Move")

        case .click:
            if let b = event.button, let a = event.action {
                injector.click(b, action: a)
                record("\(b.rawValue.capitalized) \(a.rawValue)")
            }

        case .scroll:
            injector.scroll(dx: event.dx ?? 0, dy: event.dy ?? 0)
            record("Scroll")

        case .key:
            if let k = event.key {
                injector.key(k, mods: event.mods ?? [], action: event.action ?? .click)
                record("Key \(k)")
            }

        case .text:
            if let s = event.text, !s.isEmpty {
                injector.type(s)
                record("Type \"\(s.prefix(24))\"")
            }

        case .media:
            if let m = event.cmd {
                injector.media(m)
                record("Media \(m.rawValue)")
            }

        case .tv:
            if let cmd = event.tv {
                tv.send(cmd)
                record("TV \(cmd.rawValue)")
            }

        case .tvConfig:
            if let host = event.tvHost?.trimmingCharacters(in: .whitespaces), !host.isEmpty {
                tv.rokuIP = host
                tv.deviceName = host
                record("TV target → \(host)")
            }

        case .jiggle:
            injector.jiggle()
            record("Find cursor")

        case .ping:
            // Echo back as pong so the phone can measure RTT.
            var pong = MouseEvent(t: .pong)
            pong.id = event.id
            pong.ts = event.ts
            reply?(pong)

        case .pong:
            break
        }
    }

    private func record(_ summary: String) {
        lastEventSummary = summary
        eventLog.insert(LoggedEvent(at: Date(), summary: summary), at: 0)
        if eventLog.count > 40 {
            eventLog.removeLast(eventLog.count - 40)
        }
    }

    // MARK: - Helpers

    static func machineName() -> String {
        Host.current().localizedName ?? "Mac"
    }

    static func bestLocalIP() -> String? {
        // Prefer en* with a private IPv4. Falls back to first non-loopback.
        var addrs: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cursor {
            defer { cursor = p.pointee.ifa_next }
            guard let sa = p.pointee.ifa_addr else { continue }
            guard sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa,
                           socklen_t(p.pointee.ifa_addr.pointee.sa_len),
                           &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                guard !ip.isEmpty, ip != "127.0.0.1" else { continue }
                addrs.append((name, ip))
            }
        }
        if let en = addrs.first(where: { $0.0.hasPrefix("en") }) { return en.1 }
        return addrs.first?.1
    }

    static let busyPortMessage =
        "The usual MouseMe port is already in use — another MouseMe or Helper window is receiving. Quit the extra copy, then tap Retry. This app will also pick a free port automatically."

    private func isAddressInUse(_ err: NWError) -> Bool {
        if case .posix(let code) = err, code == .EADDRINUSE { return true }
        let s = err.localizedDescription.lowercased()
        return s.contains("already in use") || s.contains("address in use") || s.contains("in use")
    }
}

/// Probe a TCP listen port without SO_REUSEADDR so a live MouseMe copy is detected.
enum TCPPortPicker {
    static func firstFree(preferred: UInt16, range: ClosedRange<UInt16> = 8237...8299) -> UInt16 {
        if preferred != 0, canBind(preferred) { return preferred }
        for p in range where p != preferred {
            if canBind(p) { return p }
        }
        return 0
    }

    static func canBind(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: 0)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }
}

// MARK: - Per-client connection wrapper

@MainActor
private final class ClientConnection {
    let connection: NWConnection
    var label: String?
    var peer: String?
    let connectedAt = Date()

    private let onReceive: (MouseEvent, ClientConnection) -> Void
    private let onState: (NWConnection.State, ClientConnection) -> Void
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private var rxBuffer = Data()

    init(connection: NWConnection,
         onReceive: @escaping (MouseEvent, ClientConnection) -> Void,
         onState: @escaping (NWConnection.State, ClientConnection) -> Void) {
        self.connection = connection
        self.onReceive = onReceive
        self.onState = onState
        if case let .hostPort(host, port) = connection.endpoint {
            self.peer = "\(host):\(port)"
        }
    }

    nonisolated func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onState(state, self)
                if case .ready = state { self.startReceive() }
            }
        }
        connection.start(queue: queue)
    }

    func cancel() { connection.cancel() }

    func send(_ event: MouseEvent) {
        guard var data = try? encoder.encode(event) else { return }
        data.append(0x0A)
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private nonisolated func startReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                Task { @MainActor [weak self] in self?.consume(data) }
            }
            if error != nil || isComplete {
                self.connection.cancel()
                return
            }
            self.startReceive()
        }
    }

    private func consume(_ chunk: Data) {
        rxBuffer.append(chunk)
        while let nl = rxBuffer.firstIndex(of: 0x0A) {
            let line = rxBuffer.subdata(in: rxBuffer.startIndex..<nl)
            rxBuffer.removeSubrange(rxBuffer.startIndex...nl)
            guard !line.isEmpty else { continue }
            if let evt = try? decoder.decode(MouseEvent.self, from: line) {
                onReceive(evt, self)
            }
        }
    }
}

extension Notification.Name {
    static let mouseMeLoadReviewDemo = Notification.Name("MouseMe.loadReviewDemo")
}

#endif
