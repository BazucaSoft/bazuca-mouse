import AppKit

enum Action {
    case key(CGKeyCode, CGEventFlags)
    case media(Int32, fine: Bool)  // NX_KEYTYPE_*; fine = with ⌥⇧ (quarter steps for volume and brightness)
    case open(String)  // an app, by path
    case sleep
    case dictation  // Edit › Start Dictation… (or Stop) in the front app
    case nothing
}

/// `group` is the heading the action is listed under ("" = at the top, without a heading).
struct Preset { let id: String; let label: String; let group: String }

let presets = [
    Preset(id: "default", label: "Normal", group: ""),
    Preset(id: "none", label: "Nothing (disable)", group: ""),
    Preset(id: "desktop-left", label: "Desktop left", group: "Desktops & Windows"),
    Preset(id: "desktop-right", label: "Desktop right", group: "Desktops & Windows"),
    Preset(id: "mission-control", label: "Mission Control", group: "Desktops & Windows"),
    Preset(id: "app-expose", label: "App Exposé", group: "Desktops & Windows"),
    Preset(id: "show-desktop", label: "Show desktop", group: "Desktops & Windows"),
    Preset(id: "apps", label: "Apps (Launchpad)", group: "Desktops & Windows"),
    Preset(id: "play-pause", label: "Play/pause", group: "Media"),
    Preset(id: "next", label: "Next track", group: "Media"),
    Preset(id: "previous", label: "Previous track", group: "Media"),
    Preset(id: "volume-up", label: "Volume +", group: "Media"),
    Preset(id: "volume-down", label: "Volume −", group: "Media"),
    Preset(id: "volume-up-fine", label: "Volume + (fine)", group: "Media"),
    Preset(id: "volume-down-fine", label: "Volume − (fine)", group: "Media"),
    Preset(id: "mute", label: "Mute", group: "Media"),
    Preset(id: "brightness-up", label: "Brightness +", group: "System"),
    Preset(id: "brightness-down", label: "Brightness −", group: "System"),
    Preset(id: "brightness-up-fine", label: "Brightness + (fine)", group: "System"),
    Preset(id: "brightness-down-fine", label: "Brightness − (fine)", group: "System"),
    Preset(id: "spotlight", label: "Spotlight", group: "System"),
    Preset(id: "screenshot", label: "Screenshot", group: "System"),
    Preset(id: "lock-screen", label: "Lock screen", group: "System"),
    Preset(id: "dictation", label: "Dictation", group: "System"),
    Preset(id: "sleep", label: "Sleep", group: "System"),
    Preset(id: "copy", label: "Copy", group: "Editing & Browsing"),
    Preset(id: "paste", label: "Paste", group: "Editing & Browsing"),
    Preset(id: "browser-back", label: "Back", group: "Editing & Browsing"),
    Preset(id: "browser-forward", label: "Forward", group: "Editing & Browsing"),
]

func describe(_ id: String) -> String {
    if id.hasPrefix("keys:") { return "Shortcut " + prettyKeys(String(id.dropFirst(5))) }
    if id.hasPrefix("open:") { return "Open " + FileManager.default.displayName(atPath: String(id.dropFirst(5))).replacingOccurrences(of: ".app", with: "") }
    if id == "gestures" { return "Gestures" }
    if id == "wheels" { return "More actions" }
    return presets.first { $0.id == id }?.label ?? "Unknown (\(id))"
}

/// Apps (macOS 26+) took the place of Launchpad.
private let appsPath = ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"]
    .first { FileManager.default.fileExists(atPath: $0) }

func resolve(_ id: String) -> Action? {
    switch id {
    case "default": return nil
    case "none": return .nothing
    case "desktop-left": return keyAction("ctrl+left")
    case "desktop-right": return keyAction("ctrl+right")
    case "mission-control": return keyAction("ctrl+up")
    case "app-expose": return keyAction("ctrl+down")
    case "show-desktop": return keyAction("f11")
    case "apps": return appsPath.map { .open($0) }
    case "brightness-up": return .media(2, fine: false)
    case "brightness-down": return .media(3, fine: false)
    case "brightness-up-fine": return .media(2, fine: true)
    case "brightness-down-fine": return .media(3, fine: true)
    case "volume-up": return .media(0, fine: false)
    case "volume-down": return .media(1, fine: false)
    case "volume-up-fine": return .media(0, fine: true)
    case "volume-down-fine": return .media(1, fine: true)
    case "mute": return .media(7, fine: false)
    case "play-pause": return .media(16, fine: false)
    case "next": return .media(17, fine: false)
    case "previous": return .media(18, fine: false)
    case "spotlight": return keyAction("cmd+space")
    case "screenshot": return keyAction("cmd+shift+5")
    case "lock-screen": return keyAction("ctrl+cmd+q")
    case "sleep": return .sleep
    case "dictation": return .dictation
    case "copy": return keyAction("cmd+c")
    case "paste": return keyAction("cmd+v")
    case "browser-back": return keyAction("cmd+[")
    case "browser-forward": return keyAction("cmd+]")
    default:
        if id.hasPrefix("keys:") { return keyAction(String(id.dropFirst(5))) }
        if id.hasPrefix("open:") { return .open(String(id.dropFirst(5))) }
        return nil
    }
}

func keyAction(_ spec: String) -> Action? { parseKeys(spec).map { .key($0.0, $0.1) } }

// Physical key codes (ANSI positions; letters match the Portuguese layout too).
let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
    "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
    "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
    "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39,
    "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48,
    "space": 49, "`": 50, "delete": 51, "backspace": 51, "esc": 53, "escape": 53,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
    "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    "home": 115, "pageup": 116, "fwddelete": 117, "end": 119, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

// Keys that always carry the fn flag when sent by a real keyboard.
let fnKeys: Set<CGKeyCode> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107,
                              113, 106, 64, 79, 80, 90, 115, 116, 117, 119, 121]

func parseKeys(_ spec: String) -> (CGKeyCode, CGEventFlags)? {
    var flags: CGEventFlags = []
    var code: CGKeyCode?
    for part in spec.lowercased().split(separator: "+").map(String.init) {
        switch part {
        case "cmd", "command": flags.insert(.maskCommand)
        case "ctrl", "control": flags.insert(.maskControl)
        case "opt", "option", "alt": flags.insert(.maskAlternate)
        case "shift": flags.insert(.maskShift)
        case "fn": flags.insert(.maskSecondaryFn)
        default:
            guard code == nil, let c = keyCodes[part] else { return nil }
            code = c
        }
    }
    guard let c = code else { return nil }
    if (123...126).contains(c) { flags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
    else if fnKeys.contains(c) { flags.insert(.maskSecondaryFn) }
    return (c, flags)
}

let eventSource = CGEventSource(stateID: .hidSystemState)

func perform(_ a: Action) {
    if let left = desktopSwitchLeft(a) { switchDesktop(a, left: left) } else { send(a) }
}

private func send(_ a: Action) {
    switch a {
    case .nothing:
        break
    case .sleep:
        run("/usr/bin/pmset", ["sleepnow"])
    case .dictation:
        // A simulated fn (🌐) is ignored for dictation, and there is no dictation key to send, so it picks the
        // menu item macOS adds to apps. Not inside the report callback: it talks to the other app.
        DispatchQueue.main.async {
            if !pressDictationMenuItem() {
                note("Dictation: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "the front app") has no Start Dictation menu item.")
            }
        }
    case let .open(path):
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
    case let .key(code, flags):
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    case let .media(k, fine):
        // Special keys (brightness, volume…) are "system defined" events; Bazuca Bright picks them up. With ⌥⇧
        // held, macOS and Bazuca Bright both move a quarter step.
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            var flags = NSEvent.ModifierFlags(rawValue: UInt(state << 8))
            if fine { flags.formUnion([.option, .shift]) }
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                               data1: Int(k) << 16 | state << 8, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - Desktop switches

/// Moves `n` desktops (negative = left) the way Desktop left / right do.
func switchDesktops(_ n: Int) {
    for _ in 0..<abs(n) { perform(keyAction(n > 0 ? "ctrl+right" : "ctrl+left")!) }
}

// Desktop left / right: macOS takes ~0.85 s per switch (from the key to its desktop-change notification), though the
// slide looks finished earlier. A switch the same way during that time is chained, so it goes out at once. One the
// other way is ignored or turns the slide round (measured: pressed 81 ms after the desktop looked settled, it was
// lost), so it waits for the current switch to end and then goes out at once.
// While Secure Input is on (a password field), macOS sometimes loses even a chained one. So the desktop it should
// end on is kept and, once the desktops have settled, a lost switch is sent again — only for switches made under
// Secure Input.
private var target: (display: String, index: Int, secure: Bool)?
private var lastSwitch = Date.distantPast
private var checkID = 0
private var corrections = 0
private var spaceObserver: NSObjectProtocol?
/// The switch macOS is carrying out: until its notification, or a second at most (one that ends where it began,
/// or goes nowhere, sends none).
private var moving: (left: Bool, until: Date)?
private var holding = false  // a switch the other way waits for it

/// ctrl+← / ctrl+→ (Desktop left/right, or the same as a custom shortcut): true for left.
private func desktopSwitchLeft(_ a: Action) -> Bool? {
    guard case let .key(code, flags) = a, code == 123 || code == 124, flags.contains(.maskControl),
          flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskShift]) else { return nil }
    return code == 123
}

private func switchDesktop(_ a: Action, left: Bool) {
    if verbose { logDesktops(left ? "send ⌃←" : "send ⌃→") }
    if let d = activeDesktops() {
        let from = target?.display == d.display ? target!.index : d.current
        target = (d.display, max(0, min(d.ids.count - 1, from + (left ? -1 : 1))),
                  (target?.secure ?? false) || secureInputApp() != nil)
    }
    if spaceObserver == nil {
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in landed() }
    }
    lastSwitch = Date()
    corrections = 0
    if let m = moving, Date() < m.until, m.left != left {
        if !holding {
            holding = true
            DispatchQueue.main.asyncAfter(deadline: .now() + m.until.timeIntervalSinceNow) { if holding { landed() } }
        }
        return
    }
    sendSwitch(a, left: left)
    checkSoon()
}

private func sendSwitch(_ a: Action, left: Bool) {
    moving = (left, Date() + 1)
    send(a)
}

/// macOS finished a switch: a waiting one goes out now, as the steps still missing to the target.
private func landed() {
    moving = nil
    guard holding else { return checkSoon() }
    holding = false
    guard let t = target, let d = desktops().first(where: { $0.display == t.display }) else { return }
    let off = t.index - d.current
    if verbose { note("switch held until the last one ended: \(off) now") }
    for _ in 0..<abs(off) { sendSwitch(keyAction(off > 0 ? "ctrl+right" : "ctrl+left")!, left: off < 0) }
    lastSwitch = Date()
    checkSoon()
}

/// Detailed log: where each display is, and every desktop change.
private var desktopLogObserver: NSObjectProtocol?
private func logDesktops(_ what: String) {
    note(what + " · desktops " + desktops().map { "\($0.current + 1)/\($0.ids.count)" }.joined(separator: ", ")
         + " · front app " + (NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")
         + (secureInputApp() != nil ? " · Secure Input" : ""))
    guard desktopLogObserver == nil else { return }
    desktopLogObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
        if verbose { logDesktops("desktop changed") }
    }
}

/// Checks once the animations are over: 1.1 s after the last switch (chained ones end about 0.85 s after it),
/// and not before a moment after a desktop change.
private func checkSoon() {
    guard target != nil else { return }
    checkID += 1
    let id = checkID
    let wait = max(0.15, 1.1 - Date().timeIntervalSince(lastSwitch))
    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { checkDesktop(id) }
}

private func checkDesktop(_ id: Int) {
    guard id == checkID, let t = target else { return }
    guard t.secure, corrections < 3, let d = desktops().first(where: { $0.display == t.display }), d.current != t.index else {
        target = nil
        return
    }
    let off = t.index - d.current
    if verbose || running { note("Desktop switch lost under Secure Input: sending it again.") }
    corrections += 1
    lastSwitch = Date()
    for _ in 0..<abs(off) { sendSwitch(keyAction(off > 0 ? "ctrl+right" : "ctrl+left")!, left: off < 0) }
    checkSoon()
}

/// A display's desktops in order and which one is showing, from CoreGraphics calls that are private but only read
/// (looked up at run time, like systemShortcuts).
struct Desktops { let display: String; let ids: [Int]; let current: Int }

private typealias CGSConnection = @convention(c) () -> Int32
private typealias CGSDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
private let cgs = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT

func cgsConnection() -> Int32? { dlsym(cgs, "CGSMainConnectionID").map { unsafeBitCast($0, to: CGSConnection.self)() } }

func desktops() -> [Desktops] {
    guard let c = cgsConnection(), let f = dlsym(cgs, "CGSCopyManagedDisplaySpaces"),
          let list = unsafeBitCast(f, to: CGSDisplaySpaces.self)(c)?.takeRetainedValue() as? [[String: Any]] else { return [] }
    return list.compactMap { d in
        let ids = (d["Spaces"] as? [[String: Any]] ?? []).compactMap { $0["ManagedSpaceID"] as? Int }
        guard let name = d["Display Identifier"] as? String,
              let cur = (d["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int,
              let i = ids.firstIndex(of: cur) else { return nil }
        return Desktops(display: name, ids: ids, current: i)
    }
}

/// The desktops of the display under the pointer (the one ⌃← / ⌃→ act on).
private func activeDesktops() -> Desktops? {
    let all = desktops()
    guard all.count > 1 else { return all.first }
    let at = NSEvent.mouseLocation
    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(at, $0.frame, false) }),
          let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
          let uuid = CGDisplayCreateUUIDFromDisplayID(n)?.takeRetainedValue(),
          let s = CFUUIDCreateString(nil, uuid) as String? else { return all.first }
    return all.first { $0.display.caseInsensitiveCompare(s) == .orderedSame } ?? all.first
}

var bindings: [String: Action] = [:]

func fire(_ key: String) {
    guard let a = bindings[key] else { return }
    if case .nothing = a { return }
    if verbose { note("action \(key) = \(config.get(key))") }
    if let remote { remote.forward(config.get(key), a) } else { perform(a) }
}

/// Presses "Start Dictation…" (or "Stop Dictation") in the front app's menus, through Accessibility.
func pressDictationMenuItem() -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication else { return false }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 0.5)
    func attribute(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    func children(_ e: AXUIElement) -> [AXUIElement] { attribute(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    func title(_ e: AXUIElement) -> String { attribute(e, kAXTitleAttribute) as? String ?? "" }
    guard let bar = attribute(ax, kAXMenuBarAttribute) else { return false }
    // Menu bar → its menus (Edit first, where macOS puts it) → menu → items.
    let menus = children(bar as! AXUIElement).sorted { title($0) == "Edit" && title($1) != "Edit" }
    for m in menus {
        for menu in children(m) {
            for item in children(menu) where title(item).hasPrefix("Start Dictation") || title(item).hasPrefix("Stop Dictation") {
                let r = AXUIElementPerformAction(item, kAXPressAction as CFString)
                if r != .success { note("Dictation: \(app.localizedName ?? "the app") refused \"\(title(item))\" (\(r.rawValue)).") }
                return true
            }
        }
    }
    return false
}
