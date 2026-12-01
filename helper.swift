import Foundation
import IOKit.hid

// While Secure Input is on (e.g. a password field has the focus), macOS cuts every process that isn't root off
// from keyboard-like HID devices, and the MX mice are one (their HID++ collection sits next to a keyboard one):
// the diverted buttons stop reaching the app and the mouse can't be set up. So a small daemon, `helper`, runs as
// root and relays the mouse's HID++ reports to the app over a Unix
// socket. It only passes HID++ long reports (ID 0x11) both ways, never the keyboard collection's reports.
// It is optional (a checkbox in the settings, which asks for the administrator password): launchd runs a root-owned
// copy of the whole app, so that no user process can swap what runs as root. Root needs Input Monitoring too: the
// copy is left untouched, so it is the same app to macOS and shares the app's permission. An ad-hoc signed app's
// permission is tied to that exact build, so after an update the old copy is refused ("E") and must be installed
// again; until then the app reads the mouse itself.
// Frames are fixed-size: a type byte and up to 63 bytes of payload.
//   helper → app: "C" + name (mouse connected), "D" (disconnected), "R" + 20-byte input report,
//                 "E" (macOS doesn't let the helper open the mouse)
//   app → helper: "S" + 20-byte output report

let helperLabel = label + ".helper"
let helperSocket = "/var/run/\(helperLabel).sock"
let frameSize = 64

func unixAddress(_ path: String) -> sockaddr_un {
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &a.sun_path) { p in
        for (i, b) in path.utf8.prefix(p.count - 1).enumerated() { p[i] = b }
    }
    return a
}

func withSockaddr<T>(_ a: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
}

func writeFrame(_ fd: Int32, _ type: Character, _ payload: [UInt8] = []) -> Bool {
    var f = [UInt8](repeating: 0, count: frameSize)
    f[0] = type.asciiValue!
    for (i, b) in payload.prefix(frameSize - 1).enumerated() { f[1 + i] = b }
    return write(fd, f, frameSize) == frameSize
}

/// Reads what is available and returns the complete frames (the rest waits in `buf`); nil at end of connection.
func readFrames(_ fd: Int32, _ buf: inout [UInt8]) -> [[UInt8]]? {
    var chunk = [UInt8](repeating: 0, count: frameSize * 8)
    let n = read(fd, &chunk, chunk.count)
    guard n > 0 else { return n < 0 && errno == EAGAIN ? [] : nil }
    buf += chunk.prefix(n)
    var frames: [[UInt8]] = []
    while buf.count >= frameSize {
        frames.append(Array(buf.prefix(frameSize)))
        buf.removeFirst(frameSize)
    }
    return frames
}

// MARK: - Installing

let helperPlist = "/Library/LaunchDaemons/\(helperLabel).plist"
let helperApp = "/Library/PrivilegedHelperTools/\(helperLabel).app"
private let oldHelperTool = "/Library/PrivilegedHelperTools/\(helperLabel)"  // first version: a lone, re-signed binary

var helperInstalled: Bool { FileManager.default.fileExists(atPath: helperPlist) }

/// Installs or removes the helper; macOS asks for an administrator's password. Waits for the answer: false when
/// cancelled or failed.
func setHelper(_ on: Bool) -> Bool {
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return false }
    let bundle = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
    guard bundle.hasSuffix(".app") else { return false }
    let tool = helperApp + "/Contents/MacOS/" + exe.lastPathComponent
    func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    // The launchd plist is made by the root script itself: a file written beforehand as the user could be swapped
    // by another process before root installs it.
    let job: [String: Any] = ["Label": helperLabel, "ProgramArguments": [tool, "helper"], "RunAtLoad": true,
                              "KeepAlive": true, "StandardErrorPath": "/Library/Logs/mouse-helper.log"]
    guard let json = (try? JSONSerialization.data(withJSONObject: job)).flatMap({ String(data: $0, encoding: .utf8) })
    else { return false }
    let stop = "launchctl bootout system/\(helperLabel) 2>/dev/null && sleep 2; "  // bootstrap right after bootout fails
    let script = on
        ? stop + "rm -rf \(q(helperApp)) \(q(oldHelperTool)); mkdir -p /Library/PrivilegedHelperTools"
            + " && ditto \(q(bundle)) \(q(helperApp)) && chown -R root:wheel \(q(helperApp)) && chmod -R go-w \(q(helperApp))"
            + " && printf %s \(q(json)) | plutil -convert xml1 -o \(q(helperPlist)) -"
            + " && chown root:wheel \(q(helperPlist)) && chmod 644 \(q(helperPlist)) && launchctl bootstrap system \(q(helperPlist))"
        : stop + "rm -rf \(q(helperApp)); rm -f \(q(helperPlist)) \(q(oldHelperTool))"
    let prompt = on ? "Bazuca Mouse wants to install a helper that keeps the buttons working in password fields."
                    : "Bazuca Mouse wants to remove its helper."
    let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    guard run("/usr/bin/osascript", ["-e", "do shell script \"\(esc(script))\" with prompt \"\(esc(prompt))\" with administrator privileges"]) == 0
    else { return false }
    // Installed is not yet running: it makes its socket within a moment.
    if on {
        for _ in 0..<50 where access(helperSocket, F_OK) != 0 { usleep(100_000) }
        if access(helperSocket, F_OK) != 0 { note("The helper was installed but isn't running: see /Library/Logs/mouse-helper.log.") }
    }
    return true
}

// MARK: - The daemon (root)

private var hppDevice: IOHIDDevice?
private var hppName = ""
/// The connected apps (usually one; `mouse info` from a terminal is another). Every one gets every report.
private final class Client {
    let fd: Int32
    var source: DispatchSourceRead?
    var buf: [UInt8] = []
    init(_ fd: Int32) { self.fd = fd }
}
private var clients: [Int32: Client] = [:]
private var lastSetReportError = kIOReturnSuccess
private var hidOpen = false  // false: macOS refused (no Input Monitoring for this build)

private func toClients(_ type: Character, _ payload: [UInt8] = []) {
    for c in clients.values where !writeFrame(c.fd, type, payload) { drop(c) }
}

private func drop(_ c: Client) {
    c.source?.cancel()  // closes the socket (cancel handler)
    clients[c.fd] = nil
}

func runHelper() -> Never {
    running = true
    guard geteuid() == 0 else { note("The helper only works as root (launchd starts it)."); exit(1) }
    signal(SIGPIPE, SIG_IGN)

    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let match: [String: Int] = [kIOHIDVendorIDKey: 0x046D, kIOHIDDeviceUsagePageKey: 0xFF43, kIOHIDDeviceUsageKey: 0x0202]
    IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
    IOHIDManagerRegisterDeviceMatchingCallback(mgr, { _, _, _, dev in
        guard hidOpen, let name = mxMasterName(dev) else { return }
        hppDevice = dev
        hppName = name
        toClients("C", Array(hppName.utf8))
    }, nil)
    IOHIDManagerRegisterDeviceRemovalCallback(mgr, { _, _, _, dev in
        guard let d = hppDevice, CFEqual(d, dev) else { return }
        hppDevice = nil
        toClients("D")
    }, nil)
    IOHIDManagerRegisterInputReportCallback(mgr, { _, _, sender, _, _, report, len in
        guard len >= 20, report[0] == 0x11, let d = hppDevice, let s = sender,
              CFEqual(d, Unmanaged<IOHIDDevice>.fromOpaque(s).takeUnretainedValue()) else { return }
        toClients("R", Array(UnsafeBufferPointer(start: report, count: 20)))
    }, nil)
    IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
    hidOpen = r == kIOReturnSuccess
    if !hidOpen { note("Could not open the HID devices (\(String(UInt32(bitPattern: r), radix: 16))): the app reads the mouse itself.") }

    // Only the user logged in at the console may connect (it's the one using the mouse).
    unlink(helperSocket)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = unixAddress(helperSocket)
    guard server >= 0, withSockaddr(&addr, { bind(server, $0, $1) }) == 0, listen(server, 4) == 0 else {
        note("Could not listen on \(helperSocket): \(String(cString: strerror(errno)))"); exit(1)
    }
    chmod(helperSocket, 0o666)
    let accepts = DispatchSource.makeReadSource(fileDescriptor: server, queue: .main)
    accepts.setEventHandler {
        let fd = accept(server, nil, nil)
        guard fd >= 0 else { return }
        var uid: uid_t = 0, gid: gid_t = 0, console = stat()
        guard getpeereid(fd, &uid, &gid) == 0, stat("/dev/console", &console) == 0, uid == console.st_uid || uid == 0 else {
            close(fd); return
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)  // a client that stops reading (a suspended `mouse info`) is dropped, not waited for
        let c = Client(fd)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler {
            guard let frames = readFrames(fd, &c.buf) else { return drop(c) }
            for f in frames where f[0] == UInt8(ascii: "S") && f[1] == 0x11 {
                guard let d = hppDevice else { continue }
                let r = IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 0x11, Array(f[1...20]), 20)
                if r != kIOReturnSuccess && r != lastSetReportError { note("SetReport failed (\(String(UInt32(bitPattern: r), radix: 16)))") }
                lastSetReportError = r
            }
        }
        src.setCancelHandler { close(fd) }
        c.source = src
        clients[fd] = c
        src.resume()
        if !hidOpen { if !writeFrame(fd, "E") { drop(c) } }
        else if hppDevice != nil && !writeFrame(fd, "C", Array(hppName.utf8)) { drop(c) }
    }
    accepts.resume()

    // Installing it again replaces this copy: exit so launchd (KeepAlive) starts the new one.
    let exe = open(Bundle.main.executablePath ?? "", O_EVTONLY)
    let replaced = DispatchSource.makeFileSystemObjectSource(fileDescriptor: exe, eventMask: [.delete, .rename], queue: .main)
    replaced.setEventHandler { note("The app was replaced: restarting."); exit(0) }
    if exe >= 0 { replaced.resume() }
    note("Helper running.")
    CFRunLoopRun()
    exit(0)
}

// MARK: - The app's end

/// The connection to the helper, when it runs: then the app reaches the mouse only through it.
enum Helper {
    private(set) static var fd: Int32 = -1
    private static var buf: [UInt8] = []
    private static var cf: CFFileDescriptor?
    private static var source: CFRunLoopSource?
    static var connected: Bool { fd >= 0 }
    /// The helper can't open the mouse ("E"): not used again until it is installed again or the app restarts.
    static var refused = false

    /// Connects if the helper is running (cheap when it isn't installed: no socket file).
    static func connect() -> Bool {
        guard fd < 0, !refused, access(helperSocket, F_OK) == 0 else { return false }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var addr = unixAddress(helperSocket)
        guard withSockaddr(&addr, { Darwin.connect(s, $0, $1) }) == 0 else { close(s); return false }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        fd = s
        buf = []
        // A run loop source in the common modes, like the IOHIDManager's: Mouse.call() waits for replies by
        // running the loop, and presses must also arrive while a menu is open.
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        let f = CFFileDescriptorCreate(nil, s, false, { f, _, _ in
            Helper.readable()
            if Helper.connected { CFFileDescriptorEnableCallBacks(f, kCFFileDescriptorReadCallBack) }
        }, nil)
        CFFileDescriptorEnableCallBacks(f, kCFFileDescriptorReadCallBack)
        cf = f  // the run loop source doesn't keep it alive
        source = CFFileDescriptorCreateRunLoopSource(nil, f, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        if running { note("Using the helper.") }
        return true
    }

    static func send(_ report: [UInt8]) -> Bool {
        guard fd >= 0 else { return false }
        if writeFrame(fd, "S", report) { return true }
        disconnect()
        return false
    }

    private static func readable() {
        guard fd >= 0 else { return }
        guard let frames = readFrames(fd, &buf) else { return disconnect() }
        for f in frames {
            switch f[0] {
            case UInt8(ascii: "C"):
                let m = Mouse(name: String(decoding: f[1...].prefix { $0 != 0 }, as: UTF8.self))
                mouse = m
                DispatchQueue.main.async { onConnect?(m) }  // not inside this callback: setting up waits for replies
            case UInt8(ascii: "D"):
                lost()
            case UInt8(ascii: "E"):
                refused = true
                note("The helper has no access to the mouse (installed before an update?): reading it directly.")
                disconnect()
                SettingsWindow.shared?.reload()
                return
            case UInt8(ascii: "R"):
                mouse?.handle(Array(f[1...20]))
            default: break
            }
        }
    }

    private static func lost() {
        guard let m = mouse else { return }
        mouse = nil
        if running { note("Disconnected: \(m.name)") }
        SettingsWindow.shared?.reload()
    }

    /// The helper went away (restarted, removed): open the mouse directly until it is back.
    private static func disconnect() {
        if let source { CFRunLoopSourceInvalidate(source) }
        source = nil
        cf = nil
        close(fd)
        fd = -1
        lost()
        if running { note("Lost the helper.") }
        _ = openHID()
    }
}
