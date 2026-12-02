import Foundation

let home = getenv("HOME").map { String(cString: $0) } ?? NSHomeDirectory()  // the helper (root daemon) may have no HOME
let configDir = home + "/.config/mouse"
let configPath = configDir + "/config"
let lockPath = configDir + "/lock"

let directions = ["up", "down", "left", "right"]
/// What the wheels do while a button in Hold + wheels mode is held (`<button>-scroll-up`…).
let holdWheels = ["scroll-up", "scroll-down", "thumb-up", "thumb-down"]
/// The other actions of a button in More actions mode (`<button>-double`, `<button>-hold`).
let extraClicks = ["double", "hold"]

struct Config {
    static let buttons = ["middle", "back", "forward", "modeshift", "gesture", "haptic"]
    /// Every bindable key: each button (its click), its drags (`<button>-up`…, used in Gestures mode), its wheels while
    /// held (`<button>-scroll-up`…, Hold + wheels mode) and the thumb wheel.
    static let keys: [String] = {
        let suffixes = directions + extraClicks + holdWheels
        return buttons.flatMap { b in [b] + suffixes.map { "\(b)-\($0)" } } + ["wheel-up", "wheel-down"]
    }()

    var map: [String: String] = [:]  // control → action
    var gestureButtons: Set<String> = []  // buttons in Gestures mode: click + drag in 4 directions
    var wheelButtons: Set<String> = []  // buttons in More actions mode: click, double click, hold, wheels while held
    var wheelStep = 8
    var previewMX4 = false  // `preview = mx4` (by hand): the settings show the MX Master 4 drawing and its panel
    var thumbInvert = false  // the thumb wheel's own horizontal scroll the other way round (set in the mouse)
    var remote: String?  // the other Mac, for Universal Control (see remote.swift); set by pairing
    var remoteEnabled = false  // the host's "Use with another Mac" (also while not paired yet)
    var secondary = false  // role: false = host (the mouse is paired here), true = only does actions sent by the host
    var menuIcon = true  // off: the settings open only by opening the app (Spotlight, Finder…)

    func get(_ key: String) -> String { map[key] ?? "default" }
    func action(_ key: String) -> Action? { resolve(get(key)) }
    func gestures(_ button: String) -> Bool { gestureButtons.contains(button) }
    func wheels(_ button: String) -> Bool { wheelButtons.contains(button) }
    /// A Hold + wheel action is set: then plain Hold is off (it would clash with waiting to turn a wheel).
    func holdWheelActions(_ button: String) -> Bool { holdWheels.contains { action("\(button)-\($0)") != nil } }

    var wheelDiverted: Bool { action("wheel-up") != nil || action("wheel-down") != nil }
    var usesOtherMac: Bool { secondary || remoteEnabled }

    func bindings() -> [String: Action] {
        var b: [String: Action] = [:]
        for k in Config.keys { b[k] = action(k) }
        return b
    }

    static func load() -> Config {
        var c = Config()
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else { return c }
        var modeLines = false
        var enabledLine = false
        for line in text.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("#") { continue }
            let kv = l.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "wheel-step": c.wheelStep = max(1, Int(kv[1]) ?? 8)
            case "thumb-invert": c.thumbInvert = kv[1] == "yes"
            case "preview": c.previewMX4 = kv[1] == "mx4"
            case "remote": c.remote = kv[1].isEmpty ? nil : kv[1]
            case "role": c.secondary = kv[1] == "secondary"
            case "menu-icon": c.menuIcon = !["no", "false", "off"].contains(kv[1].lowercased())
            case "remote-enabled":
                enabledLine = true
                c.remoteEnabled = !["no", "false", "off"].contains(kv[1].lowercased())
            case let k where k.hasSuffix("-gestures"):
                modeLines = true
                if kv[1] == "yes" { c.gestureButtons.insert(String(k.dropLast(9))) }
            case let k where k.hasSuffix("-wheels"):
                if kv[1] == "yes" { c.wheelButtons.insert(String(k.dropLast(7))) }
            default: c.map[kv[0]] = kv[1]
            }
        }
        // Configs from before this switch: a remote line meant on.
        if !enabledLine && c.remote != nil { c.remoteEnabled = true }
        // Configs from before Gestures mode: the gesture button had drags whenever one was set.
        if !modeLines && directions.contains(where: { c.action("gesture-\($0)") != nil }) { c.gestureButtons.insert("gesture") }
        return c
    }

    func save() throws {
        try FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true)
        var out = "# Bazuca Mouse — written by the app (can also be edited by hand)\n"
        out += "role = \(secondary ? "secondary" : "host")\nmenu-icon = \(menuIcon ? "yes" : "no")\n"
        for b in Config.buttons {
            out += "\(b) = \(get(b))\n\(b)-gestures = \(gestures(b) ? "yes" : "no")\n\(b)-wheels = \(wheels(b) ? "yes" : "no")\n"
            for d in directions + extraClicks + holdWheels where map["\(b)-\(d)"] != nil { out += "\(b)-\(d) = \(get("\(b)-\(d)"))\n" }
        }
        out += "wheel-up = \(get("wheel-up"))\nwheel-down = \(get("wheel-down"))\nwheel-step = \(wheelStep)\nthumb-invert = \(thumbInvert ? "yes" : "no")\n"
        if previewMX4 { out += "preview = mx4\n" }
        if let remote { out += "remote = \(remote)\n" }
        out += "remote-enabled = \(remoteEnabled ? "yes" : "no")\n"
        try out.write(toFile: configPath, atomically: true, encoding: .utf8)
    }
}
