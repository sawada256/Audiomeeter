import SwiftUI
import AppKit

/// Mouse behaviour shared by knobs, sliders and value boxes:
/// drag to change (Shift: fine), double-click for the default, scroll wheel, and an
/// optional right-click action. Works in normalised 0...1 positions; the owner maps them.
struct DragSurface: NSViewRepresentable {
    enum Mode { case vertical, horizontalTrack(inset: CGFloat) }
    let position: Double
    let mode: Mode
    var label: String
    var valueText: String
    var scrollStep: Double = 0.02
    let changed: (Double) -> Void
    var ended: (() -> Void)? = nil
    let reset: () -> Void
    var secondary: (() -> Void)? = nil

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.owner = self
        view.setAccessibilityLabel(label); view.setAccessibilityValue(valueText)
        view.setAccessibilityMinValue(0); view.setAccessibilityMaxValue(1)
    }
    final class Surface: NSView {
        var owner: DragSurface?
        private var start = 0.0, origin = NSPoint.zero, fine = false, resetting = false
        private let clicks = ControlClicks()
        override init(frame: NSRect) { super.init(frame: frame); setAccessibilityElement(true); setAccessibilityRole(.slider) }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        private func fraction(_ point: NSPoint, inset: CGFloat) -> Double { Double((point.x - inset) / max(1, bounds.width - inset * 2)) }
        private func apply(_ value: Double) { if value.isFinite { owner?.changed(min(1, max(0, value))) } }
        private func rebase(_ point: NSPoint) { origin = point; start = owner?.position ?? 0 }
        override func mouseDown(with event: NSEvent) {
            guard let owner else { return }
            resetting = clicks.count(event) == 2
            if resetting { owner.reset(); owner.ended?(); return }
            let point = convert(event.locationInWindow, from: nil)
            fine = event.modifierFlags.contains(.shift)
            if case .horizontalTrack(let inset) = owner.mode, !fine {
                // Grabbing the thumb must not move it; clicking elsewhere on the track jumps there.
                let thumb = inset + CGFloat(owner.position) * (bounds.width - inset * 2)
                if abs(point.x - thumb) > 7 { apply(fraction(point, inset: inset)); origin = point; start = min(1, max(0, fraction(point, inset: inset))); return }
            }
            rebase(point)
        }
        override func mouseDragged(with event: NSEvent) {
            clicks.drag(event)
            guard let owner, !resetting else { return }
            let point = convert(event.locationInWindow, from: nil)
            let shift = event.modifierFlags.contains(.shift)
            if shift != fine { fine = shift; rebase(point) } // Changing speed mid-drag must not jump.
            let delta: Double
            switch owner.mode {
            case .vertical: delta = Double(point.y - origin.y) / 150
            case .horizontalTrack(let inset): delta = Double(point.x - origin.x) / Double(max(1, bounds.width - inset * 2))
            }
            apply(start + delta * (fine ? 0.1 : 1))
        }
        override func mouseUp(with event: NSEvent) { if !resetting { owner?.ended?() }; resetting = false }
        override func rightMouseDown(with event: NSEvent) { if let action = owner?.secondary { action() } else { super.rightMouseDown(with: event) } }
        override func scrollWheel(with event: NSEvent) {
            guard let owner, event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { super.scrollWheel(with: event); return }
            // Where there is something to scroll the wheel scrolls the page unless Option is held.
            if let page = enclosingScrollView, let content = page.documentView, content.frame.height > page.contentView.bounds.height + 1, !event.modifierFlags.contains(.option) { super.scrollWheel(with: event); return }
            let ticks = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) / 10 : Double(event.scrollingDeltaY)
            let controls = AppState.shared.desktopControls
            let reversed = (event.hasPreciseScrollingDeltas ? controls.reverseTrackpadScroll : controls.reverseMouseScroll) ?? true
            apply(owner.position + min(4, max(-4, ticks)) * owner.scrollStep * (reversed ? -1 : 1) * (event.modifierFlags.contains(.shift) ? 0.1 : 1))
            owner.ended?()
        }
        override func accessibilityPerformIncrement() -> Bool { apply((owner?.position ?? 0) + 0.02); owner?.ended?(); return true }
        override func accessibilityPerformDecrement() -> Bool { apply((owner?.position ?? 0) - 0.02); owner?.ended?(); return true }
    }
}

/// Value <-> 0...1 mapping for continuous controls.
struct ControlScale {
    var range: ClosedRange<Double>
    var logarithmic = false
    func position(_ value: Double) -> Double {
        let value = min(range.upperBound, max(range.lowerBound, value.isFinite ? value : range.lowerBound))
        guard range.upperBound > range.lowerBound else { return 0 }
        if logarithmic, range.lowerBound > 0 { return log(value / range.lowerBound) / log(range.upperBound / range.lowerBound) }
        return (value - range.lowerBound) / (range.upperBound - range.lowerBound)
    }
    func value(_ position: Double) -> Double {
        if logarithmic, range.lowerBound > 0 { return range.lowerBound * pow(range.upperBound / range.lowerBound, position) }
        return range.lowerBound + position * (range.upperBound - range.lowerBound)
    }
}

/// The only horizontal slider in the app (pan, device volume, limiter, delays, settings).
struct VMSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var neutral: Double
    /// Fill grows from this value (centre for pan and gain, the left end for amounts).
    var origin: Double? = nil
    var step: Double = 0
    var logarithmic = false
    var label: String
    var text: String = ""
    var tint: Color? = nil
    var snap: ((Double) -> Double)? = nil
    var ended: (() -> Void)? = nil
    @Environment(\.isEnabled) private var enabled

    private var scale: ControlScale { ControlScale(range: range, logarithmic: logarithmic) }
    private func quantised(_ position: Double) -> Double {
        var next = scale.value(position)
        if step > 0 { next = (next / step).rounded() * step }
        if let snap { next = snap(next) }
        return min(range.upperBound, max(range.lowerBound, next))
    }
    var body: some View {
        let position = scale.position(value), start = scale.position(origin ?? range.lowerBound)
        let hasCentre = origin.map { $0 > range.lowerBound && $0 < range.upperBound } ?? false
        let colour = tint ?? VMTheme.p.on
        Canvas { context, size in Self.draw(&context, size, position: position, start: start, centre: hasCentre, tint: colour) }
            .frame(minWidth: 24).frame(height: 18)
            .overlay(DragSurface(position: position, mode: .horizontalTrack(inset: 6), label: label, valueText: text.isEmpty ? String(format: "%.2f", value) : text,
                                 changed: { value = quantised($0) }, ended: ended, reset: { value = neutral }))
            .opacity(enabled ? 1 : 0.4)
    }
    private static func draw(_ context: inout GraphicsContext, _ size: CGSize, position: Double, start: Double, centre: Bool, tint: Color) {
        let p = VMTheme.p, y = size.height / 2, width = size.width - 12
        let x = 6 + width * position, from = 6 + width * start
        if p.fader == .flat {
            // A filled value bar without a thumb.
            let bar = CGRect(x: 6, y: y - 5, width: width, height: 10)
            context.fill(Path(bar), with: .color(p.inset))
            context.fill(Path(CGRect(x: min(x, from), y: y - 5, width: max(1.5, abs(x - from)), height: 10)), with: .color(tint))
            context.stroke(Path(bar), with: .color(p.border), lineWidth: 1)
            context.fill(Path(CGRect(x: x - 1, y: y - 6, width: 2, height: 12)), with: .color(p.text))
            return
        }
        context.fill(Path(roundedRect: CGRect(x: 6, y: y - 2, width: width, height: 4), cornerRadius: 2), with: .color(p.track))
        context.fill(Path(roundedRect: CGRect(x: min(x, from), y: y - 2, width: abs(x - from), height: 4), cornerRadius: 2), with: .color(tint.opacity(0.9)))
        if centre { context.fill(Path(CGRect(x: from - 0.5, y: y - 5, width: 1, height: 10)), with: .color(p.textDim)) }
        let cap = CGRect(x: x - 4, y: y - 6.5, width: 8, height: 13)
        context.fill(Path(roundedRect: cap.offsetBy(dx: 0, dy: 1), cornerRadius: 2), with: .color(.black.opacity(0.45)))
        context.fill(Path(roundedRect: cap, cornerRadius: 2), with: .linearGradient(Gradient(colors: [p.capTop, p.capBottom]), startPoint: CGPoint(x: 0, y: cap.minY), endPoint: CGPoint(x: 0, y: cap.maxY)))
        context.stroke(Path(roundedRect: cap, cornerRadius: 2), with: .color(p.fader == .neon ? .white.opacity(0.25) : .black.opacity(0.5)), lineWidth: 0.75)
        context.fill(Path(CGRect(x: x - 0.75, y: cap.minY + 2, width: 1.5, height: cap.height - 4)), with: .color(p.capLine))
    }
}

/// Rotary control. Same gestures and skins everywhere (strip EQ, COMP/GATE, bus EQ, meters).
public struct RotaryKnobView: View {
    public let title: String
    @Binding public var value: Float
    public let range: ClosedRange<Float>
    public let defaultValue: Float
    public let unit: String
    public let isDB: Bool
    public let isLogarithmic: Bool
    var tint: Color?
    var diameter: CGFloat
    /// false where a value box stands below the knob.
    var showsValue: Bool
    /// false in narrow strips; assistive technology still gets the unit.
    var showsUnit: Bool
    var ended: (() -> Void)?
    @Environment(\.isEnabled) private var enabled

    public init(title: String, value: Binding<Float>, range: ClosedRange<Float>, defaultValue: Float = 0, unit: String = "", isDB: Bool = false, isLogarithmic: Bool = false, tint: Color? = nil, diameter: CGFloat = 32, showsValue: Bool = true, showsUnit: Bool = true, ended: (() -> Void)? = nil) {
        self.title = title; self._value = value; self.range = range; self.defaultValue = defaultValue
        self.unit = unit; self.isDB = isDB; self.isLogarithmic = isLogarithmic; self.tint = tint; self.diameter = diameter; self.showsValue = showsValue; self.showsUnit = showsUnit; self.ended = ended
    }
    private var scale: ControlScale { ControlScale(range: Double(range.lowerBound)...Double(range.upperBound), logarithmic: isLogarithmic) }
    private func quantised(_ position: Double) -> Float {
        let raw = scale.value(position)
        let next: Double
        if isLogarithmic && unit == "Hz" { next = raw < 100 ? (raw * 10).rounded() / 10 : raw < 1000 ? raw.rounded() : (raw / 10).rounded() * 10 }
        else if isLogarithmic { next = (raw * 100).rounded() / 100 }
        else { next = (raw * 10).rounded() / 10 }
        return min(range.upperBound, max(range.lowerBound, Float(next)))
    }
    public var body: some View {
        let position = scale.position(Double(value))
        // Controls with a centre default (gain, tone) draw their arc from the centre.
        let origin = scale.position(Double(defaultValue)), changed = value != defaultValue
        let colour = tint ?? VMTheme.p.on
        VStack(spacing: 2) {
            Text(title).font(VMTheme.fontLabel).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(VMTheme.textSecondary).frame(height: 12)
            Canvas { context, size in Self.draw(&context, size, position: position, origin: origin, changed: changed, tint: colour) }
                .frame(width: diameter, height: diameter)
            if showsValue { Text(showsUnit ? text : text.replacingOccurrences(of: " " + unit, with: "")).font(VMTheme.font(9, .semibold, digits: true)).lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(changed ? VMTheme.textAccent : VMTheme.textPrimary).frame(height: 12) }
        }
        .frame(minWidth: min(34, diameter), maxWidth: 54)
        .overlay(DragSurface(position: position, mode: .vertical, label: title, valueText: text, scrollStep: 0.01,
                             changed: { value = quantised($0) }, ended: ended, reset: { value = defaultValue }))
        .opacity(enabled ? 1 : 0.4)
    }
    private static func point(_ centre: CGPoint, _ radius: CGFloat, _ position: Double) -> CGPoint {
        let angle = (-135 + position * 270 - 90) * .pi / 180
        return CGPoint(x: centre.x + radius * cos(angle), y: centre.y + radius * sin(angle))
    }
    private static func arc(_ centre: CGPoint, _ radius: CGFloat, _ from: Double, _ to: Double) -> Path {
        Path { $0.addArc(center: centre, radius: radius, startAngle: .degrees(-225 + min(from, to) * 270), endAngle: .degrees(-225 + max(from, to) * 270), clockwise: false) }
    }
    private static func draw(_ context: inout GraphicsContext, _ size: CGSize, position: Double, origin: Double, changed: Bool, tint: Color) {
        let p = VMTheme.p, centre = CGPoint(x: size.width / 2, y: size.height / 2), r = min(size.width, size.height) / 2
        func disc(_ radius: CGFloat, dy: CGFloat = 0) -> Path { Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius + dy, width: radius * 2, height: radius * 2)) }
        switch p.knob {
        case .pointer:
            context.stroke(arc(centre, r - 1.5, 0, 1), with: .color(p.border), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            if changed { context.stroke(arc(centre, r - 1.5, origin, position), with: .color(tint), style: StrokeStyle(lineWidth: 2.5, lineCap: .round)) }
            context.fill(disc(r - 5, dy: 1), with: .color(.black.opacity(0.5)))
            context.fill(disc(r - 5), with: .linearGradient(Gradient(colors: [p.capTop, p.capBottom]), startPoint: CGPoint(x: 0, y: 4), endPoint: CGPoint(x: 0, y: size.height - 4)))
            var line = Path(); line.move(to: point(centre, r - 12, position)); line.addLine(to: point(centre, r - 6, position))
            context.stroke(line, with: .color(changed ? tint : p.text), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        case .cap:
            // Printed scale, skirt, and a coloured cap with an engraved line.
            for tick in 0...10 {
                var mark = Path(); mark.move(to: point(centre, r - 0.5, Double(tick) / 10)); mark.addLine(to: point(centre, r - 3, Double(tick) / 10))
                context.stroke(mark, with: .color(p.textDim.opacity(tick % 5 == 0 ? 1 : 0.55)), lineWidth: tick % 5 == 0 ? 1.2 : 0.8)
            }
            context.fill(disc(r - 4, dy: 1.5), with: .color(.black.opacity(0.45)))
            context.fill(disc(r - 4), with: .color(Color(white: 0.11)))
            context.fill(disc(r - 7), with: .color(tint))
            context.fill(disc(r - 7), with: .linearGradient(Gradient(colors: [.white.opacity(0.22), .clear, .black.opacity(0.18)]), startPoint: CGPoint(x: 0, y: 6), endPoint: CGPoint(x: 0, y: size.height - 6)))
            var line = Path(); line.move(to: point(centre, 2, position)); line.addLine(to: point(centre, r - 4.5, position))
            context.stroke(line, with: .color(p.text), style: StrokeStyle(lineWidth: 1.8, lineCap: .butt))
        case .arc:
            context.stroke(arc(centre, r - 3, 0, 1), with: .color(p.track.opacity(0.75)), lineWidth: 3)
            context.stroke(arc(centre, r - 3, origin, position), with: .color(p.accent), lineWidth: 3)
            var line = Path(); line.move(to: centre); line.addLine(to: point(centre, r - 1.5, position))
            context.stroke(line, with: .color(p.text), lineWidth: 2)
        }
    }
    private var text: String { isLogarithmic && unit.isEmpty ? String(format: "%.2f", value) : Self.format(value, unit: unit, isDB: isDB) }
    static func format(_ value: Float, unit: String, isDB: Bool) -> String {
        guard value.isFinite else { return "—" }
        if isDB { return String(format: "%+.1f dB", value) }
        if unit == "Hz" { return value >= 10000 ? String(format: "%.1f kHz", value / 1000) : value >= 1000 ? String(format: "%.2f kHz", value / 1000) : String(format: value < 100 ? "%.1f Hz" : "%.0f Hz", value) }
        if unit.isEmpty { return String(format: "%.1f", value) }
        return String(format: "%.1f %@", value, unit)
    }
}

extension Notification.Name {
    /// Esc in a dialog: typed numbers are dropped before the field loses focus, which would apply them.
    static let vmCancelEditing = Notification.Name("Audiomeeter.cancelEditing")
}

/// Number that can be dragged vertically or double-clicked and typed.
struct VMValueBox: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var logarithmic = false
    var step: Double = 0.1
    var label: String
    var format: (Double) -> String
    var width: CGFloat = 72
    var ended: (() -> Void)? = nil
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    private var scale: ControlScale { ControlScale(range: range, logarithmic: logarithmic) }

    /// Accepts "2.5k", "-3 dB", "120 ms"; a trailing k multiplies by 1000.
    static func parse(_ text: String) -> Double? {
        let lowered = text.lowercased().replacingOccurrences(of: ",", with: ".")
        let digits = lowered.filter { "0123456789.-+".contains($0) }
        guard let number = Double(digits), number.isFinite else { return nil }
        return lowered.contains("k") ? number * 1000 : number
    }
    private func commit() {
        guard editing else { return }
        editing = false
        if let parsed = Self.parse(draft) { value = min(range.upperBound, max(range.lowerBound, parsed)); ended?() }
    }
    var body: some View {
        ZStack {
            if editing {
                TextField("", text: $draft).textFieldStyle(.plain).multilineTextAlignment(.center).focused($focused)
                    .onSubmit(commit).onChange(of: focused) { _, now in if !now { commit() } }
                    .onAppear { focused = true }
                    .onExitCommand { editing = false }
                    .onReceive(NotificationCenter.default.publisher(for: .vmCancelEditing)) { _ in editing = false }
            } else {
                Text(format(value)).lineLimit(1).minimumScaleFactor(0.7)
                    .overlay(DragSurface(position: scale.position(value), mode: .vertical, label: label, valueText: format(value), scrollStep: 0.01,
                                         changed: { value = min(range.upperBound, max(range.lowerBound, (scale.value($0) / step).rounded() * step)) }, ended: ended,
                                         reset: { draft = format(value); editing = true }).padding(-6))
            }
        }
        .font(VMTheme.font(11, .semibold, digits: true)).foregroundStyle(VMTheme.textPrimary)
        .padding(.horizontal, 4).frame(width: width, height: 21)
        .background(VMTheme.grooveDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(editing ? VMTheme.textAccent : VMTheme.panelBorder, lineWidth: 1))
        .help(L10n.text("上下ドラッグで変更（Shiftで微調整）、ダブルクリックで数値入力"))
    }
}
