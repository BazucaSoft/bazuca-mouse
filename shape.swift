import AppKit

// A line drawing of an MX Master seen from above and a little from the thumb side (like the drawing on the box).
// The lines were traced from a 600 px render of "Mouse Logitech MX Master 3S white" by Guibazilla
// (https://sketchfab.com/3d-models/mouse-logitech-mx-master-3s-white-dc82de97cbe64c6a8deae3328208c984),
// licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/); see CREDITS. Points below are in that
// render's pixels and are scaled down once; they are drawn as smooth curves only while the settings are open.

enum MouseModel {
    case mx2  // MX Master, MX Master 2S
    case mx3  // MX Master 3, 3 for Mac, 3S
    case mx4  // MX Master 4 (haptic sense panel on the thumb rest)

    init(name: String) {
        let n = name.lowercased()
        if n.contains("master 4") { self = .mx4 }
        else if n.contains("master 3") { self = .mx3 }
        else if n.contains("master") { self = .mx2 }
        else { self = .mx3 }
    }
}

private typealias Pts = [(CGFloat, CGFloat)]

private let outline: Pts = [
    (179, 10), (223, 10), (261, 14), (278, 21), (291, 30), (303, 42), (314, 59), (325, 82), (364, 178), (384, 244),
    (395, 310), (396, 361), (390, 439), (377, 505), (369, 527), (352, 554), (336, 569), (305, 585), (280, 589),
    (262, 589), (225, 584), (167, 569), (118, 553), (75, 535), (55, 523), (35, 500), (28, 481), (20, 440), (12, 373),
    (10, 318), (18, 294), (31, 280), (64, 256), (78, 242), (106, 207), (112, 195), (113, 175), (110, 161), (77, 69),
    (76, 51), (79, 40), (90, 27), (100, 22), (134, 15),
]

/// Seams: open curves.
private let seams: [Pts] = [
    [(176, 18), (194, 47), (197, 60)],  // between the two main buttons, up to the wheel
    [(296, 214), (330, 220), (364, 226)],  // right button, back edge
    [(150, 272), (182, 262), (212, 251), (246, 243)],  // left button, back edge
]

/// Faint lines: the edge between the top and the thumb side, the thumb rest's crease, its lower edge.
private let creases: [Pts] = [
    [(115, 157), (124, 182), (135, 205), (143, 228)],
    [(112, 280), (123, 320), (141, 364), (158, 400), (177, 438), (187, 454)],
    [(43, 498), (70, 510), (106, 525), (147, 541)],
]

/// Four-cornered parts: the main wheel, the mode shift button, the thumb wheel, forward and back.
private let wheelQuad: Pts = [(203, 84), (228, 79), (262, 158), (236, 170)]
private let modeShiftQuad: Pts = [(266, 218), (287, 213), (296, 256), (275, 262)]
private let thumbQuad: Pts = [(140, 290), (163, 279), (196, 348), (172, 363)]
private let forwardQuad: Pts = [(114, 284), (124, 281), (141, 322), (131, 327)]
private let backQuad: Pts = [(136, 334), (146, 330), (163, 380), (153, 385)]
/// MX Master 4 only (placed from photos; no model to trace): the haptic sense panel on the thumb rest, and the
/// gesture button (App-Switch), which moved from under the thumb rest to just in front of forward and back.
private let hapticQuad: Pts = [(30, 302), (98, 294), (114, 360), (42, 372)]
private let gesture4Quad: Pts = [(96, 230), (106, 226), (122, 266), (112, 271)]

private let k: CGFloat = 0.4836  // render pixels → drawing points
private func p(_ q: (CGFloat, CGFloat)) -> NSPoint { NSPoint(x: (q.0 - 10) * k, y: (q.1 - 10) * k) }

private func bounds(_ q: Pts) -> NSRect {
    let ps = q.map(p)
    let xs = ps.map(\.x), ys = ps.map(\.y)
    return NSRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
}

/// A smooth curve through the points (Catmull-Rom as Bézier segments).
private func curve(_ q: Pts, closed: Bool) -> NSBezierPath {
    let ps = q.map(p), n = ps.count
    let path = NSBezierPath()
    path.move(to: ps[0])
    for i in 0..<(closed ? n : n - 1) {
        let p0 = ps[closed ? (i - 1 + n) % n : max(i - 1, 0)], p1 = ps[i]
        let p2 = ps[(i + 1) % n], p3 = ps[closed ? (i + 2) % n : min(i + 2, n - 1)]
        path.curve(to: p2, controlPoint1: NSPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                   controlPoint2: NSPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6))
    }
    if closed { path.close() }
    return path
}

/// A four-cornered part with rounded corners (each corner cut at `r` of its sides and joined by a curve).
private func part(_ q: Pts, r: CGFloat = 0.3) -> NSBezierPath {
    let ps = q.map(p)
    let path = NSBezierPath()
    for i in 0..<4 {
        let a = ps[(i + 3) % 4], b = ps[i], c = ps[(i + 1) % 4]
        let s = NSPoint(x: b.x + (a.x - b.x) * r, y: b.y + (a.y - b.y) * r)
        let e = NSPoint(x: b.x + (c.x - b.x) * r, y: b.y + (c.y - b.y) * r)
        if i == 0 { path.move(to: s) } else { path.line(to: s) }
        path.curve(to: e, controlPoint1: b, controlPoint2: b)
    }
    path.close()
    return path
}

/// Ribs across a part: lines from its side 0–3 to its side 1–2.
private func ribs(_ q: Pts, count: Int) -> NSBezierPath {
    let ps = q.map(p)
    let path = NSBezierPath()
    for i in 1...count {
        let t = CGFloat(i) / CGFloat(count + 1)
        let a = NSPoint(x: ps[0].x + (ps[3].x - ps[0].x) * t, y: ps[0].y + (ps[3].y - ps[0].y) * t)
        let b = NSPoint(x: ps[1].x + (ps[2].x - ps[1].x) * t, y: ps[1].y + (ps[2].y - ps[1].y) * t)
        path.move(to: NSPoint(x: a.x + (b.x - a.x) * 0.2, y: a.y + (b.y - a.y) * 0.2))
        path.line(to: NSPoint(x: a.x + (b.x - a.x) * 0.8, y: a.y + (b.y - a.y) * 0.8))
    }
    return path
}

struct MouseShape {
    static let size = NSSize(width: (396 - 10) * k, height: (589 - 10) * k)

    let model: MouseModel
    /// Where each control is (its click zone), in drawing coordinates (y down).
    let zones: [String: NSRect]
    /// Point on each control where its label's line ends: on the side facing its label.
    private let anchors: [String: NSPoint]

    init(_ model: MouseModel) {
        self.model = model
        let thumb = bounds(thumbQuad)
        zones = [
            "middle": bounds(wheelQuad),
            "modeshift": bounds(modeShiftQuad),
            "wheel-up": NSRect(x: thumb.minX, y: thumb.minY, width: thumb.width, height: thumb.height / 2),
            "wheel-down": NSRect(x: thumb.minX, y: thumb.midY, width: thumb.width, height: thumb.height / 2),
            "forward": bounds(forwardQuad),
            "back": bounds(backQuad),
            "gesture": model == .mx4 ? bounds(gesture4Quad) : bounds([(22, 384), (70, 384), (70, 428), (22, 428)]),
            "haptic": bounds(hapticQuad),
        ]
        /// A point `t` of the way along a part's side from corner i to corner j.
        func along(_ q: Pts, _ i: Int, _ j: Int, _ t: CGFloat) -> NSPoint {
            let a = p(q[i]), b = p(q[j])
            return NSPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        anchors = [
            "middle": along(wheelQuad, 1, 2, 0.5),
            "modeshift": along(modeShiftQuad, 1, 2, 0.5),
            "wheel-up": along(thumbQuad, 1, 2, 0.25),
            "wheel-down": along(thumbQuad, 1, 2, 0.75),
            "forward": along(forwardQuad, 0, 3, 0.5),
            "back": along(backQuad, 0, 3, 0.5),
            "gesture": model == .mx4 ? along(gesture4Quad, 0, 3, 0.5) : p((46, 406)),
            "haptic": along(hapticQuad, 0, 3, 0.5),
        ]
    }

    /// The side the control's label goes on: the thumb wheel's on the right, so its lines don't cross the buttons'.
    func labelOnLeft(_ key: String) -> Bool { ["back", "forward", "gesture", "haptic"].contains(key) }

    func anchor(_ key: String) -> NSPoint? { anchors[key] }

    /// The control's own shape, for highlighting it.
    func controlPath(_ key: String) -> NSBezierPath? {
        switch key {
        case "middle": return part(wheelQuad)
        case "modeshift": return part(modeShiftQuad)
        case "wheel-up", "wheel-down": return part(thumbQuad)
        case "forward": return part(forwardQuad)
        case "back": return part(backQuad)
        case "haptic": return part(hapticQuad, r: 0.35)
        case "gesture" where model == .mx4: return part(gesture4Quad)
        case "gesture": return zones[key].map { r in
            let m = r.insetBy(dx: 3, dy: 7)
            return NSBezierPath(roundedRect: m, xRadius: m.height / 2, yRadius: m.height / 2)
        }
        default: return nil
        }
    }

    func draw(line: NSColor, faint: NSColor) {
        let stroke: (NSBezierPath, CGFloat) -> Void = { $0.lineWidth = $1; $0.lineCapStyle = .round; $0.lineJoinStyle = .round; $0.stroke() }
        line.setStroke()
        stroke(curve(outline, closed: true), 1.6)
        for s in seams { stroke(curve(s, closed: false), 1) }
        for q in [wheelQuad, modeShiftQuad, thumbQuad, forwardQuad, backQuad] { stroke(part(q), 1.1) }
        faint.setStroke()
        for c in creases { stroke(curve(c, closed: false), 1) }
        stroke(ribs(wheelQuad, count: 7), 0.8)
        stroke(ribs(thumbQuad, count: 6), 0.8)
        if model == .mx4 {
            // The sense panel takes the thumb rest; the gesture button is a third one in front of forward and back.
            line.setStroke()
            stroke(part(hapticQuad, r: 0.35), 1.1)
            stroke(part(gesture4Quad), 1.1)
        } else {
            // The gesture button sits under the front of the thumb rest: a small mark there.
            let g = zones["gesture"]!
            let mark = NSRect(x: g.midX - 4, y: g.midY - 2, width: 8, height: 4)
            stroke(NSBezierPath(roundedRect: mark, xRadius: mark.height / 2, yRadius: mark.height / 2), 1)
        }
    }
}
