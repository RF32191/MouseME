import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import Foundation
import Network

/// Native macOS receiver for the MouseMe iPhone app.
/// Listens on TCP 8237, advertises `_mouseme._tcp`, injects real cursor/keys.
@main
enum MouseMeHelperMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        AppDelegate.retained = delegate
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var retained: AppDelegate?

    private var window: NSWindow!
    private var statusField: NSTextField!
    private var detailField: NSTextField!
    private var qrView: NSImageView!
    private var enableButton: NSButton!
    private var clickStatusField: NSTextField!
    private var testLeftButton: NSButton!
    private var testRightButton: NSButton!
    private var trustTimer: Timer?
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var boundPort: UInt16 = 8237
    private var fallbackAttempts = 0
    private let injector = EventInjector()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let src = Bundle.main.bundleURL.standardizedFileURL
        if Self.isInTrash(src) {
            Self.launchApplicationsCopyIfPresent()
            let alert = NSAlert()
            alert.messageText = "This copy is in the Trash"
            alert.informativeText = "macOS tried to open “MouseMe Helper-2” from the Trash. Use /Applications/MouseMe Helper.app instead — not Downloads duplicates or Trash."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        Self.copyIntoApplications(from: src)
        buildWindow()
        refreshTrust()
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshTrust()
        }
        NSApp.activate(ignoringOtherApps: true)
        takeOverThenListen()
    }

    static func applicationsURL() -> URL {
        URL(fileURLWithPath: "/Applications/MouseMe Helper.app").standardizedFileURL
    }

    static func isInTrash(_ url: URL) -> Bool {
        let path = url.path
        return path.contains("/.Trash/") || path.contains("/Trash/")
    }

    /// Open the Applications copy by path (`open -n`) so Launch Services
    /// cannot redirect to a Trashed “MouseMe Helper-2”.
    static func launchApplicationsCopyIfPresent() {
        let dest = applicationsURL()
        guard FileManager.default.fileExists(atPath: dest.path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", dest.path]
        try? p.run()
    }

    /// Copy to Applications for next time, but keep THIS window running so a QR always appears.
    static func copyIntoApplications(from src: URL) {
        let dest = applicationsURL()
        guard src.path != dest.path, !isInTrash(src) else { return }
        let fm = FileManager.default
        do {
            let staging = dest.deletingLastPathComponent()
                .appendingPathComponent("MouseMe Helper.installing.app")
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: src, to: staging)
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-cr", staging.path]
            try xattr.run()
            xattr.waitUntilExit()
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
        } catch {
            /* keep running from the current copy */
        }
    }

    /// Force-quit App Store MouseMe / leftover helpers, wait for 8237, then bind and show QR.
    private func takeOverThenListen() {
        statusField.stringValue = "Taking over…"
        showPairingQR(port: 8237, note: "Closing other MouseMe copies, then listening…")
        DispatchQueue.global(qos: .userInitiated).async {
            let closed = MouseMeTakeover.quitRivalsHard()
            MouseMeTakeover.killLingeringListeners(on: 8237)
            MouseMeTakeover.waitUntilPortFree(8237, timeout: 3)
            DispatchQueue.main.async {
                if !closed.isEmpty {
                    self.detailField.stringValue = "Closed \(closed.joined(separator: ", ")). Starting receiver…"
                }
                self.startListener()
            }
        }
    }

    private func showPairingQR(port: UInt16, note: String? = nil) {
        let ip = Self.localIP() ?? "127.0.0.1"
        let name = Host.current().localizedName ?? "Mac"
        let url = "mouseme://connect?host=\(ip)&port=\(port)&name=\(name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name)"
        var detail = "Listening on \(ip):\(port)\nScan this QR from MouseMe on iPhone.\n\(url)"
        if let note, !note.isEmpty { detail = note + "\n" + detail }
        if port != 8237 { detail = "Port 8237 was busy, using \(port).\n" + detail }
        detailField.stringValue = detail
        qrView.image = Self.qrImage(url)
        qrView.wantsLayer = true
        qrView.layer?.backgroundColor = NSColor.white.cgColor
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 420, height: 640)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "MouseMe Helper"
        window.center()
        window.isReleasedWhenClosed = false

        let content = NSView(frame: rect)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        let title = makeLabel("Waiting for iPhone…", size: 20, bold: true)
        title.frame = NSRect(x: 24, y: 590, width: 372, height: 28)
        statusField = title

        let detail = makeLabel("", size: 12, bold: false)
        detail.frame = NSRect(x: 24, y: 510, width: 372, height: 72)
        detailField = detail

        qrView = NSImageView(frame: NSRect(x: 95, y: 250, width: 230, height: 230))
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.wantsLayer = true
        qrView.layer?.backgroundColor = NSColor.white.cgColor
        qrView.image = Self.qrImage("mouseme://connect?host=0.0.0.0&port=8237&name=Mac")

        enableButton = NSButton(frame: NSRect(x: 24, y: 196, width: 372, height: 36))
        enableButton.title = "Enable left & right clicks"
        enableButton.bezelStyle = .rounded
        enableButton.target = self
        enableButton.action = #selector(enableClicks)

        let clickStatus = makeLabel("Clicks: checking…", size: 12, bold: true)
        clickStatus.frame = NSRect(x: 24, y: 168, width: 372, height: 22)
        clickStatusField = clickStatus

        testLeftButton = NSButton(frame: NSRect(x: 24, y: 124, width: 180, height: 32))
        testLeftButton.title = "Test left click"
        testLeftButton.bezelStyle = .rounded
        testLeftButton.target = self
        testLeftButton.action = #selector(testLeft)

        testRightButton = NSButton(frame: NSRect(x: 216, y: 124, width: 180, height: 32))
        testRightButton.title = "Test right click"
        testRightButton.bezelStyle = .rounded
        testRightButton.target = self
        testRightButton.action = #selector(testRight)

        let hint = makeLabel(
            "Keep this window open. Drag this app to Applications if you haven’t. On iPhone: MouseMe → Connect → scan the QR.",
            size: 11,
            bold: false
        )
        hint.frame = NSRect(x: 24, y: 24, width: 372, height: 88)

        content.addSubview(title)
        content.addSubview(detail)
        content.addSubview(qrView)
        content.addSubview(enableButton)
        content.addSubview(clickStatus)
        content.addSubview(testLeftButton)
        content.addSubview(testRightButton)
        content.addSubview(hint)
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
    }

    private func makeLabel(_ text: String, size: CGFloat, bold: Bool) -> NSTextField {
        let f = NSTextField(labelWithString: text)
        f.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        f.lineBreakMode = .byWordWrapping
        f.maximumNumberOfLines = 4
        return f
    }

    @objc private func enableClicks() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshTrust()
    }

    private func refreshTrust() {
        enableButton.target = self
        enableButton.action = #selector(enableClicks)
        let trusted = AXIsProcessTrusted()
        enableButton.title = trusted ? "Left & right clicks enabled" : "Enable left & right clicks"
        enableButton.isEnabled = !trusted
        clickStatusField?.stringValue = trusted
            ? "Clicks: ON — left and right click from the iPhone"
            : "Clicks: OFF — macOS is blocking them until Accessibility is on"
        clickStatusField?.textColor = trusted ? .systemGreen : .systemOrange
        testLeftButton?.isEnabled = trusted
        testRightButton?.isEnabled = trusted
    }

    @objc private func testLeft() {
        injector.click(button: "left", action: "click")
    }

    @objc private func testRight() {
        injector.click(button: "right", action: "click")
    }

    @objc private func retryListen() {
        listener?.cancel()
        listener = nil
        fallbackAttempts = 0
        takeOverThenListen()
    }

    private func startListener() {
        let picked = HelperPortPicker.firstFree(preferred: 8237)
        boundPort = picked == 0 ? 8237 : picked
        let nwPort: NWEndpoint.Port = picked == 0 ? .any : (NWEndpoint.Port(rawValue: picked) ?? .any)
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = false
            listener = try NWListener(using: params, on: nwPort)
            let host = Host.current().localizedName ?? "Mac"
            listener?.service = NWListener.Service(name: "MouseMe \(host)", type: "_mouseme._tcp")
            listener?.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener?.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async { self?.onListener(state) }
            }
            listener?.start(queue: .global(qos: .userInitiated))
        } catch {
            showBusyPort(error.localizedDescription)
        }
    }

    private func onListener(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let p = listener?.port?.rawValue { boundPort = p }
            refreshTrust()
            statusField.stringValue = "Waiting for iPhone…"
            showPairingQR(port: boundPort)
        case .waiting(let err):
            statusField.stringValue = "Allow Local Network"
            showPairingQR(port: boundPort, note: "macOS is asking for Local Network. Click Allow, then scan the QR.\n\(err.localizedDescription)")
        case .failed(let err):
            if isAddressInUse(err), fallbackAttempts < 8 {
                fallbackAttempts += 1
                let dead = listener
                listener = nil
                dead?.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.startListener()
                }
            } else {
                showBusyPort(err.localizedDescription)
                showPairingQR(port: boundPort, note: "Listener error — QR still encodes this Mac’s IP. Try Retry.")
            }
        default:
            showPairingQR(port: boundPort, note: "Starting listener…")
            break
        }
    }

    private func showBusyPort(_ raw: String) {
        statusField.stringValue = "Port was busy — retry"
        detailField.stringValue = """
        Another MouseMe or Helper is already receiving.
        Quit extra copies, then tap Retry. It will take the next free port.

        (\(raw))
        """
        enableButton.title = "Retry on a free port"
        enableButton.isEnabled = true
        enableButton.target = self
        enableButton.action = #selector(retryListen)
    }

    private func isAddressInUse(_ err: NWError) -> Bool {
        if case .posix(let code) = err, code == .EADDRINUSE { return true }
        let s = err.localizedDescription.lowercased()
        return s.contains("already in use") || s.contains("address in use") || s.contains("in use")
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.drop(conn) }
            if case .cancelled = state { self?.drop(conn) }
        }
        conn.start(queue: .global(qos: .userInitiated))
        DispatchQueue.main.async {
            self.statusField.stringValue = "Phone connected"
        }
        receive(conn, leftover: Data())
    }

    private func drop(_ conn: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(conn))
        DispatchQueue.main.async { [weak self] in
            if self?.connections.isEmpty == true {
                self?.statusField.stringValue = "Waiting for iPhone…"
            }
        }
    }

    private func receive(_ conn: NWConnection, leftover: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = leftover
            if let data { buf.append(data) }
            while let range = buf.range(of: Data([0x0A])) {
                let line = buf.subdata(in: buf.startIndex..<range.lowerBound)
                buf.removeSubrange(buf.startIndex..<range.upperBound)
                if let text = String(data: line, encoding: .utf8) {
                    self.handleLine(text, on: conn)
                }
            }
            if isComplete || error != nil {
                conn.cancel()
                self.drop(conn)
                return
            }
            self.receive(conn, leftover: buf)
        }
    }

    private func handleLine(_ line: String, on conn: NWConnection) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let raw = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let t = obj["t"] as? String
        else { return }

        if t == "ping" {
            let id = obj["id"] ?? NSNull()
            let payload = try? JSONSerialization.data(withJSONObject: ["t": "pong", "id": id])
            if var payload {
                payload.append(0x0A)
                conn.send(content: payload, completion: .contentProcessed { _ in })
            }
            return
        }
        if t == "hello" {
            let name = obj["name"] as? String ?? "iPhone"
            DispatchQueue.main.async {
                self.statusField.stringValue = "Connected: \(name)"
            }
            return
        }
        injector.apply(obj)
    }

    private static func localIP() -> String? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(80).bigEndian
        inet_pton(AF_INET, "8.8.8.8", &addr.sin_addr)
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return nil }
        defer { close(sock) }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard ok == 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    private static func qrImage(_ text: String) -> NSImage? {
        guard let data = text.data(using: .ascii),
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

final class EventInjector {
    private var scrollX: Double = 0
    private var scrollY: Double = 0
    private var lastClickButton: String?
    private var lastClickAt: Date?
    private var clickStreak: Int = 0
    private let hid = CGEventSource(stateID: .hidSystemState)

    func apply(_ evt: [String: Any]) {
        let t = evt["t"] as? String ?? ""
        switch t {
        case "move":
            move(dx: double(evt["dx"]), dy: double(evt["dy"]))
        case "click":
            click(button: evt["button"] as? String ?? "left", action: evt["action"] as? String ?? "click")
        case "scroll":
            scroll(dx: double(evt["dx"]), dy: double(evt["dy"]))
        case "key":
            key(evt["key"] as? String ?? "", mods: evt["mods"] as? [String] ?? [])
        case "text":
            type(evt["text"] as? String ?? "")
        case "media":
            media(evt["cmd"] as? String ?? "")
        case "jiggle":
            for (dx, dy) in [(40.0, 0.0), (-80.0, 0.0), (80.0, 0.0), (-40.0, 0.0), (0.0, 40.0), (0.0, -80.0), (0.0, 80.0), (0.0, -40.0)] {
                move(dx: dx, dy: dy)
                Thread.sleep(forTimeInterval: 0.02)
            }
        default:
            break
        }
    }

    private func double(_ any: Any?) -> Double {
        if let n = any as? NSNumber { return n.doubleValue }
        if let d = any as? Double { return d }
        return 0
    }

    private func move(dx: Double, dy: Double) {
        guard dx != 0 || dy != 0 else { return }
        var point = NSEvent.mouseLocation
        point.x += dx
        point.y += dy
        let maxY = NSScreen.screens.map(\.frame.maxY).max() ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: maxY - point.y))
    }

    func click(button: String, action: String) {
        let loc = CGEvent(source: nil)?.location ?? .zero
        let cgButton: CGMouseButton
        let down: CGEventType
        let up: CGEventType
        switch button {
        case "right":
            cgButton = .right; down = .rightMouseDown; up = .rightMouseUp
        case "middle":
            cgButton = .center; down = .otherMouseDown; up = .otherMouseUp
        default:
            cgButton = .left; down = .leftMouseDown; up = .leftMouseUp
        }
        let state: Int
        if action == "up" {
            state = max(clickStreak, 1)
        } else {
            state = nextClickState(for: button)
        }
        if action != "up" { post(down, at: loc, button: cgButton, clickState: state) }
        if action != "down" { post(up, at: loc, button: cgButton, clickState: state) }
    }

    private func nextClickState(for button: String) -> Int {
        let now = Date()
        if lastClickButton == button, let last = lastClickAt, now.timeIntervalSince(last) < 0.45 {
            clickStreak = min(clickStreak + 1, 3)
        } else {
            clickStreak = 1
        }
        lastClickButton = button
        lastClickAt = now
        return clickStreak
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int = 1) {
        guard let event = CGEvent(
            mouseEventSource: hid,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        if button == .center {
            event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        }
        event.post(tap: .cghidEventTap)
    }

    private func scroll(dx: Double, dy: Double) {
        scrollX += dx
        scrollY += dy
        let ix = scrollX.rounded(.towardZero)
        let iy = scrollY.rounded(.towardZero)
        guard ix != 0 || iy != 0 else { return }
        scrollX -= ix
        scrollY -= iy
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(iy),
            wheel2: Int32(ix),
            wheel3: 0
        ) else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.post(tap: .cghidEventTap)
    }

    private func type(_ string: String) {
        for scalar in string.unicodeScalars {
            var ch = UniChar(scalar.value & 0xFFFF)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func key(_ name: String, mods: [String]) {
        var flags: CGEventFlags = []
        for m in mods {
            switch m.lowercased() {
            case "cmd", "command", "win", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        let code = Self.keyCode(name)
        if code != 0xFFFF {
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                down.flags = flags
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                up.flags = flags
                up.post(tap: .cghidEventTap)
            }
        } else if name.count == 1 {
            type(name)
        }
    }

    private func media(_ cmd: String) {
        let code: CGKeyCode?
        switch cmd {
        case "volume_up": code = 0x48
        case "volume_down": code = 0x49
        case "mute": code = 0x4A
        default: code = nil
        }
        guard let code else { return }
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
            up.post(tap: .cghidEventTap)
        }
    }

    private static func keyCode(_ name: String) -> CGKeyCode {
        switch name.lowercased() {
        case "return", "enter": return 36
        case "tab": return 48
        case "space": return 49
        case "delete", "backspace": return 51
        case "escape", "esc": return 53
        case "left": return 123
        case "right": return 124
        case "down": return 125
        case "up": return 126
        default: return 0xFFFF
        }
    }
}

/// Close App Store MouseMe (and extra Helper copies) so Drop Dollar can own the port.
enum MouseMeTakeover {
    /// Always force-quit App Store MouseMe and extra helpers. `terminate()` alone is ignored.
    static func quitRivalsHard() -> [String] {
        let me = ProcessInfo.processInfo.processIdentifier
        var closed: [String] = []
        for app in NSWorkspace.shared.runningApplications {
            if app.processIdentifier == me { continue }
            guard isMouseMe(app) else { continue }
            let label = app.localizedName ?? app.bundleIdentifier ?? "MouseMe"
            app.terminate()
            app.forceTerminate()
            closed.append(label)
        }
        for pid in listeningPids(on: 8237) where pid != me {
            if processLooksLikeMouseMe(pid) {
                kill(pid, SIGKILL)
                closed.append("pid \(pid)")
            }
        }
        return closed
    }

    static func waitUntilPortFree(_ port: UInt16, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if HelperPortPicker.canBind(port) { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    static func killLingeringListeners(on port: UInt16) {
        let me = ProcessInfo.processInfo.processIdentifier
        for pid in listeningPids(on: port) where pid != me {
            if let app = NSRunningApplication(processIdentifier: pid), isMouseMe(app) {
                app.forceTerminate()
            } else if processLooksLikeMouseMe(pid) {
                kill(pid, SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private static func isMouseMe(_ app: NSRunningApplication) -> Bool {
        let bid = app.bundleIdentifier ?? ""
        if bid == "Fermoselle.MouseMe" || bid.hasPrefix("Fermoselle.MouseMe") { return true }
        if bid == "llc.dropdollar.MouseMeHelper" { return true }
        let name = app.localizedName ?? ""
        if name.localizedCaseInsensitiveContains("MouseMe") { return true }
        if let path = app.executableURL?.path, path.localizedCaseInsensitiveContains("MouseMe") { return true }
        return false
    }

    private static func processLooksLikeMouseMe(_ pid: Int32) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", "\(pid)", "-o", "comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.localizedCaseInsensitiveContains("MouseMe") || out.localizedCaseInsensitiveContains("mouseme")
    }

    private static func listeningPids(on port: UInt16) -> [Int32] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return [] }
        task.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }
}

enum HelperPortPicker {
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
