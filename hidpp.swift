import AppKit
import Foundation
import IOKit.hid

// HID++ 2.0 over Bluetooth: long reports (ID 0x11, 20 bytes), device index 0xFF.
let swID: UInt8 = 0x0B
let featReprog: UInt16 = 0x1B04      // REPROG_CONTROLS_V4
let featThumbwheel: UInt16 = 0x2150  // THUMBWHEEL
let featScrollWheel: UInt16 = 0x2121 // HIRES_WHEEL (the main wheel)
let featWireless: UInt16 = 0x1D4B    // WIRELESS_DEVICE_STATUS (reports when the mouse wakes up/reconnects)
let featBattery: UInt16 = 0x1000     // BATTERY_LEVEL_STATUS (MX Master 3 and older)
let featUnifiedBattery: UInt16 = 0x1004  // UNIFIED_BATTERY (MX Master 3S, 4)
let swipeThreshold = 80

struct Control { let key: String; let cid: UInt16; let label: String }

let controls = [
    Control(key: "middle", cid: 0x0052, label: "Middle button"),
    Control(key: "back", cid: 0x0053, label: "Thumb back button"),
    Control(key: "forward", cid: 0x0056, label: "Thumb forward button"),
    Control(key: "gesture", cid: 0x00C3, label: "Gesture button"),
    Control(key: "modeshift", cid: 0x00C4, label: "Mode shift button"),
    Control(key: "haptic", cid: 0x01A0, label: "Haptic sense panel"),  // MX Master 4 (code from Solaar)
]

/// The HID++ device's name, if it is an MX Master (other Logitech Bluetooth devices, like MX Keys keyboards,
/// expose the same HID++ collection).
func mxMasterName(_ dev: IOHIDDevice) -> String? {
    let name = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? ""
    return name.localizedCaseInsensitiveContains("MX Master") ? name : nil
}

func be16(_ r: [UInt8], _ i: Int) -> Int { Int(Int16(bitPattern: UInt16(r[i]) << 8 | UInt16(r[i + 1]))) }

final class Mouse {
    let dev: IOHIDDevice?  // nil when reached through the helper
    let name: String
    var idx: [UInt16: UInt8] = [:]    // feature id → index on the mouse
    var cids: [UInt16: UInt16] = [:]  // cid → flags (additional flags in the upper 8 bits)
    private(set) var discovered = false
    /// Charge in % and whether it is charging; nil until read. `from`: older mice only report steps (100, 50, 20,
    /// 5): then the charge is between `from` and `level`.
    private(set) var battery: (level: Int, from: Int?, charging: Bool)?
    var settingUp = false  // a setUp() retry loop is running

    /// Result of the last SetReport: kIOReturnNotPermitted while another app has Secure Input on.
    private(set) var lastError: IOReturn = kIOReturnSuccess
    /// False when the last request didn't reach the mouse or got no reply (an error reply still counts).
    private(set) var reached = true

    private var waiting: (feature: UInt8, fnsw: UInt8)?
    private var reply: [UInt8]?
    private var failed = false

    private var pressed: [UInt16] = []
    private var swipe = (key: "", x: 0, y: 0, done: true)  // a button in Gestures mode held down
    private var wheelAcc = 0
    private var hold = (key: "", used: false, active: false)  // a button in More actions mode held down
    private var holdID = 0  // the press a pending Hold timer belongs to
    private var pendingClick: (key: String, id: Int)?  // a click waiting to see if a second one makes it a double
    private var scrollMode: UInt8 = 0  // the main wheel's mode as found: resolution and invert bits (bit 0 = diverted)

    init(_ dev: IOHIDDevice, name: String) {
        self.dev = dev
        self.name = name
    }

    init(name: String) {
        dev = nil
        self.name = name
    }

    // MARK: Transport

    @discardableResult
    func send(_ feature: UInt8, _ fn: UInt8, _ params: [UInt8] = []) -> Bool {
        var r = [UInt8](repeating: 0, count: 20)
        r[0] = 0x11; r[1] = 0xFF; r[2] = feature; r[3] = fn << 4 | swID
        for (i, b) in params.prefix(16).enumerated() { r[4 + i] = b }
        if let dev { lastError = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, r, r.count) }
        else { lastError = Helper.send(r) ? kIOReturnSuccess : kIOReturnNotOpen }
        return lastError == kIOReturnSuccess
    }

    /// Synchronous request: spins the run loop until the reply arrives (max 1 s).
    func call(_ feature: UInt8, _ fn: UInt8, _ params: [UInt8] = []) -> [UInt8]? {
        waiting = (feature, fn << 4 | swID); reply = nil; failed = false
        defer { waiting = nil }
        guard send(feature, fn, params) else { reached = false; return nil }
        let end = CFAbsoluteTimeGetCurrent() + 1
        while reply == nil && !failed && CFAbsoluteTimeGetCurrent() < end {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        reached = reply != nil || failed
        return reply
    }

    func featureIndex(_ id: UInt16) -> UInt8? {
        if let i = idx[id] { return i }
        guard let r = call(0x00, 0, [UInt8(id >> 8), UInt8(id & 0xFF)]), r[0] != 0 else { return nil }
        idx[id] = r[0]
        return r[0]
    }

    // MARK: Discovery and setup

    /// Returns false if the mouse didn't answer in time (e.g. a busy system right after login).
    func discover() -> Bool {
        guard let rp = featureIndex(featReprog), let n = call(rp, 0)?.first else { return false }
        cids = [:]
        for i in 0..<n {
            guard let r = call(rp, 1, [i]) else { return false }
            cids[UInt16(r[0]) << 8 | UInt16(r[1])] = UInt16(r[4]) | UInt16(r[8]) << 8
        }
        _ = featureIndex(featThumbwheel)
        if let sw = featureIndex(featScrollWheel), let r = call(sw, 1) { scrollMode = r[0] & ~0x01 }
        _ = featureIndex(featWireless)
        if featureIndex(featUnifiedBattery) == nil { _ = featureIndex(featBattery) }
        discovered = true
        return true
    }

    /// Diverts the configured controls to this program and gives the rest their normal behaviour back.
    /// Returns false if a request didn't reach the mouse (then it keeps part of its old setup).
    @discardableResult
    func apply(restore: Bool = false) -> Bool {
        var ok = true
        if let rp = idx[featReprog] {
            for c in controls {
                guard let f = cids[c.cid], f & 0x20 != 0 else { continue }  // 0x20 = divertable
                let rawCapable = f & 0x100 != 0
                let raw = !restore && rawCapable && config.gestures(c.key)
                let divert = raw || (!restore && (config.wheels(c.key) || config.action(c.key) != nil))
                var flags: UInt8 = divert ? 0x03 : 0x02
                if rawCapable { flags |= raw ? 0x30 : 0x20 }
                let params = [UInt8(c.cid >> 8), UInt8(c.cid & 0xFF), flags, 0, 0]
                if restore { send(rp, 3, params) } else { _ = call(rp, 3, params); ok = ok && reached }
            }
        }
        if let tw = idx[featThumbwheel] {
            // Inverting only applies to its normal scrolling; its actions keep their directions.
            let divert = !restore && config.wheelDiverted
            let params: [UInt8] = [divert ? 1 : 0, !restore && !divert && config.thumbInvert ? 1 : 0]
            if restore { send(tw, 2, params) } else { _ = call(tw, 2, params); ok = ok && reached }
        }
        // The main wheel is only diverted while a Hold + wheels button is held: always back to normal here.
        if let sw = idx[featScrollWheel] {
            if restore { send(sw, 2, [scrollMode]) } else { _ = call(sw, 2, [scrollMode]); ok = ok && reached }
        }
        pressed = []; swipe.done = true; wheelAcc = 0; hold.active = false
        return ok
    }

    // MARK: Battery

    /// Asks the mouse for its battery (waits for the reply: not from inside a report callback).
    func readBattery() {
        if let i = idx[featUnifiedBattery], let r = call(i, 1) { setBattery(r, unified: true) }
        else if let i = idx[featBattery], let r = call(i, 0) { setBattery(r, unified: false) }
    }

    /// UNIFIED_BATTERY: [%, level, charging (1, 2 = charging), …]; BATTERY_LEVEL_STATUS: [%, next %, status
    /// (1, 2, 4 = charging)].
    private func setBattery(_ r: [UInt8], unified: Bool) {
        let charging = unified ? [1, 2].contains(r[2]) : [1, 2, 4].contains(r[2])
        battery = (Int(r[0]), unified || r[1] >= r[0] ? nil : Int(r[1]), charging)
        SettingsWindow.shared?.showBattery()
    }

    // MARK: Events

    func handle(_ r: [UInt8]) {
        if let w = waiting {
            if r[2] == w.feature && r[3] == w.fnsw { reply = Array(r[4...]); return }
            if r[2] == 0xFF && r[3] == w.feature && r[4] == w.fnsw { failed = true; return }
        }
        guard r[3] & 0x0F == 0 else { return }  // notifications only (other apps' replies carry a different swID)
        let fn = r[3] >> 4
        if r[2] == idx[featReprog] {
            if fn == 0 { buttons(r) } else if fn == 1 { rawXY(r) }
        } else if r[2] == idx[featThumbwheel], fn == 0 {
            wheel(r)
        } else if r[2] == idx[featScrollWheel], fn == 0 {
            scroll(r)
        } else if fn == 0, r[2] == idx[featUnifiedBattery] || r[2] == idx[featBattery] {
            // The mouse tells when its battery changes (level step, cable in or out).
            setBattery(Array(r[4...]), unified: r[2] == idx[featUnifiedBattery])
        } else if r[2] == idx[featWireless], fn == 0, running {
            // The mouse woke up or reconnected and lost its setup.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if let self { setUp(self, waking: true) }
            }
        }
    }

    private func buttons(_ r: [UInt8]) {
        var now: [UInt16] = []
        for i in stride(from: 4, to: 12, by: 2) {
            let c = UInt16(r[i]) << 8 | UInt16(r[i + 1])
            if c != 0 { now.append(c) }
        }
        for c in now where !pressed.contains(c) { press(c) }
        for c in pressed where !now.contains(c) { release(c) }
        pressed = now
    }

    private func key(_ cid: UInt16) -> String? { controls.first { $0.cid == cid }?.key }

    /// The mouse reports movement while this button is held (needed for Gestures mode).
    func rawCapable(_ key: String) -> Bool {
        guard let c = controls.first(where: { $0.key == key }), let f = cids[c.cid] else { return false }
        return f & 0x100 != 0
    }

    private func press(_ cid: UInt16) {
        guard let k = key(cid) else { return }
        if verbose { note("button \(k)") }
        if config.gestures(k) && rawCapable(k) {
            swipe = (k, 0, 0, false)
        } else if config.wheels(k) {
            hold = (k, false, true)
            wheelAcc = 0
            holdID += 1
            divertWheels(true)
            // Hold fires after a moment, still pressed; only without Hold + wheel actions (it is greyed out then).
            if bindings[k + "-hold"] != nil && !config.holdWheelActions(k) {
                let id = holdID
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdTime) { [weak self] in
                    guard let self, self.holdID == id, self.hold.active, !self.hold.used else { return }
                    self.hold.used = true
                    fire(k + "-hold")
                }
            }
        } else {
            fire(k)
        }
    }

    /// Released without dragging or turning a wheel: the click.
    private func release(_ cid: UInt16) {
        guard let k = key(cid) else { return }
        if verbose { note("release \(k)") }
        if hold.active && k == hold.key {
            hold.active = false
            divertWheels(false)
            guard !hold.used else { return }  // a wheel was turned, or Hold already fired
            guard bindings[k + "-double"] != nil else { return click(k) }
            // With a double click set, a click waits for the system's double-click time.
            if let p = pendingClick, p.key == k {
                pendingClick = nil
                return fire(k + "-double")
            }
            holdID += 1
            let id = holdID
            pendingClick = (k, id)
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) { [weak self] in
                guard let self, let p = self.pendingClick, p.id == id else { return }
                self.pendingClick = nil
                self.click(k)
            }
        } else if k == swipe.key && !swipe.done {
            swipe.done = true
            click(k)
        }
    }

    static let holdTime = 0.5

    /// Its "Normal" is the button's own click, since it is diverted.
    private func click(_ k: String) {
        if bindings[k] == nil { nativeClick(k) } else { fire(k) }
    }

    /// Takes the wheels that have an action for the held button away from macOS, or gives them back.
    /// Not waiting for the replies: this runs inside the report callback.
    private func divertWheels(_ on: Bool) {
        let k = hold.key
        if let sw = idx[featScrollWheel], bindings[k + "-scroll-up"] != nil || bindings[k + "-scroll-down"] != nil {
            send(sw, 2, [on ? scrollMode & ~0x02 | 0x01 : scrollMode])  // low resolution: one report per notch
        }
        if let tw = idx[featThumbwheel], !config.wheelDiverted,
           bindings[k + "-thumb-up"] != nil || bindings[k + "-thumb-down"] != nil {
            send(tw, 2, [on ? 1 : 0, !on && config.thumbInvert ? 1 : 0])
        }
    }

    private func rawXY(_ r: [UInt8]) {
        guard !swipe.done else { return }
        swipe.x += be16(r, 4); swipe.y += be16(r, 6)
        guard max(abs(swipe.x), abs(swipe.y)) >= swipeThreshold else { return }
        swipe.done = true
        let k = swipe.key + (abs(swipe.x) > abs(swipe.y)
            ? (swipe.x > 0 ? "-right" : "-left")
            : (swipe.y > 0 ? "-down" : "-up"))
        if verbose { note(k) }
        fire(k)
    }

    private func wheel(_ r: [UInt8]) {
        let rot = be16(r, 4)
        guard rot != 0 else { return }
        if verbose { note("wheel \(rot)") }
        let held = hold.active && (bindings[hold.key + "-thumb-up"] != nil || bindings[hold.key + "-thumb-down"] != nil)
        if held { hold.used = true }
        if wheelAcc != 0 && (rot > 0) != (wheelAcc > 0) { wheelAcc = 0 }
        wheelAcc += rot
        let step = config.wheelStep
        while abs(wheelAcc) >= step {
            let up = wheelAcc > 0
            fire(held ? hold.key + (up ? "-thumb-up" : "-thumb-down") : up ? "wheel-up" : "wheel-down")
            wheelAcc -= up ? step : -step
        }
    }

    /// The main wheel, diverted while a Hold + wheels button is held: one action per notch.
    private func scroll(_ r: [UInt8]) {
        let delta = be16(r, 5)
        guard delta != 0 else { return }
        if verbose { note("scroll \(delta)") }
        guard hold.active else { return }
        hold.used = true
        for _ in 0..<min(abs(delta), 4) { fire(hold.key + (delta > 0 ? "-scroll-up" : "-scroll-down")) }
    }
}

/// The button's normal click as a mouse event (middle = 2, back = 3, forward = 4); the others have none.
func nativeClick(_ key: String) {
    guard let n = ["middle": 2, "back": 3, "forward": 4][key] else { return }
    let at = CGEvent(source: nil)?.location ?? .zero
    for type in [CGEventType.otherMouseDown, .otherMouseUp] {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: CGMouseButton(rawValue: UInt32(n))!)
        e?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n))
        e?.post(tap: .cghidEventTap)
    }
}
