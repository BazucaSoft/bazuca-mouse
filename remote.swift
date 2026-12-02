import AppKit
import CryptoKit
import Network

// Universal Control: the mouse stays paired with this Mac, which also gets its button presses even while the
// cursor is on the other Mac. Then the action is sent to `mouse listen` there and done on that Mac instead.
//
// Which Mac has the cursor: the one whose pointer moved last. Universal Control keeps this Mac's own pointer
// still, parked at an outer screen edge, while it drives the other Mac, so the other Mac is only asked when
// the cursor sits on such an edge and hasn't moved here for a moment. Each question is one short TCP
// connection, signed with a key both Macs share (~/.config/mouse/remote-key, made by pairing: pairing.swift);
// nothing runs in between.

let remotePort: NWEndpoint.Port = 52525
let remoteKeyPath = configDir + "/remote-key"

/// Seconds since the pointer last moved on this Mac. Posted events (owl's "keep apps active") don't count.
func pointerIdle() -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved) }

func loadRemoteKey() -> SymmetricKey? {
    guard let s = try? String(contentsOfFile: remoteKeyPath, encoding: .utf8),
          let d = Data(base64Encoded: s.trimmingCharacters(in: .whitespacesAndNewlines)), d.count == 32 else { return nil }
    return SymmetricKey(data: d)
}

private func sign(_ text: String, _ key: SymmetricKey) -> String {
    text + " " + HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key).map { String(format: "%02x", $0) }.joined()
}

/// "0a1b…" → bytes; nil if it isn't hex.
private func hexData(_ s: String) -> Data? {
    guard s.count % 2 == 0 else { return nil }
    var d = Data(capacity: s.count / 2)
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
        d.append(b)
        i = j
    }
    return d
}

/// True when the pointer touches a screen edge with no other display beyond it.
private func atOuterEdge() -> Bool {
    let p = CGEvent(source: nil)?.location ?? .zero
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    let screens = ids.prefix(Int(n)).map { CGDisplayBounds($0) }
    func onScreen(_ q: CGPoint) -> Bool { screens.contains { $0.insetBy(dx: -0.5, dy: -0.5).contains(q) } }
    guard let s = screens.first(where: { $0.insetBy(dx: -1, dy: -1).contains(p) }) else { return false }
    let beyond = [(p.x <= s.minX + 1, CGPoint(x: s.minX - 2, y: p.y)), (p.x >= s.maxX - 1, CGPoint(x: s.maxX + 2, y: p.y)),
                  (p.y <= s.minY + 1, CGPoint(x: p.x, y: s.minY - 2)), (p.y >= s.maxY - 1, CGPoint(x: p.x, y: s.maxY + 2))]
    return beyond.contains { $0.0 && !onScreen($0.1) }
}

final class Remote {
    private let host: NWEndpoint.Host
    private let key: SymmetricKey
    private var downUntil = Date.distantPast

    init(host: String, key: SymmetricKey) {
        self.host = NWEndpoint.Host(host)
        self.key = key
    }

    func forward(_ id: String, _ action: Action) {
        let idle = pointerIdle()
        guard idle > 0.3, Date() >= downUntil, atOuterEdge() else { return perform(action) }
        let c = NWConnection(host: host, port: remotePort, using: .tcp)
        var done = false
        func finish(there: Bool, unreachable: Bool = false) {
            guard !done else { return }
            done = true
            c.cancel()
            if unreachable { downUntil = Date() + 10 }  // asleep or off: don't wait on every press
            if !there { perform(action) }
            if verbose { note("\(id): " + (there ? "done on the other Mac" : unreachable ? "other Mac unreachable" : "here")) }
        }
        c.stateUpdateHandler = { s in
            switch s {
            case let .failed(e), let .waiting(e):
                if !done { note("Could not reach \(self.host): \(e)") }
                finish(there: false, unreachable: true)
            default: break
            }
        }
        c.start(queue: .main)
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        c.send(content: Data(sign("v1 \(ms) \(String(format: "%.3f", idle)) \(id)", key).utf8), completion: .contentProcessed { _ in })
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
            DispatchQueue.main.async { finish(there: data?.first == UInt8(ascii: "1"), unreachable: data == nil) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { finish(there: false, unreachable: true) }
    }
}

var remote: Remote?

func setUpRemote() {
    remote = nil
    guard let host = config.remote, config.remoteEnabled else { return }
    guard let key = loadRemoteKey() else { return note("remote = \(host) is set, but \(remoteKeyPath) is missing or invalid.") }
    remote = Remote(host: host, key: key)
}

// MARK: - The other Mac: `mouse listen`

private var lastStamp = 0
private var listener: NWListener?
/// The key shared with the host; nil until paired.
var listenKey: SymmetricKey?

/// "1" when the action was done here (the pointer moved here more recently than on the sender), "0" otherwise.
private func answer(_ data: Data) -> Bool {
    guard let key = listenKey, let text = String(data: data, encoding: .utf8) else { return false }
    let parts = text.split(separator: " ", maxSplits: 4).map(String.init)
    guard parts.count == 5, parts[0] == "v1", let ms = Int(parts[1]), let senderIdle = Double(parts[2]),
          let mac = hexData(parts[4]),
          HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data(parts[0...3].joined(separator: " ").utf8), using: key)
    else { return false }
    // Fresh and never seen before: a recorded message can't be played again.
    let now = Int(Date().timeIntervalSince1970 * 1000)
    guard abs(now - ms) < 10_000, ms > lastStamp else { return false }
    lastStamp = ms
    guard pointerIdle() < senderIdle, let action = resolve(parts[3]) else { return false }
    perform(action)
    if verbose { note("Done: \(parts[3])") }
    return true
}

func runListener() {
    takeLock()
    startAtLoginOnFirstOpen()
    running = true
    config = Config.load()
    listenKey = loadRemoteKey()
    if listenKey == nil { note("Not paired yet: pair from the settings on the Mac the mouse is connected to.") }
    if !CGPreflightPostEventAccess() {
        promptOnce("accessibility") { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
        note("Missing Accessibility permission (needed to do the actions): System Settings → Privacy & Security → Accessibility.")
    }
    // The permission answer is cached for the life of the process: when Accessibility changes, exit and let
    // launchd start a new one.
    DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"),
                                                        object: nil, queue: .main) { _ in
        guard !CGPreflightPostEventAccess() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { note("Accessibility settings changed: restarting."); exit(1) }
    }
    // Reuse the port: right after a restart the previous process's connections can still hold it.
    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    do { listener = try NWListener(using: params, on: remotePort) } catch {
        note("Could not listen on port \(remotePort): \(error)"); exit(1)
    }
    // Found by the host's settings, for pairing (named after this Mac).
    listener?.service = NWListener.Service(type: bonjourType)
    listener?.newConnectionHandler = { c in
        c.start(queue: .main)
        c.receive(minimumIncompleteLength: 1, maximumLength: 512) { data, _, _, _ in
            if let data, data.starts(with: Data("pair1".utf8)) { return answerPairing(Lines(c, already: data)) }
            let here = data.map { answer($0) } ?? false
            c.send(content: Data([here ? 0x31 : 0x30]), completion: .contentProcessed { _ in c.cancel() })
        }
    }
    // A listener that can't take the port (e.g. the previous process still holds it) fails silently and
    // never takes a connection: exit and let launchd (KeepAlive) start a new one.
    listener?.stateUpdateHandler = { s in
        switch s {
        case .ready: note("Listening for actions from the other Mac (port \(remotePort)).")
        case let .failed(e): note("Could not listen on port \(remotePort): \(e)"); exit(1)
        default: break
        }
    }
    listener?.start(queue: .main)
    runApp()
}
