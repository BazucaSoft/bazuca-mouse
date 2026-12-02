import AppKit
import CryptoKit
import Network
import SystemConfiguration

// Pairing for Universal Control: the two Macs agree on the shared key over the network, so nobody has to make
// or copy it by hand. The secondary advertises itself over Bonjour while it runs; the host lists those Macs in its
// settings and the user picks one. Then, over one TCP connection to the secondary's port, in text lines:
//   host → "pair1 <SHA-256 of its public key> <its name>"   a commitment: it can't choose its key after seeing
//                                                           the other one, so nobody in between can aim for a code
//   secondary → "pub <public key> <its name> <its .local host name>", or "closed" (its settings aren't open)
//   host → "reveal <public key>"
// Both derive the key and a 6-digit code from a Curve25519 agreement. Both Macs show the code, and the user clicks
// Pair on the secondary only if they match: someone in between would have made different codes. Then
// secondary → "ok" (or "no"), and each saves the key. Keys and names are in base64 (names have spaces).

let bonjourType = "_bazucamouse._tcp"

/// "Francisco's MacBook Pro"
func computerName() -> String { SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac" }

/// "Franciscos-MacBook-Pro.local": what the host connects to for every action.
func localHostName() -> String {
    (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } ?? ProcessInfo.processInfo.hostName
}

private func b64(_ d: Data) -> String { d.base64EncodedString() }
private func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
private func unb64(_ s: String) -> String? { Data(base64Encoded: s).map { String(decoding: $0, as: UTF8.self) } }

enum Pairing {
    /// The shared key and the code both Macs show ("123 456"), bound to both public keys.
    static func derive(_ shared: SharedSecret, hostKey: Data, secondaryKey: Data) -> (key: SymmetricKey, code: String) {
        let salt = hostKey + secondaryKey
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                 sharedInfo: Data("bazuca-mouse remote-key".utf8), outputByteCount: 32)
        let c = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                               sharedInfo: Data("bazuca-mouse code".utf8), outputByteCount: 4)
        let n = c.withUnsafeBytes { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } } % 1_000_000
        let s = String(format: "%06d", n)
        return (key, s.prefix(3) + " " + s.suffix(3))
    }
}

/// Text lines over a TCP connection (started on the main queue).
final class Lines {
    let c: NWConnection
    private var buf: Data

    init(_ c: NWConnection, already: Data = Data()) {
        self.c = c
        buf = already
    }

    func send(_ words: String...) {
        c.send(content: Data((words.joined(separator: " ") + "\n").utf8), completion: .contentProcessed { _ in })
    }

    /// The next line; nil when the other side closed the connection (or sent something too long).
    func read(_ done: @escaping (String?) -> Void) {
        if let i = buf.firstIndex(of: 0x0A) {
            let line = String(decoding: buf[buf.startIndex..<i], as: UTF8.self)
            buf.removeSubrange(buf.startIndex...i)
            return done(line)
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, _, _ in
            guard let data, !data.isEmpty, buf.count + data.count <= 8192 else { return done(nil) }
            buf += data
            read(done)
        }
    }

    /// After what was sent has gone out.
    func close() {
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [c] _ in c.cancel() })
    }
}

func saveRemoteKey(_ key: SymmetricKey) {
    let text = key.withUnsafeBytes { Data($0) }.base64EncodedString() + "\n"
    try? FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true)
    if !FileManager.default.createFile(atPath: remoteKeyPath, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) {
        note("Could not save \(remoteKeyPath).")
    }
    listenKey = key
}

// MARK: - The secondary's side

/// Set while the settings window is open on the secondary (pairing is only possible then): asks the user to compare
/// the code. Returns a way to take the question away (the host gave up).
var confirmPairing: ((_ host: String, _ code: String, _ answer: @escaping (Bool) -> Void) -> () -> Void)?
private var pairingBusy = false

/// A connection whose first line starts with "pair1".
func answerPairing(_ lines: Lines) {
    lines.read { line in
        let w = (line ?? "").split(separator: " ").map(String.init)
        guard w.count == 3, w[0] == "pair1", let commit = Data(base64Encoded: w[1]), commit.count == 32,
              let host = unb64(w[2]) else { return lines.c.cancel() }
        guard let confirm = confirmPairing, !pairingBusy else {
            lines.send("closed")
            return lines.close()
        }
        pairingBusy = true
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let myKey = mine.publicKey.rawRepresentation
        lines.send("pub", b64(myKey), b64(computerName()), localHostName())
        lines.read { line in
            let w = (line ?? "").split(separator: " ").map(String.init)
            guard w.count == 2, w[0] == "reveal", let hostKey = Data(base64Encoded: w[1]),
                  Data(SHA256.hash(data: hostKey)) == commit,
                  let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hostKey),
                  let shared = try? mine.sharedSecretFromKeyAgreement(with: pub) else {
                pairingBusy = false
                return lines.c.cancel()
            }
            let (key, code) = Pairing.derive(shared, hostKey: hostKey, secondaryKey: myKey)
            var answered = false
            let dismiss = confirm(host, code) { ok in
                guard !answered else { return }
                answered = true
                pairingBusy = false
                if ok {
                    saveRemoteKey(key)
                    note("Paired with \(host).")
                    SettingsWindow.shared?.reloadSoon()
                }
                lines.send(ok ? "ok" : "no")
                lines.close()
            }
            // Nothing more comes from the host: a read that ends means it gave up (cancelled, timed out).
            lines.read { _ in if !answered { dismiss() } }
        }
    }
}

// MARK: - The host's side

/// Finds the Macs where Bazuca Mouse runs as the secondary.
final class MacFinder {
    private var browser: NWBrowser?
    private(set) var found: [(name: String, endpoint: NWEndpoint)] = []
    var onChange: (() -> Void)?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var seen = Set<String>()  // the same Mac on Wi-Fi and Ethernet
            self?.found = results.compactMap { r -> (String, NWEndpoint)? in
                guard case let .service(name, _, _, _) = r.endpoint, seen.insert(name).inserted else { return nil }
                return (name, r.endpoint)
            }.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
            self?.onChange?()
        }
        b.stateUpdateHandler = { s in if case let .failed(e) = s { note("Could not look for other Macs: \(e)") } }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}

/// One pairing in progress (it outlives the settings window if that is closed meanwhile).
final class PairingClient {
    enum State: Equatable { case connecting, code(String), paired, failed(String) }

    static let changed = Notification.Name("PairingChanged")
    private(set) static var current: PairingClient?

    let name: String  // the other Mac's
    private(set) var state = State.connecting {
        didSet { NotificationCenter.default.post(name: Self.changed, object: self) }
    }
    private let lines: Lines
    private let mine = Curve25519.KeyAgreement.PrivateKey()

    static func start(_ endpoint: NWEndpoint, name: String) {
        current?.cancel()
        let p = PairingClient(endpoint, name: name)
        current = p
        p.run()
    }

    private init(_ endpoint: NWEndpoint, name: String) {
        self.name = name
        lines = Lines(NWConnection(to: endpoint, using: .tcp))
    }

    var active: Bool {
        switch state {
        case .connecting, .code: return true
        case .paired, .failed: return false
        }
    }

    /// Given up by the user: no message.
    func cancel() { finish(.failed("")) }

    private func finish(_ s: State) {
        guard active else { return }
        state = s
        lines.c.cancel()
    }

    private func run() {
        lines.c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .waiting = s { finish(.failed("Could not reach \(name).")) }
            if case .failed = s { finish(.failed("Could not reach \(name).")) }
        }
        lines.c.start(queue: .main)
        let myKey = mine.publicKey.rawRepresentation
        lines.send("pair1", b64(Data(SHA256.hash(data: myKey))), b64(computerName()))
        lines.read { [weak self] line in
            guard let self, state == .connecting else { return }
            let w = (line ?? "").split(separator: " ").map(String.init)
            if w.first == "closed" {
                return finish(.failed("Open Bazuca Mouse’s settings on \(name) and try again."))
            }
            guard w.count == 4, w[0] == "pub", let theirKey = Data(base64Encoded: w[1]),
                  let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirKey),
                  let shared = try? mine.sharedSecretFromKeyAgreement(with: pub) else {
                return finish(.failed("\(name) didn’t answer as expected. Is Bazuca Mouse up to date there?"))
            }
            let host = w[3]
            let (key, code) = Pairing.derive(shared, hostKey: myKey, secondaryKey: theirKey)
            lines.send("reveal", b64(myKey))
            state = .code(code)
            lines.read { [weak self] line in
                guard let self, case .code = state else { return }
                switch line {
                case "ok":
                    saveRemoteKey(key)
                    config.remote = host
                    config.remoteEnabled = true
                    saveConfig()
                    note("Paired with \(name) (\(host)).")
                    finish(.paired)
                case "no": finish(.failed("Not paired: cancelled on \(name)."))
                default: finish(.failed("The connection to \(name) was lost."))
                }
            }
        }
        // Nobody clicked on the other Mac.
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            self?.finish(.failed("Not paired: nobody confirmed on \(self?.name ?? "the other Mac") in time."))
        }
    }
}
