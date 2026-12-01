import AppKit

/// The drawing of the connected mouse with a label per control (its name over the list with its action), joined to
/// the control by a line. Clicking a control on the drawing does what clicking its label does.
final class MouseMapView: NSView {
    static let labelWidth: CGFloat = 160
    private static let labelHeight: CGFloat = 44
    private static let margin: CGFloat = 20
    private static let maxGap: CGFloat = 64  // between labels, when the column has room
    private static let braceRoom: CGFloat = 46  // left of the right column, for the brace, its button and a line

    private let shape: MouseShape
    private var origin = NSPoint.zero  // where the shape's (0, 0) is in this view
    private var scale: CGFloat = 1  // smaller when the drawing doesn't fit between the labels
    private var leaders: [(from: NSPoint, to: NSPoint)] = []
    private var brace: (x: CGFloat, top: CGFloat, bottom: CGFloat, end: CGFloat)?  // x: its spine; end: its tips
    private var keys: [String] = []
    private let clicked: (String) -> Void
    private var hover: String? { didSet { if hover != oldValue { needsDisplay = true } } }
    private var flashing: (key: String, start: Date)?  // ripples running outwards after a press
    private var timer: Timer?

    override var isFlipped: Bool { true }

    /// `labels`: each control's label, in the order of `controlNames`. `bracketed`: a button between a control and
    /// two labels of the right column, joined to their lists by a brace (the thumb wheel's reverse button).
    init(_ shape: MouseShape, width: CGFloat, labels: [(key: String, view: NSView)],
         bracketed: (button: NSView, top: String, bottom: String)? = nil, clicked: @escaping (String) -> Void) {
        self.shape = shape
        self.clicked = clicked
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        let lw = Self.labelWidth, lh = Self.labelHeight
        // The mouse in the middle, between a column of labels on each side.
        // The columns; the drawing centred between them.
        let leftX: CGFloat = 0, rightX = width - lw
        let inner = rightX - (bracketed == nil ? 0 : Self.braceRoom)  // the drawing's room ends here
        let room = inner - (leftX + lw) - 2 * 28
        scale = min(1, room / MouseShape.size.width)
        let height = MouseShape.size.height * scale
        origin = NSPoint(x: (leftX + lw + inner) / 2 - MouseShape.size.width * scale / 2, y: Self.margin)
        let labelled = labels.filter { shape.anchor($0.key) != nil }
        keys = labelled.map(\.key)
        for left in [true, false] {
            let column = labelled.filter { shape.labelOnLeft($0.key) == left }
                .sorted { shape.anchor($0.key)!.y < shape.anchor($1.key)!.y }
            guard !column.isEmpty else { continue }
            // Spread over the drawing's height, in the order of the controls, centred on it.
            let n = CGFloat(column.count)
            let gap = n > 1 ? min(Self.maxGap, max(10, (height - n * lh) / (n - 1))) : 0
            var y = origin.y + (height - (n * lh + (n - 1) * gap)) / 2
            let x = left ? leftX : rightX
            for l in column {
                l.view.frame = NSRect(x: x, y: y, width: lw, height: lh)
                addSubview(l.view)
                let mid = y + lh - 11  // the list's middle
                if l.key != bracketed?.top && l.key != bracketed?.bottom { leaders.append((NSPoint(x: left ? x + lw + 6 : x - 6, y: mid), point(shape.anchor(l.key)!))) }
                y += lh + gap
            }
        }
        frame.size.height = origin.y + height + Self.margin
        if let b = bracketed, let top = labels.first(where: { $0.key == b.top })?.view.frame,
           let bottom = labels.first(where: { $0.key == b.bottom })?.view.frame,
           let a0 = shape.anchor(b.top), let a1 = shape.anchor(b.bottom) {
            // A { just before the lists, the button at its point, and one line from the button to the control.
            let end = top.minX - 4, x = end - 8, y0 = top.maxY - 11, y1 = bottom.maxY - 11  // the lists' middles
            brace = (x, y0, y1, end)
            let size = b.button.fittingSize, mid = (y0 + y1) / 2
            b.button.frame = NSRect(x: x - 8 - size.width, y: mid - size.height / 2, width: size.width, height: size.height)
            addSubview(b.button)
            leaders.append((NSPoint(x: b.button.frame.minX - 4, y: mid),
                            point(NSPoint(x: (a0.x + a1.x) / 2, y: (a0.y + a1.y) / 2))))
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    private func point(_ p: NSPoint) -> NSPoint { NSPoint(x: p.x * scale + origin.x, y: p.y * scale + origin.y) }

    /// A control's zone in this view's coordinates (to show a panel next to it).
    func zone(_ key: String) -> NSRect? {
        shape.zones[key].map { NSRect(origin: point($0.origin), size: NSSize(width: $0.width * scale, height: $0.height * scale)) }
    }

    private static let rippleTime = 0.8

    /// A control was clicked: ripples run out from it and fade (animated only for that moment).
    func flash(_ key: String) {
        flashing = (key, Date())
        timer?.invalidate()
        let t = Timer(timeInterval: 1 / 60.0, repeats: true) { [weak self] t in
            guard let self, let f = self.flashing, Date().timeIntervalSince(f.start) < Self.rippleTime else {
                t.invalidate()
                self?.flashing = nil
                self?.needsDisplay = true
                return
            }
            self.needsDisplay = true
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    override func removeFromSuperview() {
        timer?.invalidate()
        super.removeFromSuperview()
    }

    /// Rings around the control's own shape, `offsets` points out, fading with distance.
    private func ripples(_ key: String, offsets: [CGFloat], alpha: CGFloat) {
        guard let path = shape.controlPath(key) else { return }
        let b = path.bounds
        for (i, d) in offsets.enumerated() {
            // Grown by about `d` on every side: scaled per axis around its centre.
            let ring = path.copy() as! NSBezierPath
            var m = AffineTransform(translationByX: -b.midX, byY: -b.midY)
            m.append(AffineTransform(scaleByX: (b.width + 2 * d) / b.width, byY: (b.height + 2 * d) / b.height))
            m.append(AffineTransform(translationByX: b.midX, byY: b.midY))
            ring.transform(using: m)
            let fade = alpha * (1 - CGFloat(i) / CGFloat(offsets.count))
            NSColor.controlAccentColor.withAlphaComponent(max(0, fade)).setStroke()
            ring.lineWidth = 1.5 / scale
            ring.stroke()
        }
    }

    override func draw(_: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: scale, y: scale)
        if let hover {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            shape.controlPath(hover)?.fill()
            ripples(hover, offsets: [2.5, 5.5, 8.5], alpha: 0.8)
        }
        if let f = flashing {
            // Three rings moving out, fading as they go.
            let p = CGFloat(min(1, Date().timeIntervalSince(f.start) / Self.rippleTime))
            ripples(f.key, offsets: [2 + 16 * p, 2 + 10 * p, 2 + 4 * p].reversed(), alpha: 0.9 * (1 - p))
        }
        shape.draw(line: .labelColor, faint: .tertiaryLabelColor)
        ctx.restoreGState()

        NSColor.secondaryLabelColor.set()
        if let b = brace {
            // Tips at the lists, point (6 further left) at the button.
            let p = NSBezierPath(), mid = (b.top + b.bottom) / 2, r: CGFloat = 6
            func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }
            p.move(to: pt(b.end, b.top))
            p.curve(to: pt(b.x, b.top + r), controlPoint1: pt(b.x, b.top), controlPoint2: pt(b.x, b.top))
            p.line(to: pt(b.x, mid - r))
            p.curve(to: pt(b.x - 6, mid), controlPoint1: pt(b.x, mid), controlPoint2: pt(b.x, mid))
            p.curve(to: pt(b.x, mid + r), controlPoint1: pt(b.x, mid), controlPoint2: pt(b.x, mid))
            p.line(to: pt(b.x, b.bottom - r))
            p.curve(to: pt(b.end, b.bottom), controlPoint1: pt(b.x, b.bottom), controlPoint2: pt(b.x, b.bottom))
            p.lineWidth = 1.2
            p.lineJoinStyle = .round
            p.stroke()
        }
        for l in leaders {
            let p = NSBezierPath()
            p.move(to: l.from)
            let bend = NSPoint(x: l.from.x + (l.to.x > l.from.x ? 12 : -12), y: l.from.y)
            p.line(to: bend)
            p.line(to: l.to)
            p.lineWidth = 1.2
            p.lineJoinStyle = .round
            p.stroke()
            NSBezierPath(ovalIn: NSRect(x: l.to.x - 2.5, y: l.to.y - 2.5, width: 5, height: 5)).fill()
        }
    }

    private func key(at event: NSEvent) -> String? {
        let p = convert(event.locationInWindow, from: nil)
        return keys.first { zone($0)?.insetBy(dx: -3, dy: -3).contains(p) == true }
    }

    override func mouseMoved(with e: NSEvent) { hover = key(at: e) }
    override func mouseExited(with _: NSEvent) { hover = nil }
    override func mouseDown(with e: NSEvent) {
        guard let k = key(at: e) else { return }
        flash(k)
        clicked(k)
    }

    override func resetCursorRects() {
        for k in keys { if let r = zone(k) { addCursorRect(r, cursor: .pointingHand) } }
    }
}

/// The name of a button in Gestures / Hold + wheels mode: accent-coloured, in a pill, opening the button's panel.
final class PillButton: NSButton {
    convenience init(_ title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        isBordered = false
        self.target = target
        self.action = action
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.controlAccentColor])
    }

    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: s.width + 18, height: s.height + 5)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let pill = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.3 : 0.14).setFill()
        pill.fill()
        NSColor.controlAccentColor.setStroke()
        pill.lineWidth = 1
        pill.stroke()
        super.draw(dirtyRect)
    }
}

/// A button's panel: a title over rows of name + list, with room on every side. Sized to fit before it is shown
/// (a popover otherwise guesses, and the lists ran off its edge).
func panelContent(_ title: String, _ rows: [[NSView]]) -> NSView {
    let grid = NSGridView(views: rows)
    grid.rowSpacing = 10
    grid.columnSpacing = 18
    grid.yPlacement = .center
    let heading = NSTextField(labelWithString: title)
    heading.font = .boldSystemFont(ofSize: 12)
    let content = NSView()
    for v in [heading, grid] as [NSView] {
        v.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(v)
    }
    NSLayoutConstraint.activate([
        heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
        heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
        heading.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
        grid.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 16),
        grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
        grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
        grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
    ])
    content.frame.size = content.fittingSize
    return content
}

/// A round on/off button with two opposite arrows: reverses the thumb wheel's scrolling. On, it is filled with the
/// accent colour and the arrows take the window's background colour.
final class ReverseToggle: NSButton {
    private static let size: CGFloat = 22

    convenience init(target: AnyObject?, action: Selector?) {
        self.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        setButtonType(.toggle)
        isBordered = false
        title = ""
        self.target = target
        self.action = action
        toolTip = "Reverse scroll direction"
        setAccessibilityLabel("Reverse scroll direction")
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: Self.size, height: Self.size) }

    override func draw(_: NSRect) {
        let on = state == .on
        let r = bounds.insetBy(dx: 1, dy: 1)
        let circle = NSBezierPath(ovalIn: r)
        if on {
            NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.75 : 1).setFill()
            circle.fill()
        } else {
            NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.25 : 0.1).setFill()
            circle.fill()
            NSColor.controlAccentColor.setStroke()
            circle.lineWidth = 1.2
            circle.stroke()
        }
        // Two arrows like ⮌⮎: the top one points left and bends down on the right, the bottom one points right
        // and bends up on the left. In a square of side s around the centre.
        let s: CGFloat = 10, x0 = bounds.midX - s / 2, y0 = bounds.midY - s / 2
        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x0 + x * s, y: y0 + y * s) }
        let a = NSBezierPath()
        a.move(to: pt(0.92, 0.46)); a.line(to: pt(0.92, 0.32))
        a.curve(to: pt(0.74, 0.16), controlPoint1: pt(0.92, 0.22), controlPoint2: pt(0.84, 0.16))
        a.line(to: pt(0.06, 0.16))
        a.move(to: pt(0.24, 0.0)); a.line(to: pt(0.06, 0.16)); a.line(to: pt(0.24, 0.32))
        a.move(to: pt(0.08, 0.54)); a.line(to: pt(0.08, 0.68))
        a.curve(to: pt(0.26, 0.84), controlPoint1: pt(0.08, 0.78), controlPoint2: pt(0.16, 0.84))
        a.line(to: pt(0.94, 0.84))
        a.move(to: pt(0.76, 0.68)); a.line(to: pt(0.94, 0.84)); a.line(to: pt(0.76, 1.0))
        a.lineWidth = 1.4
        a.lineCapStyle = .round
        a.lineJoinStyle = .round
        (on ? NSColor.windowBackgroundColor : NSColor.controlAccentColor).setStroke()  // on: cut out of the blue
        a.stroke()
    }
}
