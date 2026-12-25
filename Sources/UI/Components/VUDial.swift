import SwiftUI
import AppKit
import QuartzCore

/// Geometry of a moving-coil VU meter: the pivot lies at or below the lower edge and the
/// scale is an arc around it. Deflection is linear in voltage, so the marks come from
/// VUBallistics.position and crowd together at the left like on the real thing.
private struct DialGeometry {
    let size: CGSize
    /// Half the sweep of the needle.
    let sweep = CGFloat.pi / 4 * 1.02
    let radius: CGFloat
    let pivot: CGPoint
    let isLarge: Bool
    init(_ size: CGSize) {
        self.size = size
        isLarge = size.width >= 170
        let side: CGFloat = isLarge ? size.width * 0.115 : 8, top: CGFloat = isLarge ? size.height * 0.27 : size.height * 0.30
        radius = max(10, min((size.width / 2 - side) / sin(sweep), size.height * 1.35))
        pivot = CGPoint(x: size.width / 2, y: size.height - top - radius)
    }
    /// Rotation of the needle layer, counter-clockwise from straight up.
    func rotation(_ position: CGFloat) -> CGFloat { sweep * (1 - 2 * position) }
    func point(_ position: CGFloat, _ distance: CGFloat) -> CGPoint {
        let angle = rotation(position) + .pi / 2
        return CGPoint(x: pivot.x + cos(angle) * distance, y: pivot.y + sin(angle) * distance)
    }
    func arc(_ from: CGFloat, _ to: CGFloat, _ distance: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.appendArc(withCenter: pivot, radius: distance, startAngle: (rotation(from) + .pi / 2) * 180 / .pi, endAngle: (rotation(to) + .pi / 2) * 180 / .pi, clockwise: true)
        return path
    }
}

/// Printed scale, lamp light and case. Drawn once per size and shared by all meters.
private enum DialArtwork {
    private struct Key: Hashable { let width, height, scale: CGFloat; let label: String }
    private static var cache: [Key: (face: CGImage, cover: CGImage)] = [:]

    static func images(_ size: CGSize, scale: CGFloat, label: String) -> (face: CGImage, cover: CGImage)? {
        let key = Key(width: size.width, height: size.height, scale: scale, label: label)
        if let hit = cache[key] { return hit }
        guard size.width > 20, size.height > 20, let face = render(size, scale, { face(DialGeometry(size), label) }), let cover = render(size, scale, { cover(DialGeometry(size)) }) else { return nil }
        if cache.count > 24 { cache.removeAll() } // Window resizing passes through many sizes.
        cache[key] = (face, cover)
        return (face, cover)
    }
    private static func render(_ size: CGSize, _ scale: CGFloat, _ draw: () -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw()
        return context.makeImage()
    }
    private static func rgb(_ value: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255, blue: CGFloat(value & 0xff) / 255, alpha: alpha)
    }
    static let ink = rgb(0x201b13), red = rgb(0xb3241a)

    private static func text(_ string: String, _ size: CGFloat, _ weight: NSFont.Weight, _ colour: NSColor, at centre: CGPoint, rotation: CGFloat = 0, serif: Bool = false) {
        var font = NSFont.systemFont(ofSize: size, weight: weight, width: .condensed)
        if serif, let descriptor = NSFont.systemFont(ofSize: size, weight: weight).fontDescriptor.withDesign(.serif) { font = NSFont(descriptor: descriptor, size: size) ?? font }
        let line = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: colour]), box = line.size()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState(); context.translateBy(x: centre.x, y: centre.y); context.rotate(by: rotation)
        line.draw(at: CGPoint(x: -box.width / 2, y: -box.height / 2)); context.restoreGState()
    }

    private static func face(_ g: DialGeometry, _ label: String) {
        let bounds = CGRect(origin: .zero, size: g.size)
        // Card lit by two bulbs behind its lower corners: bright below the middle, brown at the edges.
        NSGradient(colors: [rgb(0xfbeec6), rgb(0xf3dda3), rgb(0xd9b873)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)?
            .draw(fromCenter: CGPoint(x: bounds.midX, y: bounds.height * 0.42), radius: 0, toCenter: CGPoint(x: bounds.midX, y: bounds.height * 0.42), radius: bounds.width * 0.66, options: [.drawsAfterEndingLocation])
        func at(_ vu: Double) -> CGFloat { CGFloat(VUBallistics.position(vu: vu)) }
        let r = g.radius, large = g.isLarge, unit = large ? g.size.width / 300 : 1
        let zero = at(0)
        ink.setStroke()
        let line = g.arc(at(-20), zero, r); line.lineWidth = large ? 1.3 * unit : 0.8; line.stroke()
        red.setStroke()
        let zone = g.arc(zero, 1, r + (large ? 2.4 * unit : 1.2)); zone.lineWidth = large ? 6 * unit : 3.2; zone.stroke()

        func tick(_ position: CGFloat, _ from: CGFloat, _ to: CGFloat, _ width: CGFloat, _ colour: NSColor) {
            let path = NSBezierPath(); path.move(to: g.point(position, r + from)); path.line(to: g.point(position, r + to))
            path.lineWidth = width; colour.setStroke(); path.stroke()
        }
        if large {
            for vu in [-20.0, -10, -7, -5, -3, -2, -1, 0, 1, 2, 3] {
                let position = at(vu), colour = vu > 0 ? red : ink
                tick(position, 0, 11 * unit, 1.5 * unit, colour)
                text(vu == 0 ? "0" : "\(Int(abs(vu)))", 12.5 * unit, .semibold, colour, at: g.point(position, r + 19 * unit), rotation: g.rotation(position))
            }
            for vu in [-6.0, -4, -2.5, -1.5, -0.5, 0.5, 1.5, 2.5] { tick(at(vu), 0, 6 * unit, 0.8 * unit, vu > 0 ? red : ink) }
            text("−", 15 * unit, .bold, ink, at: g.point(0.0, r + 20 * unit), rotation: g.rotation(0))
            text("+", 15 * unit, .bold, red, at: g.point(1.035, r + 8 * unit), rotation: g.rotation(1))
            // Percent of 0 VU, inside the arc.
            for percent in stride(from: 0, through: 100, by: 10) {
                let position = zero * CGFloat(percent) / 100, major = percent % 20 == 0
                tick(position, major ? -7 * unit : -5 * unit, 0, major ? 0.9 * unit : 0.6 * unit, ink)
                if major { text("\(percent)", 7.5 * unit, .medium, ink, at: g.point(position, r - 13 * unit), rotation: g.rotation(position)) }
            }
            text("VU", 25 * unit, .semibold, ink, at: CGPoint(x: g.pivot.x, y: g.size.height * 0.36), serif: true)
            text(label, 8.5 * unit, .medium, ink.withAlphaComponent(0.75), at: CGPoint(x: g.pivot.x, y: g.size.height * 0.225))
        } else {
            for vu in [-20.0, -10, -7, -5, -3, -1, 0, 1, 2, 3] { tick(at(vu), 0, vu == -20 || vu == 0 || vu == -10 || vu == 3 ? 4.5 : 3, vu == 0 ? 1.1 : 0.7, vu > 0 ? red : ink) }
            for (vu, name) in g.size.width >= 74 ? [(-20.0, "20"), (-10, "10"), (-5, "5"), (0, "0"), (3, "3")] : [(-20.0, "20"), (-7, "7"), (0, "0")] {
                text(name, 6.8, .bold, vu > 0 ? red : ink, at: g.point(at(vu), r + 8.6), rotation: g.rotation(at(vu)))
            }
            text("VU", 8.5, .bold, ink, at: CGPoint(x: g.pivot.x, y: g.size.height * 0.40), serif: true)
        }
        // The case throws a soft shadow onto the card.
        let edge = large ? 9 * unit : 4
        for step in 0..<6 {
            rgb(0x3a2708, 0.055).setStroke()
            let inset = NSBezierPath(rect: bounds.insetBy(dx: CGFloat(step) * edge / 12, dy: CGFloat(step) * edge / 12)); inset.lineWidth = edge - CGFloat(step) * edge / 7; inset.stroke()
        }
    }

    /// Everything in front of the needle: movement cover, glass and frame.
    private static func cover(_ g: DialGeometry) {
        let bounds = CGRect(origin: .zero, size: g.size), large = g.isLarge, unit = large ? g.size.width / 300 : 1
        let height = large ? 20 * unit : 7
        let hub = NSBezierPath(rect: CGRect(x: 0, y: 0, width: bounds.width, height: height * 0.62))
        hub.appendOval(in: CGRect(x: bounds.midX - (large ? 30 * unit : 10), y: -height, width: (large ? 60 * unit : 20), height: height * 2.05))
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = .black.withAlphaComponent(0.45); shadow.shadowBlurRadius = large ? 5 : 2; shadow.shadowOffset = NSSize(width: 0, height: large ? 2 : 1); shadow.set()
        rgb(0x1a1917).setFill(); hub.windingRule = .nonZero; hub.fill()
        NSGraphicsContext.restoreGraphicsState()
        if large { // Zero-adjust screw.
            let screw = CGRect(x: bounds.midX - 5 * unit, y: 3.5 * unit, width: 10 * unit, height: 10 * unit)
            NSGradient(starting: rgb(0x77736a), ending: rgb(0x34322e))?.draw(in: NSBezierPath(ovalIn: screw), angle: -60)
            let slot = NSBezierPath(); slot.move(to: CGPoint(x: screw.minX + 2 * unit, y: screw.midY - 1.5 * unit)); slot.line(to: CGPoint(x: screw.maxX - 2 * unit, y: screw.midY + 1.5 * unit))
            slot.lineWidth = 1.3 * unit; rgb(0x15140f).setStroke(); slot.stroke()
        }
        // One window reflected in the glass.
        let glass = NSBezierPath(); glass.move(to: CGPoint(x: 0, y: bounds.maxY)); glass.line(to: CGPoint(x: bounds.width * 0.62, y: bounds.maxY)); glass.line(to: CGPoint(x: bounds.width * 0.30, y: height)); glass.line(to: CGPoint(x: 0, y: height)); glass.close()
        NSGradient(starting: .white.withAlphaComponent(0.17), ending: .white.withAlphaComponent(0.02))?.draw(in: glass, angle: -80)
        let frame = NSBezierPath(rect: bounds.insetBy(dx: large ? 1.5 : 0.75, dy: large ? 1.5 : 0.75)); frame.lineWidth = large ? 3 : 1.5; rgb(0x131210).setStroke(); frame.stroke()
    }
}

/// One VU meter. Only the rotation of two layers changes while it runs; the scale is a
/// cached picture and the needle is moved between readings by Core Animation.
final class VUDialView: NSView {
    private let face = CALayer(), needle = CALayer(), shade = CALayer(), cover = CALayer(), lamp = CALayer()
    private var geometry = DialGeometry(CGSize(width: 100, height: 60))
    private var lastUpdate: CFTimeInterval = 0
    private(set) var reading = VUReading.Needle()
    var label = "" { didSet { if label != oldValue { needsLayout = true } } }
    var clicked: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.masksToBounds = true
        needle.backgroundColor = NSColor(srgbRed: 0.08, green: 0.06, blue: 0.05, alpha: 1).cgColor
        shade.backgroundColor = NSColor(srgbRed: 0.25, green: 0.16, blue: 0.03, alpha: 0.28).cgColor
        for item in [face, shade, needle, lamp, cover] { layer?.addSublayer(item) }
        for item in [needle, shade] { item.anchorPoint = CGPoint(x: 0.5, y: 0); item.allowsEdgeAntialiasing = true }
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { clicked == nil ? nil : super.hitTest(point) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { clicked?() } }
    override func rightMouseUp(with event: NSEvent) { clicked?() }
    override func resetCursorRects() { if clicked != nil { addCursorRect(bounds, cursor: .pointingHand) } }
    override func accessibilityRole() -> NSAccessibility.Role? { clicked == nil ? .levelIndicator : .button }
    override func accessibilityPerformPress() -> Bool { clicked?(); return clicked != nil }
    override func accessibilityValue() -> Any? { reading.vu <= -60 ? "−∞ VU" : String(format: "%+.1f VU", reading.vu) }

    override func layout() {
        super.layout()
        geometry = DialGeometry(bounds.size)
        let scale = window?.backingScaleFactor ?? 2, large = geometry.isLarge, width: CGFloat = large ? max(1.4, bounds.width / 190) : 1.1
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let art = DialArtwork.images(bounds.size, scale: scale, label: label)
        face.frame = bounds; cover.frame = bounds; face.contents = art?.face; cover.contents = art?.cover
        face.contentsScale = scale; cover.contentsScale = scale
        for item in [needle, shade] { item.bounds = CGRect(x: 0, y: 0, width: width, height: geometry.radius + (large ? bounds.width * 0.022 : 2)) }
        needle.position = geometry.pivot
        shade.position = CGPoint(x: geometry.pivot.x + (large ? 3.5 : 1.2), y: geometry.pivot.y - (large ? 3 : 1.2))
        let size: CGFloat = large ? bounds.width / 33 : 5
        lamp.frame = CGRect(x: bounds.width - size - (large ? bounds.width * 0.045 : 4), y: large ? bounds.height * 0.17 : 7.5, width: size, height: size)
        lamp.cornerRadius = size / 2; lamp.borderWidth = 0.5; lamp.borderColor = NSColor.black.withAlphaComponent(0.7).cgColor
        CATransaction.commit()
        show(reading, animated: false)
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    private var shownLamp: Bool?
    func show(_ next: VUReading.Needle, animated: Bool = true) {
        let now = CACurrentMediaTime(), elapsed = now - lastUpdate
        lastUpdate = now
        let lit = next.isLampLit
        reading = next
        CATransaction.begin()
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        if animated { CATransaction.setAnimationDuration(min(0.06, max(0.008, elapsed))) } else { CATransaction.setDisableActions(true) }
        // The left stop sits a little below -20.
        let turn = CATransform3DMakeRotation(geometry.rotation(CGFloat(next.position)), 0, 0, 1)
        needle.transform = turn; shade.transform = turn
        if lit != shownLamp { shownLamp = lit
        lamp.backgroundColor = lit ? NSColor(srgbRed: 1, green: 0.18, blue: 0.10, alpha: 1).cgColor : NSColor(srgbRed: 0.32, green: 0.09, blue: 0.06, alpha: 1).cgColor
        lamp.shadowOpacity = lit ? 0.9 : 0; lamp.shadowColor = NSColor.red.cgColor; lamp.shadowRadius = 3; lamp.shadowOffset = .zero
        }
        CATransaction.commit()
    }
}

/// The meter between LIMIT and the fader. It captures and analyses its bus only while it
/// is in a window that can be seen; hidden in the settings, it does not exist at all.
struct StripVUMeter: NSViewRepresentable {
    let analyzer: BusAnalyzer
    let bus: BusID
    let configuration: VUConfiguration
    let framesPerSecond: Int
    let point: MeterPoint
    let open: () -> Void
    func makeNSView(context: Context) -> StripDial { StripDial() }
    func updateNSView(_ view: StripDial, context: Context) {
        view.clicked = open
        view.setAccessibilityLabel(L10n.text("{0} のメーターを開く", [bus.name])); view.toolTip = L10n.text("VU（左右の大きい方）。クリックでメーター画面を開く") + "\n" + L10n.text("測定位置") + ": " + point.title
        view.configure(analyzer, bus, BusAnalysisConfiguration(modules: .vu, framesPerSecond: framesPerSecond, vu: configuration))
    }
    static func dismantleNSView(_ view: StripDial, coordinator: ()) { view.end() }

    final class StripDial: NSView {
        private let dial = VUDialView()
        private var analyzer: BusAnalyzer?, bus = BusID.A1, configuration = BusAnalysisConfiguration()
        private var session: BusAnalysisSession?
        private var observer: NSObjectProtocol?
        var clicked: (() -> Void)? { didSet { dial.clicked = clicked } }
        override init(frame: NSRect) { super.init(frame: frame); addSubview(dial) }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() { super.layout(); dial.frame = bounds }
        override func setAccessibilityLabel(_ label: String?) { dial.setAccessibilityLabel(label) }
        override var toolTip: String? { get { dial.toolTip } set { dial.toolTip = newValue } }

        func configure(_ analyzer: BusAnalyzer, _ bus: BusID, _ configuration: BusAnalysisConfiguration) {
            let moved = self.analyzer !== analyzer || self.bus != bus, changed = self.configuration != configuration
            self.analyzer = analyzer; self.bus = bus; self.configuration = configuration
            if moved { session = nil; refresh() } else if changed { session?.update(configuration) }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in self?.refresh() }
            }
            refresh()
        }
        private func refresh() {
            guard let window, window.occlusionState.contains(.visible) || UIPreview.isActive, let analyzer else { session = nil; return }
            guard session == nil else { return }
            session = analyzer.start(bus: bus, configuration: configuration) { [weak self] frame in
                guard let vu = frame.vu else { return }
                var needle = vu.left.position >= vu.right.position ? vu.left : vu.right
                needle.isLampLit = vu.left.isLampLit || vu.right.isLampLit
                self?.dial.show(needle)
            }
        }
        func end() { session = nil; if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
