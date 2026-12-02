import AppKit
import UniformTypeIdentifiers

/// The controls this mouse really has, as it reports them: buttons it lets us divert, and the thumb wheel if it has one.
func availableKeys(_ m: Mouse) -> [String] {
    var keys: Set<String> = []
    for c in controls where (m.cids[c.cid] ?? 0) & 0x20 != 0 { keys.insert(c.key) }
    if m.idx[featThumbwheel] != nil { keys.formUnion(["wheel-up", "wheel-down"]) }
    return controlNames.map(\.key).filter(keys.contains)
}

/// Saves the change and applies it right away.
func setAction(_ key: String, _ action: String) {
    config.map[key] = action
    saveConfig()
    note("\(key) = \(action)")
    SettingsWindow.shared?.changed(key)
}

/// A control's list of actions; it knows what it offers, so it can be filled again after a change.
private final class ActionPopUp: NSPopUpButton {
    var key = "", row = false, offerGestures = false, offerWheels = false
}

func saveConfig() {
    do { try config.save() } catch { note("Could not save: \(error)") }
    bindings = config.bindings()
    setUpRemote()
    mouse?.apply()
}

/// A drawing of the connected mouse with a label per control (a button in Gestures or Hold + wheels mode opens a
/// panel with its click and drags / wheels), then the Universal Control switch. The mouse keeps working normally
/// while it is open. The window exists only while open; closing it frees it.
final class SettingsWindow: NSObject, NSWindowDelegate, NSPopoverDelegate {
    private(set) static var shared: SettingsWindow?
    private static let positionKey = "SettingsTopLeft"
    private static let width: CGFloat = 730
    private static let inset: CGFloat = 56  // the lists of the drawing's left column start here, like everything else

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
    private var popups: [String: NSPopUpButton] = [:]  // key being set → its list, to open it when the control is used
    private var map: MouseMapView?
    private var panel: (key: String, popover: NSPopover)?  // a Gestures / Hold + wheels button's actions
    private weak var holdLabel: NSTextField?  // the open panel's Hold row, greyed out with Hold + wheel actions
    private var openPanelAfterReload: String?  // a button just put in Gestures / Hold + wheels mode

    /// Opens in front of every other window (afterwards it layers like any window).
    /// Open on another desktop: goes there the way the desktop actions do (⌃← / ⌃→, with macOS's animation).
    /// Activating the app doesn't switch desktops for a menu bar app like this one.
    static func show() {
        let s = shared ?? SettingsWindow()
        shared = s
        DispatchQueue.main.async { mouse?.readBattery() }  // fresh when looked at
        guard s.window.isVisible, !s.window.isOnActiveSpace, let n = desktopsAway(s.window), n != 0 else {
            return s.bringForward()
        }
        switchDesktops(n)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { s.bringForward() }
    }

    private func bringForward() {
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let w = self?.window, w.isVisible, !w.isOnActiveSpace { note("The settings stayed on another desktop.") }
        }
    }

    private override init() {
        super.init()
        window.titlebarAppearsTransparent = true  // same colour as the rest of the window
        window.isReleasedWhenClosed = false
        window.delegate = self
        reload()
        place()
        // On the secondary, a pairing started on the host is confirmed here.
        if config.secondary { confirmPairing = { [weak self] in self?.askPairing($0, $1, $2) ?? {} } }
    }

    /// The host's user picked this Mac: same code on both screens → Pair.
    private func askPairing(_ host: String, _ code: String, _ answer: @escaping (Bool) -> Void) -> () -> Void {
        SettingsWindow.show()
        let a = NSAlert()
        a.messageText = "Pair with “\(host)”?"
        a.informativeText = "Pair only if “\(host)” shows this same code. Then the mouse’s buttons also work on this Mac while Universal Control has the cursor here."
        // Big, like on the host: the whole point is comparing it.
        let c = NSTextField(labelWithString: code)
        c.font = .monospacedDigitSystemFont(ofSize: 30, weight: .semibold)
        c.sizeToFit()
        a.accessoryView = c
        a.addButton(withTitle: "Pair")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
        return { [weak self] in self?.window.endSheet(a.window, returnCode: .abort) }
    }

    /// Where it was left last time; the first time (or if that screen is gone), right below the menu bar icon.
    private func place() {
        if let s = UserDefaults.standard.string(forKey: Self.positionKey) {
            let p = NSPointFromString(s)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSPoint(x: p.x + 40, y: p.y - 20)) }) {
                return window.setFrameTopLeftPoint(p)
            }
        }
        guard let icon = menuBar?.iconFrame,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(icon) }) ?? NSScreen.main else { return window.center() }
        let vf = screen.visibleFrame, w = window.frame.width
        window.setFrameTopLeftPoint(NSPoint(x: min(max(icon.midX - w / 2, vf.minX + 8), vf.maxX - w - 8), y: vf.maxY - 6))
    }

    func reloadSoon() { DispatchQueue.main.async { [weak self] in self?.reload() } }

    /// Rebuilds the content: after a change, and when the mouse connects or disconnects.
    func reload() {
        let reopen = openPanelAfterReload ?? panel?.key
        openPanelAfterReload = nil
        panel?.popover.close()
        panel = nil
        map = nil
        popups = [:]
        let inner = Self.width - 2 * Self.inset
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        let titlebar = window.frame.height - window.contentLayoutRect.height
        stack.edgeInsets = NSEdgeInsets(top: titlebar + 14, left: Self.inset, bottom: 30, right: Self.inset)

        let m = config.secondary ? nil : mouse
        window.title = m.map { config.previewMX4 ? "MX Master 4 (preview)" : $0.name } ?? "Bazuca Mouse"
        showBattery()
        var keys: [String] = []
        if !config.secondary {
            if !Helper.connected && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                stack.addArrangedSubview(text("No permission to read the mouse: System Settings → Privacy & Security → Input Monitoring → turn on Bazuca Mouse.", .systemRed, inner))
            } else if let m {
                keys = m.discovered ? availableKeys(m) : []
                if config.previewMX4 && !keys.isEmpty && !keys.contains("haptic") {
                    keys = controlNames.map(\.key).filter { keys.contains($0) || $0 == "haptic" }
                }
                if !m.discovered { stack.addArrangedSubview(text("Connecting to \(m.name)…", .secondaryLabelColor, inner)) }
            } else {
                stack.addArrangedSubview(text("No mouse connected. Turn it on, or connect it over Bluetooth.", .secondaryLabelColor, inner))
            }
        }
        if !CGPreflightPostEventAccess() {
            stack.addArrangedSubview(text("No Accessibility permission, so the actions won't work: System Settings → Privacy & Security → Accessibility → turn on Bazuca Mouse.", .systemRed, inner))
        }

        if let m, !keys.isEmpty {
            let labels = keys.map { k -> (key: String, view: NSView) in
                let mode = mode(k)
                let caption: NSView
                if mode != nil {
                    let b = PillButton(controlName(k) + " ›", target: self, action: #selector(captionClicked(_:)))
                    b.identifier = NSUserInterfaceItemIdentifier(k)
                    caption = b
                } else {
                    let l = NSTextField(labelWithString: controlName(k))
                    l.font = .systemFont(ofSize: 11)
                    l.textColor = .secondaryLabelColor
                    caption = l
                }
                let box = NSStackView(views: [caption, popup(row: true, k, offerGestures: m.rawCapable(k),
                                                             offerWheels: Config.buttons.contains(k), mode: mode,
                                                             width: MouseMapView.labelWidth)])
                box.orientation = .vertical
                box.alignment = .leading
                box.spacing = 2
                return (k, box)
            }
            // The thumb wheel joins its two lists through a round button that reverses its scrolling, then a brace.
            var reverse: ReverseToggle?
            if keys.contains("wheel-up") && keys.contains("wheel-down") {
                let r = ReverseToggle(target: self, action: #selector(toggleThumbInvert(_:)))
                r.state = config.thumbInvert ? .on : .off
                reverse = r
            }
            let map = MouseMapView(MouseShape(config.previewMX4 ? .mx4 : MouseModel(name: m.name)), width: Self.width - 2 * Self.inset, labels: labels,
                                   bracketed: reverse.map { ($0, "wheel-up", "wheel-down") }) {
                [weak self] k in self?.controlClicked(k)
            }
            map.widthAnchor.constraint(equalToConstant: map.frame.width).isActive = true
            map.heightAnchor.constraint(equalToConstant: map.frame.height).isActive = true
            stack.addArrangedSubview(map)
            self.map = map
        }

        let other = NSButton(checkboxWithTitle: "Use with another Mac (Universal Control)", target: self, action: #selector(toggleOtherMac(_:)))
        other.state = config.usesOtherMac ? .on : .off
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(22, after: last) }
        stack.addArrangedSubview(other)
        // Always there, greyed out until the checkbox is on.
        let role = NSPopUpButton(frame: .zero, pullsDown: false)
        role.addItems(withTitles: ["Host (the mouse is connected to this Mac)", "Secondary (Universal Control)"])
        role.selectItem(at: config.secondary ? 1 : 0)
        role.target = self
        role.action = #selector(roleChanged(_:))
        role.isEnabled = config.usesOtherMac
        let roleLabel = NSTextField(labelWithString: "This Mac is")
        roleLabel.font = .systemFont(ofSize: 13)
        roleLabel.textColor = config.usesOtherMac ? .labelColor : .disabledControlTextColor
        let row = NSStackView(views: [roleLabel, role])
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        stack.setCustomSpacing(10, after: other)
        stack.addArrangedSubview(row)
        if config.usesOtherMac {
            if config.secondary {
                let t = text(listenKey == nil
                    ? "Not paired yet. On the Mac the mouse is connected to, tick “Use with another Mac” in Bazuca Mouse and choose “\(computerName())”. Keep this window open meanwhile."
                    : "Paired. To pair again, keep this window open and choose “\(computerName())” in Bazuca Mouse on the other Mac.",
                    .secondaryLabelColor, inner - 20)
                let box = NSStackView(views: [t])
                box.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
                stack.addArrangedSubview(box)
            } else {
                stack.addArrangedSubview(PairingView(width: inner))
            }
        }

        let icon = NSButton(checkboxWithTitle: "Show icon in menu bar", target: self, action: #selector(toggleMenuIcon(_:)))
        icon.state = config.menuIcon ? .on : .off
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(22, after: last) }
        stack.addArrangedSubview(icon)
        if !config.secondary || helperInstalled {  // on the secondary it's useless, but can still be removed
            let helper = NSButton(checkboxWithTitle: "Keep the buttons working in password fields",
                                  target: self, action: #selector(toggleHelper(_:)))
            helper.state = helperInstalled ? .on : .off
            let why = HelpLink("What is this?", help: """
                While a password field has the focus, macOS turns on Secure Input: to protect what you type, it cuts \
                ordinary apps off from keyboards, and to macOS this mouse counts as one. So without this, the actions \
                you chose here (switching desktops, shortcuts, gestures, thumb wheel actions…) do nothing while you \
                are in a password field: only clicking, scrolling and moving the pointer keep working.

                Secure Input doesn't block apps that run as root, so this installs a small helper that does: it \
                passes the mouse's own signals to Bazuca Mouse and never anything typed on a keyboard. Installing \
                it needs an administrator password once; untick it to remove it.
                """)
            let row = NSStackView(views: [helper, why])
            row.spacing = 8
            stack.setCustomSpacing(10, after: icon)
            stack.addArrangedSubview(row)
            if helperInstalled && Helper.refused {
                stack.addArrangedSubview(text("macOS doesn't let the helper read the mouse (it is from before an update): untick and tick it again.", .systemRed, inner))
            }
        }

        stack.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        window.contentView = stack
        fit()
        if let reopen { DispatchQueue.main.async { [weak self] in self?.showPanel(reopen) } }  // after a change in it
    }

    /// The window's height follows its content (which grows from the top down).
    func fit() {
        guard let content = window.contentView else { return }
        let top = window.frame.maxY
        window.setContentSize(NSSize(width: Self.width, height: content.fittingSize.height))
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }

    /// The mouse's battery under its name: "80%", "50–100%" (a mouse that only reports steps), "… · Charging".
    func showBattery() {
        guard #available(macOS 11.0, *) else { return }
        let b = config.secondary ? nil : mouse?.battery
        window.subtitle = b.map { b in
            (b.from.map { "\($0)–" } ?? "") + "\(b.level)%" + (b.charging ? " · Charging" : "")
        } ?? ""
    }

    /// "gestures" / "wheels" for a button in that mode.
    private func mode(_ k: String) -> String? {
        if mouse?.rawCapable(k) == true && config.gestures(k) { return "gestures" }
        return Config.buttons.contains(k) && config.wheels(k) ? "wheels" : nil
    }

    /// Clicked on the drawing: the control's list, or its panel when it has several actions.
    private func controlClicked(_ k: String) {
        if mode(k) != nil { showPanel(k) } else { popups[k]?.performClick(nil) }
    }

    @objc private func captionClicked(_ b: NSButton) { b.identifier.map { showPanel($0.rawValue) } }

    /// Next to the button on the drawing: its click and its drags (Gestures) or wheels (Hold + wheels).
    private func showPanel(_ k: String) {
        guard let map, let mode = mode(k), let zone = map.zone(k) else { return }
        if panel?.key == k && panel?.popover.isShown == true { return }
        panel?.popover.close()
        // Hold + wheels: only the wheels this mouse has.
        let subs = mode == "gestures" ? directions
            : extraClicks + holdWheels.filter { mouse?.idx[$0.hasPrefix("scroll") ? featScrollWheel : featThumbwheel] != nil }
        var rows: [[NSView]] = [[label("Click"), popup(row: false, k)]]
        for d in subs {
            let l = label(directionNames[d]!)
            if d == "hold" { holdLabel = l as? NSTextField }
            rows.append([l, popup(row: false, "\(k)-\(d)")])
        }
        updateHold(k)
        let content = panelContent(controlName(k) + " · " + describe(mode), rows)
        let vc = NSViewController()
        vc.view = content
        vc.preferredContentSize = content.frame.size
        let p = NSPopover()
        p.contentViewController = vc
        p.behavior = .transient
        p.delegate = self
        p.show(relativeTo: zone, of: map, preferredEdge: zone.midX < map.bounds.midX ? .minX : .maxX)
        panel = (k, p)
    }

    func popoverDidClose(_ n: Notification) {
        guard let p = n.object as? NSPopover, p === panel?.popover, let k = panel?.key else { return }
        panel = nil
        for key in popups.keys where key == k || key.hasPrefix(k + "-") { popups[key] = nil }
    }

    private func label(_ s: String, indent: Bool = false) -> NSView {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 13)
        guard indent else { return l }
        l.textColor = .secondaryLabelColor
        let box = NSStackView(views: [l])
        box.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)
        return box
    }

    private func text(_ s: String, _ color: NSColor, _ width: CGFloat) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 12)
        l.textColor = color
        l.preferredMaxLayoutWidth = width
        return l
    }

    /// `row`: the control's own row, which also switches Gestures / Hold + wheels mode on and off (`mode`: the one
    /// it is in); otherwise the click, a drag or a wheel.
    private func popup(row: Bool, _ key: String, offerGestures: Bool = false, offerWheels: Bool = false, mode: String? = nil,
                       width: CGFloat = 210) -> NSPopUpButton {
        let b = ActionPopUp(frame: .zero, pullsDown: false)
        b.target = self
        b.action = #selector(chosen(_:))
        (b.key, b.row, b.offerGestures, b.offerWheels) = (key, row, offerGestures, offerWheels)
        b.widthAnchor.constraint(equalToConstant: width).isActive = true
        fill(b)
        if !(row && mode != nil) { popups[key] = b }
        return b
    }

    /// (Re)builds a list's items and selects the current action (or, on a button's row, its mode).
    private func fill(_ b: ActionPopUp) {
        b.removeAllItems()
        guard let menu = b.menu else { return }
        let key = b.key, offerGestures = b.offerGestures, offerWheels = b.offerWheels
        let mode = b.row ? mode(key) : nil
        let current = config.get(key)
        var group = ""
        for p in presets {
            if p.group != group {
                group = p.group
                if #available(macOS 14.0, *) { menu.addItem(.sectionHeader(title: group)) } else {
                    menu.addItem(.separator())
                    menu.addItem(withTitle: group, action: nil, keyEquivalent: "").isEnabled = false
                }
            }
            menu.addItem(withTitle: p.label, action: nil, keyEquivalent: "").representedObject = p.id
        }
        if offerGestures || offerWheels { menu.addItem(.separator()) }
        if offerGestures { menu.addItem(withTitle: "Gestures", action: nil, keyEquivalent: "").representedObject = "gestures" }
        if offerWheels { menu.addItem(withTitle: "More actions", action: nil, keyEquivalent: "").representedObject = "wheels" }
        menu.addItem(.separator())
        if current.hasPrefix("open:") { menu.addItem(withTitle: describe(current), action: nil, keyEquivalent: "").representedObject = current }
        menu.addItem(withTitle: "Open App…", action: nil, keyEquivalent: "").representedObject = "open"
        if current.hasPrefix("keys:") { menu.addItem(withTitle: describe(current), action: nil, keyEquivalent: "").representedObject = current }
        menu.addItem(withTitle: "Keyboard Shortcut…", action: nil, keyEquivalent: "").representedObject = "record"
        b.select(menu.items.first { $0.representedObject as? String == mode ?? current })
    }

    /// An action was saved: update its list in place (a panel stays open); rebuild the window if it isn't shown.
    func changed(_ key: String) {
        if let b = popups[key] as? ActionPopUp { fill(b) } else { reloadSoon() }
        if let k = panel?.key, key.hasPrefix(k + "-") { updateHold(k) }
    }

    /// Hold is only there while the button has no Hold + wheel action.
    private func updateHold(_ k: String) {
        let off = config.holdWheelActions(k)
        popups[k + "-hold"]?.isEnabled = !off
        popups[k + "-hold"]?.toolTip = off ? "Not available while a Hold + wheel action is set" : nil
        holdLabel?.textColor = off ? .tertiaryLabelColor : .labelColor
    }

    @objc private func chosen(_ b: NSPopUpButton) {
        guard let b = b as? ActionPopUp, let choice = b.selectedItem?.representedObject as? String else { return }
        let row = b.row, key = b.key
        // A panel that closes while a shortcut or an app is being picked comes back once it is saved.
        let base = panel?.key
        let save: (String) -> Void = { [weak self] action in
            if self?.popups[key] == nil, let base { self?.openPanelAfterReload = base }
            setAction(key, action)
        }
        switch choice {
        case "gestures", "wheels":
            config.gestureButtons.remove(key)
            config.wheelButtons.remove(key)
            if choice == "gestures" { config.gestureButtons.insert(key) } else { config.wheelButtons.insert(key) }
            openPanelAfterReload = key  // its actions are set in the panel
            saveConfig()
            reloadSoon()
        case "record":
            fill(b)  // shows the current choice until a shortcut is recorded
            ShortcutRecorder.start(for: controlName(key)) { save("keys:" + $0) }
        case "open":
            fill(b)
            let panel = NSOpenPanel()
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            if #available(macOS 11.0, *) { panel.allowedContentTypes = [.application] } else { panel.allowedFileTypes = ["app"] }
            panel.prompt = "Choose"
            panel.message = "The app \(controlName(key).lowercased()) opens"
            panel.beginSheetModal(for: window) { r in
                if r == .OK, let url = panel.url { save("open:" + url.path) }
            }
        default:
            let leavingMode = row && mode(key) != nil
            if row { config.gestureButtons.remove(key); config.wheelButtons.remove(key) }
            setAction(key, choice)
            if leavingMode { reloadSoon() }  // its panel and pill go away
        }
    }

    /// Off: this Mac works on its own. On: it shows which side this Mac is, and the pairing.
    @objc private func toggleOtherMac(_ b: NSButton) {
        // Turned on where no mouse is connected (and none was paired here): this is the other Mac.
        if b.state == .on && !config.secondary && config.remote == nil && mouse == nil { return switchRole(secondary: true) }
        config.remoteEnabled = b.state == .on
        guard b.state == .off, config.secondary else { saveConfig(); return reloadSoon() }
        switchRole(secondary: false)
    }

    @objc private func toggleThumbInvert(_ b: NSButton) {
        config.thumbInvert = b.state == .on
        saveConfig()
    }

    /// Without the icon, opening Bazuca Mouse (Spotlight, Finder…) is the way to these settings.
    @objc private func toggleMenuIcon(_ b: NSButton) {
        config.menuIcon = b.state == .on
        do { try config.save() } catch { note("Could not save: \(error)") }
        if config.menuIcon { menuBar = menuBar ?? MenuBar() } else { menuBar?.remove(); menuBar = nil }
    }

    /// Asks for the administrator password (in the background: the mouse keeps working meanwhile).
    @objc private func toggleHelper(_ b: NSButton) {
        let on = b.state == .on
        b.isEnabled = false
        DispatchQueue.global().async {
            let ok = setHelper(on)
            DispatchQueue.main.async {
                if ok { Helper.refused = false; _ = useHelper() }
                b.isEnabled = true
                b.state = helperInstalled ? .on : .off
                note(ok ? (on ? "Helper installed." : "Helper removed.") : "Helper not changed (cancelled or failed).")
            }
        }
    }

    @objc private func roleChanged(_ b: NSPopUpButton) {
        let secondary = b.indexOfSelectedItem == 1
        if secondary != config.secondary { switchRole(secondary: secondary) }
    }

    /// The roles run different code: restart in the new one (launchd starts it again) and show this window again.
    private func switchRole(secondary: Bool) {
        mouse?.apply(restore: true)
        config.secondary = secondary
        do { try config.save() } catch { note("Could not save: \(error)"); return }
        FileManager.default.createFile(atPath: openSettingsPath, contents: nil)
        note("This Mac is now the \(secondary ? "secondary" : "host"): restarting.")
        exit(1)
    }

    func windowDidMove(_: Notification) {
        UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: window.frame.minX, y: window.frame.maxY)), forKey: Self.positionKey)
    }

    func windowWillClose(_: Notification) {
        confirmPairing = nil  // pairing needs the window open on the secondary
        DispatchQueue.main.async { SettingsWindow.shared = nil }  // not while the window is still closing
    }
}

/// How many desktops away the window is on its display (positive = to the right).
private func desktopsAway(_ window: NSWindow) -> Int? {
    typealias WindowSpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    guard let c = cgsConnection(), let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCopySpacesForWindows"),
          let target = (unsafeBitCast(f, to: WindowSpaces.self)(c, 7, [window.windowNumber] as CFArray)?
            .takeRetainedValue() as? [Int])?.first,
          let d = desktops().first(where: { $0.ids.contains(target) }) else { return nil }
    return d.ids.firstIndex(of: target)! - d.current
}

/// Blue text ("What is this?") that shows an explanation in a popover while the pointer is on it.
final class HelpLink: NSTextField {
    private let help: String
    private var popover: NSPopover?

    init(_ title: String, help: String) {
        self.help = help
        super.init(frame: .zero)
        stringValue = title
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        font = .systemFont(ofSize: 13)
        textColor = .linkColor
        setAccessibilityHelp(help)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseEntered(with _: NSEvent) {
        guard popover == nil else { return }
        let text = NSTextField(wrappingLabelWithString: help)
        text.font = .systemFont(ofSize: 12)
        text.preferredMaxLayoutWidth = 320
        let size = text.fittingSize
        text.frame = NSRect(x: 14, y: 12, width: size.width, height: size.height)
        let content = NSViewController()
        content.view = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 28, height: size.height + 24))
        content.view.addSubview(text)
        let p = NSPopover()
        p.contentViewController = content
        p.animates = false
        p.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        popover = p
    }

    override func mouseExited(with _: NSEvent) { closePopover() }

    /// The window is rebuilt (a mouse connected…) or closed while the explanation is up.
    override func viewWillMove(toWindow w: NSWindow?) {
        if w == nil { closePopover() }
        super.viewWillMove(toWindow: w)
    }

    private func closePopover() {
        popover?.close()
        popover = nil
    }
}

/// The host's side of pairing (under "Use with another Mac"): the Mac it is paired with, or the Macs on the network
/// it can pair with, and the code while pairing.
final class PairingView: NSStackView {
    private let width: CGFloat
    private let finder = MacFinder()
    private var choosing: Bool  // showing the Macs to pair with

    init(width: CGFloat) {
        self.width = width - 20
        choosing = config.remote == nil || loadRemoteKey() == nil
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        finder.onChange = { [weak self] in self?.refresh() }
        NotificationCenter.default.addObserver(self, selector: #selector(pairingChanged), name: PairingClient.changed, object: nil)
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    /// Rebuilt or closed: stop looking.
    override func viewWillMove(toWindow w: NSWindow?) {
        if w == nil { finder.stop() }
        super.viewWillMove(toWindow: w)
    }

    @objc private func pairingChanged() {
        if PairingClient.current?.state == .paired { choosing = false }
        refresh()
    }

    private func refresh() {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        let p = PairingClient.current
        if let p, p.active {
            finder.stop()
            if case let .code(code) = p.state {
                let c = NSTextField(labelWithString: code)
                c.font = .monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
                addArrangedSubview(c)
                addArrangedSubview(line("Check that \(p.name) shows the same code, and click Pair there."))
            } else {
                addArrangedSubview(row(spinner(), line("Connecting to \(p.name)…")))
            }
            addArrangedSubview(ClosureButton("Cancel") { p.cancel() })
        } else if !choosing, let remote = config.remote {
            finder.stop()
            let name = remote.hasSuffix(".local") ? String(remote.dropLast(6)) : remote
            addArrangedSubview(row(line("Paired with \(name)."), ClosureButton("Pair Again…") { [weak self] in
                self?.choosing = true
                self?.refresh()
            }))
        } else {
            finder.start()
            if let p, case let .failed(why) = p.state, !why.isEmpty { addArrangedSubview(line(why, .systemRed)) }
            addArrangedSubview(line("Choose the other Mac. In Bazuca Mouse there, tick “Use with another Mac” too and keep its window open."))
            if finder.found.isEmpty { addArrangedSubview(row(spinner(), line("Looking for Macs on this network…"))) }
            for m in finder.found {
                addArrangedSubview(row(ClosureButton("Pair") { PairingClient.start(m.endpoint, name: m.name) }, line(m.name, .labelColor)))
            }
            if config.remote != nil {
                addArrangedSubview(ClosureButton("Cancel") { [weak self] in
                    self?.choosing = false
                    self?.refresh()
                })
            }
        }
        SettingsWindow.shared?.fit()
    }

    private func line(_ s: String, _ color: NSColor = .secondaryLabelColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 12)
        l.textColor = color
        l.preferredMaxLayoutWidth = width
        return l
    }

    private func row(_ views: NSView...) -> NSStackView {
        let r = NSStackView(views: views)
        r.spacing = 8
        return r
    }

    private func spinner() -> NSView {
        let s = NSProgressIndicator()
        s.style = .spinning
        s.controlSize = .small
        s.startAnimation(nil)
        return s
    }
}

/// A push button that runs a closure.
final class ClosureButton: NSButton {
    private var run: () -> Void = {}

    convenience init(_ title: String, _ run: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.run = run
        target = self
        action = #selector(clicked)
    }

    @objc private func clicked() { run() }
}
