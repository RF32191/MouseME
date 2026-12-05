//
//  MacReceiverView.swift
//  MouseMe (macOS receiver)
//
//  Multi-page Mac window: TCP receiver, live session, in-window practice
//  controls, TV target, and App Review notes. Does not request Accessibility.
//

#if os(macOS)

import SwiftUI
import AppKit

enum MacPane: String, CaseIterable, Identifiable {
    case receiver
    case session
    case practice
    case tv
    case review

    var id: String { rawValue }

    var title: String {
        switch self {
        case .receiver: return "Receiver"
        case .session:  return "Session"
        case .practice: return "Practice"
        case .tv:       return "TV Remote"
        case .review:   return "App Review"
        }
    }

    var symbol: String {
        switch self {
        case .receiver: return "dot.radiowaves.left.and.right"
        case .session:  return "iphone.gen3.radiowaves.left.and.right"
        case .practice: return "hand.draw"
        case .tv:       return "tv"
        case .review:   return "checkmark.seal"
        }
    }
}

struct MacReceiverView: View {
    @State private var receiver = MacReceiver()
    @State private var pane: MacPane = .receiver

    var body: some View {
        NavigationSplitView {
            List(MacPane.allCases, selection: $pane) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
            .navigationTitle("MouseMe")
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch pane {
                    case .receiver: receiverPage
                    case .session:  sessionPage
                    case .practice: MacPracticePage()
                    case .tv:       tvPage
                    case .review:   MacReviewNotesPage(receiver: receiver)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(pane.title)
        }
        .frame(minWidth: 760, minHeight: 560)
        .onAppear {
            receiver.start()
            receiver.startPhoneHostBrowser()
            receiver.refreshInputPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            receiver.refreshInputPermission()
        }
        .task {
            // Granting in Settings doesn't always re-activate this app,
            // so poll the trust status while the window is open.
            while !Task.isCancelled {
                receiver.refreshInputPermission()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mouseMeLoadReviewDemo)) { _ in
            receiver.loadReviewDemo()
            pane = .session
        }
    }

    // MARK: - Receiver

    private var receiverPage: some View {
        Group {
            header
            setupChecklistCard

            if !receiver.inputTrusted {
                inputPermissionCard
            } else {
                Label("Clicks, scroll & keyboard are enabled on this Mac", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            }

            cardBox(tint: statusTint) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: statusSymbol)
                    Text(statusTitle).bold()
                }
                switch receiver.state {
                case .listening(let port):
                    Text("This Mac is a TCP server. Phones on the same Wi‑Fi connect inbound to the advertised Bonjour service and to this port. That is why the app includes the `com.apple.security.network.server` entitlement.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    LabeledContent("Bonjour name") {
                        Text(receiver.advertisedName)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    LabeledContent("Service type") {
                        Text("_mouseme._tcp")
                            .font(.system(.body, design: .monospaced))
                    }
                    if let note = receiver.portNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    manualConnectRow(port: port)
                    Button {
                        receiver.testIncomingConnection()
                    } label: {
                        Label("Test Incoming Connection", systemImage: "arrow.down.app")
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Opens a TCP client from this Mac to 127.0.0.1:\(port) so you can watch the listener accept a real inbound session without a second device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                case .stopped:
                    Text("Turn Receiving on to bind the local TCP server and advertise it over Bonjour.")
                        .font(.callout)
                case .starting:
                    Text("Opening the listening port…")
                        .font(.callout)
                case .failed(let reason):
                    Text(reason)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Quit extra MouseMe / MouseMe Helper windows so only this one is open, then retry. The receiver will take the next free port and the QR will match it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        receiver.restart()
                    } label: {
                        Label("Retry on a free port", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if let result = receiver.loopbackTestResult {
                    Text(result)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            networkCard
            pairingQRCard
            bluetoothCard
            phoneHostCard
            moreAppsCard
            footer
        }
    }

    // MARK: - Setup checklist

    /// Three live steps so anyone can see exactly where setup stands:
    /// 1) receiver listening, 2) clicks enabled, 3) iPhone connected.
    private var setupChecklistCard: some View {
        let listening = receiver.listeningPort != nil
        let phoneIn = !receiver.clients.isEmpty
        return cardBox(tint: (listening && receiver.inputTrusted && phoneIn) ? .green : .blue) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checklist")
                Text("Set up in 3 steps").bold()
                Spacer()
                if listening && receiver.inputTrusted && phoneIn {
                    Text("Ready").font(.caption.weight(.semibold)).foregroundStyle(.green)
                }
            }
            checklistRow(done: listening,
                         title: "1 · Turn Receiving on",
                         detail: listening ? "Listening on port \(receiver.listeningPort ?? 0)" : "Use the switch at the top of this page")
            checklistRow(done: receiver.inputTrusted,
                         title: "2 · Enable clicks, scroll & keyboard",
                         detail: receiver.inputTrusted ? "Enabled" : "Tap Enable below — macOS adds MouseMe for you, just flip its switch")
            checklistRow(done: phoneIn,
                         title: "3 · Connect your iPhone",
                         detail: phoneIn ? (receiver.clients.first?.label ?? "iPhone connected") : "Scan the QR code below, or pick this Mac in the iPhone app")
        }
    }

    private func checklistRow(done: Bool, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Input permission / pairing cards

    private var inputPermissionCard: some View {
        cardBox(tint: .orange) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("Clicks, scroll & keyboard are blocked by macOS").bold()
            }
            Text("The cursor still moves without this (macOS allows that), but click, scroll and key events are dropped until MouseMe is switched on. Tap Enable — macOS adds MouseMe to System Settings → Privacy & Security → Accessibility for you. All you do is flip the MouseMe switch on; it takes effect here within seconds, no restart.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button {
                    MacInputPermission.promptTrust()
                    receiver.refreshInputPermission()
                } label: {
                    Label("Enable Clicks, Scroll & Keyboard", systemImage: "hand.tap.fill")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    MacInputPermission.openSettings()
                } label: {
                    Label("Open Settings Instead", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                Button("Check again") { receiver.refreshInputPermission() }
                    .buttonStyle(.bordered)
            }
            Text("Already switched on but still blocked? That switch belongs to an older MouseMe copy — macOS ties this permission to the exact app. In the Settings list, select MouseMe, click −, then tap Enable above and flip the fresh switch on.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var pairingQRCard: some View {
        cardBox(tint: .teal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "qrcode")
                Text("Pair with a QR code").bold()
            }
            if case .listening(let port) = receiver.state, let ip = MacReceiver.bestLocalIP() {
                let payload = PairingPayload.urlString(host: ip, port: port, name: receiver.advertisedName)
                HStack(alignment: .top, spacing: 16) {
                    PairingQRView(payload: payload)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("On the iPhone: Connect tab → Add manually → Scan QR code.")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(payload)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("Works instead of Bonjour discovery — handy on networks that block it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("Turn Receiving on to generate a pairing QR code for the iPhone to scan.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var bluetoothCard: some View {
        cardBox(tint: .blue) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                Text("Bluetooth (no Wi-Fi)").bold()
                Spacer()
                Text(bluetoothStateText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("On the iPhone tap Connect → Other transports → Pair via Bluetooth, then scan here. Events arrive over Bluetooth LE — no network needed.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if receiver.ble.isActive {
                    Button(role: .destructive) {
                        receiver.ble.stop()
                    } label: {
                        Label("Stop Bluetooth", systemImage: "stop.circle")
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        receiver.ble.start()
                    } label: {
                        Label("Scan for iPhone", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var bluetoothStateText: String {
        switch receiver.ble.state {
        case .idle: return "Off"
        case .unavailable(let why): return why
        case .scanning: return "Scanning…"
        case .connecting(let name): return "Connecting to \(name)…"
        case .connected(let name): return "Connected: \(name)"
        }
    }

    private var phoneHostCard: some View {
        cardBox(tint: .indigo) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "personalhotspot")
                Text("Phone in Host mode (hotspot / USB)").bold()
            }
            Text("If the iPhone runs “Host on this phone” (Connect → Other transports), this Mac dials out to it — the path that works over Personal Hotspot or USB tethering.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let label = receiver.phoneHostLabel {
                HStack {
                    Label("Connected to \(label)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Disconnect") { receiver.disconnectPhoneHost() }
                        .buttonStyle(.bordered)
                }
            } else if receiver.hostPhones.isEmpty {
                Text("No hosting phone found yet…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(receiver.hostPhones) { phone in
                    HStack {
                        Image(systemName: "iphone.gen3")
                        Text(phone.name)
                        Spacer()
                        Button("Connect") { receiver.connectToPhoneHost(phone) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "cursorarrow.motionlines")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("MouseMe").font(.title.bold())
                Text("Receiver running on this Mac")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: Binding(
                get: { isRunning },
                set: { wants in
                    if wants { receiver.start() } else { receiver.stop() }
                }
            )) {
                Text(isRunning ? "Receiving" : "Off")
            }
            .toggleStyle(.switch)
            .controlSize(.large)
        }
    }

    // MARK: - Session

    private var sessionPage: some View {
        Group {
            HStack {
                Text("Connected phones and the latest control events.")
                    .foregroundStyle(.secondary)
                Spacer()
                if receiver.isReviewDemo {
                    Button("Clear Demo") { receiver.clearReviewDemo() }
                } else {
                    Button("Load Review Demo") {
                        receiver.loadReviewDemo()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            cardBox(tint: receiver.visibleClients.isEmpty ? .secondary : .green) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    Text("Connected phones").bold()
                    Spacer()
                    Text("\(receiver.visibleClients.count)")
                        .foregroundStyle(.secondary)
                }
                if receiver.visibleClients.isEmpty {
                    Text("No phone is connected yet. Use Load Review Demo to populate this page, or Test Incoming Connection on Receiver to accept a live loopback client.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(receiver.visibleClients) { client in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(client.label).font(.callout.bold())
                                if let addr = client.address {
                                    Text(addr)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(client.since, style: .relative)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            cardBox(tint: .blue) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "waveform")
                    Text("Event log").bold()
                    Spacer()
                    Text("\(receiver.eventsThisSession) events")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if receiver.eventLog.isEmpty {
                    Text("Events from a connected phone appear here (move, click, type, media, TV).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(receiver.eventLog.prefix(16)) { item in
                        HStack {
                            Text(item.summary).font(.callout)
                            Spacer()
                            Text(item.at, style: .time)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - TV

    private var tvPage: some View {
        cardBox(tint: .pink) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "tv")
                Text("TV remote target").bold()
                Spacer()
                if receiver.tv.isConfigured {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                }
            }
            Text("The phone can Find TVs on its TV tab, or you can enter a Roku IP here. Commands go from this Mac to the TV on your LAN. A Roku is optional — mouse and keyboard work without one.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if !receiver.tv.deviceName.isEmpty, receiver.tv.deviceName != receiver.tv.rokuIP {
                LabeledContent("Selected") {
                    Text(receiver.tv.deviceName).font(.callout)
                }
            }
            HStack {
                TextField("e.g. 192.168.1.50", text: Binding(
                    get: { receiver.tv.rokuIP },
                    set: { receiver.tv.rokuIP = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                Button("Test") { receiver.tv.ping() }
                    .buttonStyle(.bordered)
                    .disabled(!receiver.tv.isConfigured)
            }
            MacTVPad { receiver.tv.send($0) }
                .disabled(!receiver.tv.isConfigured)
            if let result = receiver.tv.lastResult {
                Text(result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Shared cards

    private func manualConnectRow(port: UInt16) -> some View {
        let ip = MacReceiver.bestLocalIP() ?? "(no network)"
        let target = "\(ip):\(port)"
        return HStack(spacing: 12) {
            Text(target)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(target, forType: .string)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var networkCard: some View {
        cardBox(tint: .blue) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "network")
                Text("How the phone finds this Mac").bold()
            }
            Text("Bonjour: `_mouseme._tcp` • Both devices must be on the same Wi-Fi (no client-isolation / guest network).")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let ip = MacReceiver.bestLocalIP() {
                LabeledContent("This Mac") {
                    Text(ip).font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var moreAppsCard: some View {
        cardBox(tint: .indigo) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "square.grid.2x2.fill")
                Text("More from Ryan").bold()
            }
            Text("Other apps by the same developer — click Get to open the App Store.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            AppPromoBannersView(showHeader: false)
        }
    }

    private var footer: some View {
        HStack {
            Text("Privacy: events stay on your local network — nothing is sent to our servers.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.bordered)
        }
    }

    private var isRunning: Bool {
        switch receiver.state {
        case .stopped, .failed: return false
        default: return true
        }
    }

    private var statusTitle: String {
        switch receiver.state {
        case .stopped:              return "TCP server off"
        case .starting:             return "Starting TCP server…"
        case .listening(let port):  return "Listening for inbound connections on port \(port)"
        case .failed:               return "Listener failed"
        }
    }

    private var statusSymbol: String {
        switch receiver.state {
        case .stopped:   return "circle.dashed"
        case .starting:  return "ellipsis.circle"
        case .listening: return "wifi"
        case .failed:    return "exclamationmark.triangle.fill"
        }
    }

    private var statusTint: Color {
        switch receiver.state {
        case .stopped:   return .secondary
        case .starting:  return .yellow
        case .listening: return .green
        case .failed:    return .red
        }
    }

    @ViewBuilder
    func cardBox<Content: View>(tint: Color, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(tint.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(tint.opacity(0.25), lineWidth: 0.5)
            )
    }
}

#endif
