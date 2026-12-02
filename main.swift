import AppKit
import ServiceManagement
import Security
import CoreGraphics
import IOKit.hid

var config = Config()
var verbose = false
var running = false  // true in `run` mode
var mouse: Mouse?
var manager: IOHIDManager?
var onConnect: ((Mouse) -> Void)?
var signalSources: [DispatchSourceSignal] = []

let label = "com.bazucasoft.mouse"
let plistPath = home + "/Library/LaunchAgents/\(label).plist"  // macOS 12 and ad-hoc builds (see signedWithTeam)
let agentLabel = label + ".agent"  // the login item inside the app (macOS 13+)
let logPath = home + "/Library/Logs/mouse.log"

let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss "; return f }()
let fineTimeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS "; return f }()

/// Messages go to stderr (the log file when run by launchd); in `run` mode they get a timestamp.
func note(_ s: String) {
    fputs((running ? (verbose ? fineTimeFormat : timeFormat).string(from: Date()) : "") + s + "\n", stderr)
}

/// Asks for a permission (and lists the app in System Settings) once per installed build: while a permission is
/// missing the process exits and launchd starts it again, which would otherwise ask every few seconds.
func promptOnce(_ what: String, _ ask: () -> Void) {
    let path = configDir + "/asked-" + what
    let exe = Bundle.main.executablePath ?? ""
    let build = ((try? FileManager.default.attributesOfItem(atPath: exe))?[.modificationDate] as? Date)
        .map { String($0.timeIntervalSince1970) } ?? ""
    if (try? String(contentsOfFile: path, encoding: .utf8)) == build { return }
    try? build.write(toFile: path, atomically: true, encoding: .utf8)
    ask()
}

// MARK: - HID

/// Switches to the helper when it runs (launchd starts it, and it may come up after the app).
func useHelper() -> Bool {
    guard Helper.connect() else { return false }
    if let mgr = manager {
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
        mouse = nil
    }
    return true
}

func openHID() -> Bool {
    if useHelper() { return true }
    guard manager == nil else { return true }
    guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
        promptOnce("listen") { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
        return false
    }
    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    // Only Logitech's HID++ collection (usage page 0xFF43), which the mice expose over Bluetooth.
    let match: [String: Int] = [kIOHIDVendorIDKey: 0x046D, kIOHIDDeviceUsagePageKey: 0xFF43, kIOHIDDeviceUsageKey: 0x0202]
    IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
    IOHIDManagerRegisterDeviceMatchingCallback(mgr, { _, _, _, dev in
        guard let name = mxMasterName(dev) else { return }
        let m = Mouse(dev, name: name)
        mouse = m
        onConnect?(m)
    }, nil)
    IOHIDManagerRegisterDeviceRemovalCallback(mgr, { _, _, _, dev in
        guard let m = mouse, let d = m.dev, CFEqual(d, dev) else { return }
        mouse = nil
        if running { note("Disconnected: \(m.name)") }
        SettingsWindow.shared?.reload()
    }, nil)
    IOHIDManagerRegisterInputReportCallback(mgr, { _, _, sender, _, _, report, len in
        guard len >= 20, report[0] == 0x11, let m = mouse, let d = m.dev, let s = sender,
              CFEqual(d, Unmanaged<IOHIDDevice>.fromOpaque(s).takeUnretainedValue()) else { return }
        m.handle(Array(UnsafeBufferPointer(start: report, count: 20)))
    }, nil)
    // Common modes: presses must also arrive while the menu bar menu is open (event tracking mode).
    IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return false }
    manager = mgr
    return true
}

// MARK: - Dark wake

/// The Mac also wakes up "dark" (screen off: network, maintenance, Power Nap) and reconnects the mouse. Then any
/// request to the mouse makes it answer, macOS counts the answer as "Bluetooth LE HID activity" and wakes up fully:
/// the Mac would never stay asleep. So the mouse is only talked to in a full wake (graphics on).
private let pmGetCapabilities: (@convention(c) () -> UInt32)? = {
    let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    return dlsym(iokit, "IOPMConnectionGetSystemCapabilities").map { unsafeBitCast($0, to: (@convention(c) () -> UInt32).self) }
}()

/// False in a dark wake. kIOPMCapabilityGraphics (0x2), from IOPMLibPrivate.h; unknown counts as awake.
func fullyAwake() -> Bool {
    guard let caps = pmGetCapabilities else { return true }
    return caps() & 0x2 != 0
}

/// A setUp() waiting for the full wake: run when it comes (and every 3 s meanwhile, in case the notice is missed).
private var afterWake: (() -> Void)?

func runAfterWake() {
    let f = afterWake
    afterWake = nil
    f?()
}

/// Discovers the mouse's controls (the first time) and applies the config, retrying every 3 s until it works.
/// `waking`: it was set up before and lost it (woke up, Secure Input ended): only logged if it needed retries.
func setUp(_ m: Mouse, waking: Bool = false) {
    guard !m.settingUp else { return }
    m.settingUp = true
    var logged: String?
    func attempt(_ n: Int) {
        guard mouse === m else { m.settingUp = false; return }  // disconnected meanwhile
        guard fullyAwake() else {
            afterWake = { attempt(n) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { runAfterWake() }
            return
        }
        if (m.discovered || m.discover()) && m.apply() {
            m.settingUp = false
            if !waking {
                m.readBattery()
                // Buttons this app doesn't know yet (0x00D7 is a virtual one), to add them.
                let other = m.cids.filter { c in c.value & 0x20 != 0 && c.key != 0x00D7 && !controls.contains { $0.cid == c.key } }
                if !other.isEmpty { note("Other buttons on \(m.name): " + other.keys.sorted().map { String(format: "0x%04X", $0) }.joined(separator: ", ")) }
            }
            if !waking || n > 1 { SettingsWindow.shared?.reload() }
            if !waking || n > 1 { note((waking ? "Set up again: " : "Connected: ") + m.name + (n > 1 ? " (after \(n) attempts)" : "")) }
            return
        }
        // Logged when the reason changes, not on every attempt.
        let why = m.lastError == kIOReturnNotPermitted
            ? "macOS refuses access to \(m.name)"
              + (secureInputApp().map { ": Secure Input is on in \($0) (a password field?)" } ?? "")
              + ". Retrying until it ends."
            : "No answer from \(m.name), retrying."
        if why != logged { note(why); logged = why }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { attempt(n + 1) }
    }
    attempt(1)
}

/// The app with Secure Input on (e.g. a focused password field), if any. Then macOS refuses SetReport on
/// keyboard-like devices, which the MX mice are (their HID++ collection sits next to a keyboard one).
func secureInputApp() -> String? {
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    defer { IOObjectRelease(root) }
    guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? [[String: Any]] else { return nil }
    for u in users {
        if let pid = u["kCGSSessionSecureInputPID"] as? Int, pid != 0 {
            return NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName ?? "pid \(pid)"
        }
    }
    return nil
}

func waitForMouse(_ seconds: Double) -> Mouse? {
    let end = CFAbsoluteTimeGetCurrent() + seconds
    while mouse == nil && CFAbsoluteTimeGetCurrent() < end { CFRunLoopRunInMode(.defaultMode, 0.1, true) }
    return mouse
}

let permissionHelp = """
    Missing Input Monitoring permission.
    System Settings → Privacy & Security → Input Monitoring → turn on Bazuca Mouse.
    """

// MARK: - Commands

func runDaemon() {
    // launchd can't put "~" in the bundled plist's StandardErrorPath, so the log is opened here.
    if isatty(STDERR_FILENO) == 0 { freopen(logPath, "a", stderr); setvbuf(stderr, nil, _IOLBF, 0) }  // freopen makes it fully buffered
    takeLock()
    startAtLoginOnFirstOpen()

    running = true
    config = Config.load()
    bindings = config.bindings()
    setUpRemote()

    if optionsPlusRunning() {
        note("Warning: Logi Options+ is running and will conflict with mouse. Quit it first.")
    }
    if !CGPreflightPostEventAccess() {
        promptOnce("accessibility") { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
        note("Missing Accessibility permission (needed to send shortcuts): System Settings → Privacy & Security → Accessibility.")
    }

    onConnect = { m in setUp(m) }
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in runAfterWake() }
    }

    // While Secure Input is on, the mouse can wake up and lose its setup without this program being allowed
    // to redo it (or even to see it): set it up again when Secure Input ends.
    var secureInput = secureInputApp() != nil
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
        if manager != nil { _ = useHelper() }
        let on = secureInputApp() != nil
        if secureInput && !on, let m = mouse { setUp(m, waking: true) }
        secureInput = on
    }

    // SIGHUP reloads the config; SIGTERM/SIGINT give the mouse back its normal behaviour before exiting.
    // SIGUSR1 (`kill -USR1 <pid>`) turns the detailed log (presses, actions, desktops, in ms) on or off.
    for sig in [SIGHUP, SIGTERM, SIGINT, SIGUSR1] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler {
            if sig == SIGUSR1 {
                verbose.toggle()
                note("Detailed log \(verbose ? "on" : "off").")
            } else if sig == SIGHUP {
                config = Config.load()
                bindings = config.bindings()
                setUpRemote()
                mouse?.apply()
                note("Config reloaded.")
                SettingsWindow.shared?.reload()
            } else {
                // At shutdown Bluetooth may already be going down and SetReport then blocks in the kernel,
                // stalling the shutdown: give the restore half a second at most.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { _exit(0) }
                mouse?.apply(restore: true)
                exit(0)
            }
        }
        src.resume()
        signalSources.append(src)
    }

    // The permission answer is cached for the life of the process: wait, then exit so launchd
    // (KeepAlive) starts a new one that sees the current setting.
    if !openHID() {
        note(permissionHelp)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(1) }
    }
    // NSApplication's loop rather than CFRunLoopRun: posting media keys goes through NSEvent, which
    // connects the process to the WindowServer, and an app that never takes its events shows as
    // "Not Responding" in Activity Monitor.
    runApp()
}

func runInfo() {
    guard openHID() else { note(permissionHelp); exit(1) }
    guard let m = waitForMouse(3) else { note("No MX Master found over Bluetooth."); exit(1) }
    guard m.discover() else { note("\(m.name) did not answer."); exit(1) }
    print("\(m.name) — connected over Bluetooth\n")
    print("Buttons:")
    for (cid, flags) in m.cids.sorted(by: { $0.key < $1.key }) {
        let hex = String(cid, radix: 16, uppercase: true)
        let name = controls.first { $0.cid == cid }?.label ?? "other"
        var extra: [String] = []
        if flags & 0x20 != 0 { extra.append("configurable") }
        if flags & 0x100 != 0 { extra.append("gestures") }
        print("  0x\(String(repeating: "0", count: 4 - hex.count))\(hex)  \(name.padding(toLength: 22, withPad: " ", startingAt: 0))\(extra.joined(separator: ", "))")
    }
    print("\nThumb wheel: \(m.idx[featThumbwheel] != nil ? "yes" : "no")")
}

// MARK: - Interactive config

func prompt(_ s: String) -> String? {
    print(s, terminator: "")
    fflush(stdout)
    return readLine()?.trimmingCharacters(in: .whitespaces)
}

func row(_ k: String, _ label: String, _ value: String) -> String {
    "  \(k)) " + label.padding(toLength: 24, withPad: " ", startingAt: 0) + value
}

func pickAction(_ title: String, _ current: String) -> String {
    print("\n\(title) — current: \(describe(current))")
    for (i, p) in presets.enumerated() { print("  \(i + 1)) \(p.label)") }
    print("  k) Keyboard shortcut…")
    print("  b) Back")
    while let s = prompt("> ") {
        if s.isEmpty || s == "b" { return current }
        if s == "k" {
            print("  Type the shortcut, e.g. cmd+shift+4, ctrl+left, opt+space, f5 (empty to cancel)")
            while let k = prompt("  shortcut> "), !k.isEmpty {
                if parseKeys(k) != nil { return "keys:" + k.lowercased() }
                print("  Not understood. Modifiers: cmd ctrl opt shift fn · keys: a–z 0–9 f1–f20 left right up down space tab return esc delete home end pageup pagedown")
            }
            continue
        }
        if let n = Int(s), n >= 1, n <= presets.count { return presets[n - 1].id }
        print("  Invalid option.")
    }
    return current
}

func gestureMenu(_ cfg: inout Config) {
    let items = [("gesture", "Click"), ("gesture-up", "Drag ↑"), ("gesture-down", "Drag ↓"),
                 ("gesture-left", "Drag ←"), ("gesture-right", "Drag →")]
    while true {
        print("\nGesture button (hold and move the mouse)")
        for (i, it) in items.enumerated() { print(row("\(i + 1)", it.1, describe(cfg.get(it.0)))) }
        print("  b) Back")
        guard let s = prompt("> "), s != "b", !s.isEmpty else { return }
        guard let n = Int(s), n >= 1, n <= items.count else { print("  Invalid option."); continue }
        let (key, name) = items[n - 1]
        cfg.map[key] = pickAction("Gesture — \(name)", cfg.get(key))
        if key != "gesture" { cfg.gestureButtons.insert("gesture") }
    }
}

let wheelPresets: [(label: String, up: String, down: String)] = [
    ("Normal (horizontal scroll)", "default", "default"),
    ("Brightness", "brightness-up", "brightness-down"),
    ("Volume", "volume-up", "volume-down"),
    ("Desktops", "desktop-right", "desktop-left"),
    ("Zoom", "keys:cmd+=", "keys:cmd+-"),
    ("Tabs", "keys:ctrl+tab", "keys:ctrl+shift+tab"),
]

func describeWheel(_ cfg: Config) -> String {
    let up = cfg.get("wheel-up"), down = cfg.get("wheel-down")
    if let p = wheelPresets.first(where: { $0.up == up && $0.down == down }) {
        return up == "default" ? p.label : "\(p.label) (step \(cfg.wheelStep))"
    }
    return "↑ \(describe(up)) · ↓ \(describe(down)) (step \(cfg.wheelStep))"
}

func wheelMenu(_ cfg: inout Config) {
    while true {
        print("\nThumb wheel — current: \(describeWheel(cfg))")
        for (i, p) in wheelPresets.enumerated() { print("  \(i + 1)) \(p.label)") }
        print("  c) Custom (one action per direction)")
        print("  s) Step (current: \(cfg.wheelStep); lower = faster)")
        print("  b) Back")
        guard let s = prompt("> "), s != "b", !s.isEmpty else { return }
        switch s {
        case "c":
            cfg.map["wheel-up"] = pickAction("Wheel up", cfg.get("wheel-up"))
            cfg.map["wheel-down"] = pickAction("Wheel down", cfg.get("wheel-down"))
        case "s":
            if let v = prompt("  step (1–50)> "), let n = Int(v), (1...50).contains(n) { cfg.wheelStep = n }
            else { print("  Invalid value.") }
        default:
            guard let n = Int(s), n >= 1, n <= wheelPresets.count else { print("  Invalid option."); continue }
            cfg.map["wheel-up"] = wheelPresets[n - 1].up
            cfg.map["wheel-down"] = wheelPresets[n - 1].down
            return
        }
    }
}

func runConfig() {
    var cfg = Config.load()
    while true {
        print("\nmouse — config\n")
        for (i, key) in ["middle", "back", "forward"].enumerated() {
            print(row("\(i + 1)", controls.first { $0.key == key }!.label, describe(cfg.get(key))))
        }
        print(row("4", "Gesture button", describe(cfg.get("gesture")) + (cfg.gestures("gesture") ? " + gestures" : "")))
        print(row("5", "Mode shift button", describe(cfg.get("modeshift"))))
        print(row("6", "Thumb wheel", describeWheel(cfg)))
        print("\n  s) Save and apply    q) Quit without saving")
        guard let s = prompt("> ") else { return }
        switch s {
        case "1", "2", "3":
            let c = controls.first { $0.key == ["middle", "back", "forward"][Int(s)! - 1] }!
            cfg.map[c.key] = pickAction(c.label, cfg.get(c.key))
        case "4": gestureMenu(&cfg)
        case "5": cfg.map["modeshift"] = pickAction("Mode shift button", cfg.get("modeshift"))
        case "6": wheelMenu(&cfg)
        case "s":
            do { try cfg.save() } catch { note("Could not save: \(error)"); return }
            print("Saved to ~/.config/mouse/config")
            if let pid = runningPid() {
                kill(pid, SIGHUP)
                print("Applied.")
            } else {
                print("The service isn't running: use `mouse install` (start at login) or `mouse run`.")
            }
            return
        case "q": return
        default: print("  Invalid option.")
        }
    }
}

/// PID of the active `mouse run`, if any (the daemon holds the lock while it runs).
func runningPid() -> pid_t? {
    let fd = open(lockPath, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    if flock(fd, LOCK_SH | LOCK_NB) == 0 { return nil }  // nobody holds the lock
    var buf = [CChar](repeating: 0, count: 16)
    _ = read(fd, &buf, 15)
    return pid_t(String(cString: buf))
}

// MARK: - Start at login (launchd)

@discardableResult
func run(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

func optionsPlusRunning() -> Bool { run("/usr/bin/pgrep", ["-q", "logioptionsplus_agent"]) == 0 }

/// `mouse install listen` sets up the other Mac (no mouse attached, only receives actions).
func install(listen: Bool) {
    if listen {
        config = Config.load()
        config.secondary = true
        try? config.save()
    }
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return }
    guard registerLoginItem() else {
        return print("Not started at login yet: turn on Bazuca Mouse in System Settings > General > Login Items.")
    }
    if listen {
        return print("""
            Installed: mouse listens for actions from the other Mac, now and at every login.
            The first time, macOS asks for Accessibility permission for \(exe) (do the actions).
            Log: ~/Library/Logs/mouse.log
            """)
    }
    print("""
        Installed: the service starts now and at every login.
        The first time, macOS asks for two permissions for \(exe):
          • Input Monitoring (read the mouse buttons)
          • Accessibility (send shortcuts)
        Log: ~/Library/Logs/mouse.log
        """)
}

/// Starts the app at every login, and now. False when it doesn't (yet): macOS refused, or the user has it switched
/// off in Login Items (then that page is opened).
func registerLoginItem() -> Bool {
    // Resolve the symlink so launchd and the permissions point at the real binary.
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return false }
    if #available(macOS 13, *), signedWithTeam() {
        // Registered from inside the app, Login Items shows it with the app's name and icon.
        // Unregister first so a rebuilt app is the one that runs.
        legacyUninstall()
        let service = SMAppService.agent(plistName: "\(agentLabel).plist")
        try? service.unregister()
        // Refused while the user has it switched off in Login Items: then it must be switched on there.
        do { try service.register() } catch { note("Could not register \(label): \(error)") }
        if service.status != .enabled { SMAppService.openSystemSettingsLoginItems() }
        return service.status == .enabled
    }
    return legacyInstall(exe)
}

/// Started by launchd (the login item), not opened from Finder, Spotlight or a terminal.
let isLoginItem = [label, agentLabel].contains(ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] ?? "")

/// One copy at a time. A copy started by launchd waits for the other to quit (it is handing over, or the user
/// opened the app by hand before turning on its login item) instead of quitting and being restarted every 10 s;
/// others wait a moment, for a handover.
func takeLock() {
    try? FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true)
    let lock = open(lockPath, O_CREAT | O_RDWR, 0o644)
    var locked = false
    for _ in 0..<50 where lock >= 0 {
        if flock(lock, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
        usleep(100_000)
    }
    if !locked && lock >= 0 && isLoginItem { locked = flock(lock, LOCK_EX) == 0 }
    guard locked else { note("mouse is already running in another process."); exit(1) }
    ftruncate(lock, 0)
    _ = "\(getpid())".withCString { write(lock, $0, strlen($0)) }
}

/// The first time the app is opened from Finder (a downloaded copy), it also starts at every login: the login
/// item's copy takes over and shows the settings.
func startAtLoginOnFirstOpen() {
    let flag = configDir + "/opened"
    guard openedByUser, !isLoginItem, !FileManager.default.fileExists(atPath: flag) else { return }
    FileManager.default.createFile(atPath: flag, contents: nil)
    guard registerLoginItem() else { return }  // waiting for approval: keep running here meanwhile
    FileManager.default.createFile(atPath: openSettingsPath, contents: nil)
    exit(0)
}

func legacyInstall(_ exe: String) -> Bool {
    let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key><array><string>\(exe)</string><string>run</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><true/>
            <key>StandardErrorPath</key><string>\(logPath)</string>
        </dict>
        </plist>

        """
    do { try plist.write(toFile: plistPath, atomically: true, encoding: .utf8) } catch {
        note("Could not write \(plistPath): \(error)"); return false
    }
    run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
    sleep(2)  // bootstrap right after bootout fails with error 5
    guard run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plistPath]) == 0 else {
        note("launchctl failed to load \(plistPath)."); return false
    }
    return true
}

func legacyUninstall() {
    guard FileManager.default.fileExists(atPath: plistPath) else { return }
    run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
    try? FileManager.default.removeItem(atPath: plistPath)
}

/// SMAppService pins the login item to the app's signature: an ad-hoc signed build (no team) is refused after every
/// rebuild or update (OS_REASON_CODESIGNING), so those builds use a LaunchAgent in ~/Library/LaunchAgents instead.
func signedWithTeam() -> Bool {
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
    else { return false }
    return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] != nil
}

func uninstall() {
    if #available(macOS 13, *) {
        try? SMAppService.agent(plistName: "\(agentLabel).plist").unregister()
    }
    legacyUninstall()
    if helperInstalled && !setHelper(false) { print("The helper is still installed (no administrator password).") }
    print("Removed start at login. The mouse is back to its normal behaviour.")
}

func help() {
    print("""
        mouse — configure a Logitech MX mouse (Bluetooth) without Logi Options+

        Commands:
          mouse config       choose the action for each button and the thumb wheel
          mouse install      start automatically at login (launchd)
          mouse install listen   the same, as the secondary Mac (Universal Control): it does
                                 the button actions while the cursor is on it
          mouse uninstall    remove start at login
          mouse run [-v]     run in the foreground, in the role set in the config (-v prints events)
          mouse listen [-v]  run the secondary side in the foreground
          mouse info         show the mouse and the buttons it exposes
          mouse help         show this list

        Opening Bazuca Mouse shows the settings (also: click the mouse in the menu bar).
        Config: ~/.config/mouse/config
        Universal Control: add `remote = <other Mac>.local` to the config and put the same
        32-byte key (base64) in ~/.config/mouse/remote-key on both Macs.
        """)
}

// MARK: - main

setvbuf(stdout, nil, _IOLBF, 0)
var args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn") }
// Opened from Finder, Spotlight or Launchpad while not running (no arguments, no terminal): run and show the settings.
if args.isEmpty && isatty(STDIN_FILENO) == 0 {
    args = ["run"]
    openedByUser = true
}

switch args.first {
case "run":
    verbose = args.contains("-v")
    if Config.load().secondary { runListener() } else { runDaemon() }
case "config": runConfig()
case "info": runInfo()
case "listen":
    verbose = args.contains("-v")
    runListener()
case "helper": runHelper()
case "install": install(listen: args.dropFirst().first == "listen")
case "uninstall": uninstall()
case nil, "help", "-h", "--help": help()
default:
    note("Unknown command: \(args[0])\n")
    help()
    exit(1)
}
