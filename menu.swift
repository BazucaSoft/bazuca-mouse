import AppKit

var menuBar: MenuBar?

let controlNames: [(key: String, name: String)] = [
    ("middle", "Middle button"),
    ("back", "Thumb back button"),
    ("forward", "Thumb forward button"),
    ("modeshift", "Mode shift button"),
    ("gesture", "Gesture button"),
    ("haptic", "Haptic sense panel"),
    ("wheel-up", "Thumb wheel up"),
    ("wheel-down", "Thumb wheel down"),
]

let directionNames = ["up": "Drag ↑", "down": "Drag ↓", "left": "Drag ←", "right": "Drag →",
                      "double": "Double click", "hold": "Hold",
                      "scroll-up": "Hold + scroll wheel ↑", "scroll-down": "Hold + scroll wheel ↓",
                      "thumb-up": "Hold + thumb wheel ↑", "thumb-down": "Hold + thumb wheel ↓"]

/// "Middle button", "Middle button, drag ↑", "Middle button, scroll wheel ↑"…
func controlName(_ key: String) -> String {
    if let n = controlNames.first(where: { $0.key == key })?.name { return n }
    guard let dash = key.firstIndex(of: "-"), let d = directionNames[String(key[key.index(after: dash)...])],
          let n = controlNames.first(where: { $0.key == String(key[..<dash]) })?.name else { return key }
    return n + ", " + d.lowercased()
}

var openedByUser = false  // started by opening Bazuca Mouse, not by launchd
let openSettingsPath = configDir + "/open-settings"  // left by a role change: show the settings after the restart

/// Opening Bazuca Mouse while it runs (Finder, Spotlight, Launchpad) shows the settings.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        SettingsWindow.show()
        return false
    }
}

private let appDelegate = AppDelegate()

/// The app side, the same in both roles: menu bar icon and settings window. Runs until the process exits.
func runApp() -> Never {
    let app = NSApplication.shared
    app.delegate = appDelegate
    if config.menuIcon { menuBar = MenuBar() }
    if openedByUser || FileManager.default.fileExists(atPath: openSettingsPath) {
        try? FileManager.default.removeItem(atPath: openSettingsPath)
        DispatchQueue.main.async { SettingsWindow.show() }
    }
    app.run()
    exit(0)
}

/// Mouse in the menu bar: a click opens the settings window.
final class MenuBar: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    override init() {
        super.init()
        guard let b = item.button else { return }
        b.image = mouseIcon()
        b.target = self
        b.action = #selector(clicked)
        b.setAccessibilityLabel("Bazuca Mouse settings")
    }

    @objc private func clicked() { SettingsWindow.show() }

    func remove() { NSStatusBar.system.removeStatusItem(item) }

    /// Where the icon is on screen, to open the settings right below it the first time.
    var iconFrame: NSRect? { item.button?.window?.frame }
}

/// Mouse seen from above as an 18 × 18 pt template image: body, scroll wheel on the button split, button line.
private func mouseIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.set()
        let top: CGFloat = 17.1, split: CGFloat = 10.3, wheel = NSRect(x: 7.7, y: 11.8, width: 2.6, height: 3.6)
        let p = NSBezierPath(roundedRect: NSRect(x: 4, y: 0.9, width: 10, height: 16.2), xRadius: 5, yRadius: 5)
        p.move(to: NSPoint(x: 9, y: top))
        p.line(to: NSPoint(x: 9, y: wheel.maxY))
        p.appendOval(in: wheel)
        p.move(to: NSPoint(x: 9, y: wheel.minY))
        p.line(to: NSPoint(x: 9, y: split))
        p.move(to: NSPoint(x: 4, y: split))
        p.line(to: NSPoint(x: 14, y: split))
        p.lineWidth = 1.1
        p.stroke()
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Bazuca Mouse"
    return img
}

// MARK: - Recording a shortcut

/// Shows a small panel and takes the next key combination. The event tap exists only while the panel is up,
/// sits at the HID level and swallows the keys, so shortcuts macOS uses itself (⇧⌘4, ⌃⌘Q…) are recorded
/// instead of taking effect; system shortcuts are also switched off for those few seconds.
final class ShortcutRecorder {
    private static var current: ShortcutRecorder?

    private let done: (String) -> Void
    private let panel: NSPanel
    private let title = NSTextField(labelWithString: "Press the shortcut")
    private let detail = NSTextField(labelWithString: "")
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var swallowed: Set<Int64> = []
    private var finished = false

    static func start(for name: String, done: @escaping (String) -> Void) {
        current?.finish()
        let r = ShortcutRecorder(name, done)
        current = r
        r.begin()
    }

    private init(_ name: String, _ done: @escaping (String) -> Void) {
        self.done = done
        let size = NSSize(width: 300, height: 72)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        for (f, y, font) in [(title, 38.0, NSFont.systemFont(ofSize: 15, weight: .semibold)),
                             (detail, 14.0, NSFont.systemFont(ofSize: 12))] {
            f.font = font
            f.alignment = .center
            f.frame = NSRect(x: 12, y: y, width: size.width - 24, height: 20)
            content.addSubview(f)
        }
        detail.textColor = .secondaryLabelColor
        detail.stringValue = "for \(name) · esc cancels"
        panel.contentView = glassView(content, radius: 20)
    }

    private func begin() {
        let mouseAt = NSEvent.mouseLocation
        if let s = NSScreen.screens.first(where: { NSMouseInRect(mouseAt, $0.frame, false) }) ?? NSScreen.main {
            let f = s.visibleFrame, size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.minY + f.height * 0.6))
        }
        panel.orderFrontRegardless()

        // An active tap without Accessibility makes macOS drop input events: never create one without it.
        guard CGPreflightPostEventAccess() && AXIsProcessTrusted() else {
            title.stringValue = "Needs Accessibility permission"
            detail.stringValue = "System Settings → Privacy & Security → Accessibility"
            return close(after: 3)
        }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { _, type, e, _ in
                                            ShortcutRecorder.current?.handle(type, e) == true ? nil : Unmanaged.passUnretained(e)
                                        }, userInfo: nil) else {
            title.stringValue = "Could not read the keyboard"
            detail.stringValue = ""
            return close(after: 2)
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        systemShortcuts(enabled: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.finish() }
    }

    /// True = swallow the event.
    private func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let code = e.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp { return swallowed.remove(code) != nil }
        guard type == .keyDown else { return false }
        swallowed.insert(code)
        guard !finished, e.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return true }
        let f = e.flags
        let mods = [(CGEventFlags.maskControl, "ctrl"), (.maskAlternate, "opt"), (.maskShift, "shift"), (.maskCommand, "cmd")]
            .filter { f.contains($0.0) }.map { $0.1 }
        if code == 53 && mods.isEmpty { finish(); return true }
        guard let name = keyNames[CGKeyCode(code)] else {
            detail.stringValue = "That key can't be used, try another"
            return true
        }
        let spec = (mods + [name]).joined(separator: "+")
        finished = true
        title.stringValue = prettyKeys(spec)
        detail.stringValue = "Saved"
        DispatchQueue.main.async { [done] in done(spec) }  // not inside the tap callback (saving talks to the mouse)
        // A moment to read it; the key's release is swallowed meanwhile.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.finish() }
        return true
    }

    private func close(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.finish() }
    }

    private func finish() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
            systemShortcuts(enabled: true)
        }
        tap = nil
        source = nil
        panel.orderOut(nil)
        if ShortcutRecorder.current === self { ShortcutRecorder.current = nil }
    }
}

/// Key code → name used in the config (the first spelling in keyCodes for each code).
private let keyNames: [CGKeyCode: String] = {
    var d: [CGKeyCode: String] = [:]
    for (name, code) in keyCodes where !["enter", "backspace", "escape"].contains(name) { d[code] = name }
    return d
}()

/// Turns system shortcuts (screenshots, Spotlight, lock screen…) off or back on, through the call System Settings
/// uses while recording a shortcut. Private API, looked up at run time: if it's missing, the HID tap alone is used.
private func systemShortcuts(enabled: Bool) {
    typealias Conn = @convention(c) () -> Int32
    typealias SetMode = @convention(c) (Int32, Int32) -> Int32
    let all = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
    guard let c = dlsym(all, "CGSMainConnectionID"), let s = dlsym(all, "CGSSetGlobalHotKeyOperatingMode") else { return }
    _ = unsafeBitCast(s, to: SetMode.self)(unsafeBitCast(c, to: Conn.self)(), enabled ? 0 : 1)
}

/// "cmd+shift+4" → "⇧⌘4", in the order macOS shows modifiers.
func prettyKeys(_ spec: String) -> String {
    let parts = spec.lowercased().split(separator: "+").map(String.init)
    let mods: [([String], String)] = [(["fn"], "fn "), (["ctrl", "control"], "⌃"), (["opt", "option", "alt"], "⌥"),
                                      (["shift"], "⇧"), (["cmd", "command"], "⌘")]
    var s = mods.filter { m in parts.contains { m.0.contains($0) } }.map { $0.1 }.joined()
    let symbols = ["left": "←", "right": "→", "up": "↑", "down": "↓", "return": "↩", "enter": "↩", "tab": "⇥",
                   "space": "Space", "delete": "⌫", "backspace": "⌫", "fwddelete": "⌦", "esc": "⎋", "escape": "⎋",
                   "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟"]
    if let k = parts.last(where: { p in !mods.contains { $0.0.contains(p) } }) { s += symbols[k] ?? k.uppercased() }
    return s
}

/// Liquid Glass on macOS 26 (same as bright's HUD); a blurred HUD background with the same shape on older systems.
private func glassView(_ content: NSView, radius: CGFloat) -> NSView {
    if #available(macOS 26.0, *) {
        let glass = NSGlassEffectView(frame: content.frame)
        glass.cornerRadius = radius
        glass.contentView = content
        return glass
    }
    let blur = NSVisualEffectView(frame: content.frame)
    blur.material = .hudWindow
    blur.blendingMode = .behindWindow
    blur.state = .active
    blur.wantsLayer = true
    blur.layer?.cornerRadius = radius
    blur.layer?.masksToBounds = true
    content.autoresizingMask = [.width, .height]
    blur.addSubview(content)
    return blur
}
