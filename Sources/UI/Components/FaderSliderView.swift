import SwiftUI
import AppKit

/// Fader, dB scale and level meter of one channel. Input strips and buses use the same
/// block, so scales, travel and meters line up across the whole mixer.
struct FaderSection: View {
    @Binding var gainDB: Float
    let meters: MixerMeterStore
    let target: InsertTarget
    let height: CGFloat
    /// Bus strips and compact layouts are too narrow for scale numbers.
    var showsNumbers = true
    let controls: DesktopControlsPreferences
    let onMIDILearn: () -> Void
    @Environment(\.mixerLayout) private var layout
    /// 8 + 8 channels on a small screen: every point of a bus column counts.
    private var tight: Bool { !showsNumbers && layout.busWidth < 74 }
    var body: some View {
        VStack(spacing: 4) {
            HStack(alignment: .top, spacing: tight ? 1 : 3) {
                FaderSliderView(gainDB: $gainDB, height: height, scrollStep: controls.gainStep,
                                reverseTrackpadScroll: controls.reverseTrackpadScroll ?? true, reverseMouseScroll: controls.reverseMouseScroll ?? true, onMIDILearn: onMIDILearn)
                FaderScale(numbers: showsNumbers).frame(width: showsNumbers ? 20 : 7, height: height)
                LevelMeter(meters: meters, source: .channel(target)).frame(width: showsNumbers ? 18 : tight ? 13 : 15, height: height)
            }
            VMValueBox(value: Binding(get: { Double(gainDB) }, set: { gainDB = Float($0) }), range: -60...12, step: 0.1, label: L10n.text("フェーダー"),
                       format: { $0 <= -59.95 ? "−∞ dB" : String(format: "%+.1f dB", $0) }, width: tight ? 58 : 66)
        }.frame(maxWidth: .infinity)
    }
}

enum FaderTravel {
    static let minimum: Float = -60, maximum: Float = 12
    /// Half the cap height: the travel ends where the cap would leave the slot.
    static let inset: CGFloat = 12
    static func y(_ db: Float, height: CGFloat) -> CGFloat {
        let clamped = min(maximum, max(minimum, db.isFinite ? db : minimum))
        return inset + (1 - CGFloat((clamped - minimum) / (maximum - minimum))) * max(1, height - inset * 2)
    }
    static func db(_ y: CGFloat, height: CGFloat) -> Float {
        let usable = max(1, height - inset * 2)
        return minimum + (maximum - minimum) * (1 - Float(min(usable, max(0, y - inset)) / usable))
    }
}

/// Printed scale beside the fader slot.
private struct FaderScale: View {
    let numbers: Bool
    var body: some View {
        Canvas { context, size in
            for db in stride(from: Float(12), through: -60, by: -6) {
                let y = FaderTravel.y(db, height: size.height), major = [12, 0, -12, -24, -36, -48, -60].contains(Int(db))
                context.fill(Path(CGRect(x: 0, y: y - 0.5, width: major ? 5 : 3, height: 1)), with: .color(VMTheme.textSecondary.opacity(db == 0 ? 1 : major ? 0.65 : 0.35)))
                if numbers, major {
                    let label = Text(db == 0 ? "0" : db > 0 ? "\(Int(db))" : db <= -60 ? "∞" : "\(Int(-db))").font(VMTheme.font(8, .medium, digits: true)).foregroundColor(db == 0 ? VMTheme.textPrimary : VMTheme.textSecondary)
                    context.draw(label, at: CGPoint(x: 7, y: y), anchor: .leading)
                }
            }
        }.accessibilityHidden(true)
    }
}

/// Vertical fader. Double-click: 0 dB; Shift-drag: fine; right-click: MIDI Learn.
public struct FaderSliderView: View {
    @Binding public var gainDB: Float
    public let height: CGFloat
    public let scrollStep: Double
    public let reverseTrackpadScroll: Bool
    public let reverseMouseScroll: Bool
    /// Right-click "MIDI Learn" for this fader; nil hides the menu.
    let onMIDILearn: (() -> Void)?

    public init(gainDB: Binding<Float>, height: CGFloat = 180, scrollStep: Double = 1, reverseTrackpadScroll: Bool = true, reverseMouseScroll: Bool = true, onMIDILearn: (() -> Void)? = nil) {
        self._gainDB = gainDB; self.onMIDILearn = onMIDILearn; self.height = height; self.scrollStep = scrollStep
        self.reverseTrackpadScroll = reverseTrackpadScroll; self.reverseMouseScroll = reverseMouseScroll
    }
    public var body: some View {
        FaderDrawing(gain: gainDB, skin: VMTheme.skin).equatable()
            .overlay(VerticalFaderInteraction(gain: $gainDB, scrollStep: scrollStep, reverseTrackpad: reverseTrackpadScroll, reverseMouse: reverseMouseScroll, learn: onMIDILearn))
            .frame(minWidth: 34, maxWidth: 40).frame(height: height)
    }
}

/// Redrawn when the gain changes, not on every AppState change.
private struct FaderDrawing: View, Equatable {
    let gain: Float
    let skin: AppSkin
    var body: some View {
        Canvas { context, size in
            let p = VMTheme.p, x = size.width / 2, y = FaderTravel.y(gain, height: size.height)
            let slot = CGRect(x: x - 3, y: 3, width: 6, height: size.height - 6)
            context.fill(Path(roundedRect: slot, cornerRadius: p.corner == 0 ? 0 : 3), with: .color(p.track))
            context.stroke(Path(roundedRect: slot, cornerRadius: p.corner == 0 ? 0 : 3), with: .color(.black.opacity(p.isLight ? 0.35 : 0.8)), lineWidth: 1)
            let zero = FaderTravel.y(0, height: size.height)
            context.fill(Path(CGRect(x: x - 11, y: zero - 0.75, width: 22, height: 1.5)), with: .color((p.fader == .neon ? p.accent : p.textDim).opacity(0.65)))
            switch p.fader {
            case .neon:
                let cap = CGRect(x: x - 17, y: y - 11, width: 34, height: 22)
                context.fill(Path(roundedRect: cap.offsetBy(dx: 0, dy: 2), cornerRadius: 3), with: .color(.black.opacity(0.5)))
                context.fill(Path(roundedRect: cap, cornerRadius: 3), with: .linearGradient(Gradient(colors: [p.capTop, p.capBottom]), startPoint: CGPoint(x: x, y: cap.minY), endPoint: CGPoint(x: x, y: cap.maxY)))
                context.stroke(Path(roundedRect: cap, cornerRadius: 3), with: .color(.white.opacity(0.25)), lineWidth: 1)
                context.fill(Path(CGRect(x: x - 12, y: y - 1, width: 24, height: 2)), with: .color(p.capLine))
            case .cap:
                // Moulded cap: chamfered ends, concave middle, engraved black line.
                let cap = CGRect(x: x - 12, y: y - 12, width: 24, height: 24)
                context.fill(Path(roundedRect: cap.offsetBy(dx: 0, dy: 3), cornerRadius: 2), with: .color(.black.opacity(0.5)))
                context.fill(Path(roundedRect: cap, cornerRadius: 2), with: .linearGradient(Gradient(stops: [
                    .init(color: p.capTop, location: 0), .init(color: p.capTop, location: 0.2), .init(color: p.capBottom, location: 0.24),
                    .init(color: p.capBottom, location: 0.45), .init(color: p.capTop, location: 0.76), .init(color: p.capBottom, location: 0.8), .init(color: p.capBottom.opacity(0.9), location: 1)]),
                    startPoint: CGPoint(x: x, y: cap.minY), endPoint: CGPoint(x: x, y: cap.maxY)))
                context.stroke(Path(roundedRect: cap, cornerRadius: 2), with: .color(.black.opacity(0.55)), lineWidth: 0.75)
                context.fill(Path(CGRect(x: cap.minX, y: y - 0.9, width: cap.width, height: 1.8)), with: .color(p.capLine))
            case .flat:
                // Flat pointer that reads against the scale on its right.
                var pointer = Path()
                pointer.move(to: CGPoint(x: x - 13, y: y - 7)); pointer.addLine(to: CGPoint(x: x + 6, y: y - 7)); pointer.addLine(to: CGPoint(x: x + 14, y: y))
                pointer.addLine(to: CGPoint(x: x + 6, y: y + 7)); pointer.addLine(to: CGPoint(x: x - 13, y: y + 7)); pointer.closeSubpath()
                context.fill(pointer, with: .color(p.capTop))
                context.fill(Path(CGRect(x: x - 10, y: y - 0.75, width: 20, height: 1.5)), with: .color(p.capLine))
            }
        }
    }
}

private struct VerticalFaderInteraction: NSViewRepresentable {
    @Binding var gain: Float
    let scrollStep: Double
    let reverseTrackpad: Bool
    let reverseMouse: Bool
    let learn: (() -> Void)?
    func makeNSView(context: Context) -> Track { Track() }
    func updateNSView(_ view: Track, context: Context) {
        view.gain = gain; view.step = scrollStep; view.changed = { gain = $0 }; view.learn = learn
        view.reverseTrackpad = reverseTrackpad; view.reverseMouse = reverseMouse
        view.setAccessibilityValue(NSNumber(value: gain))
    }
    final class Track: NSView {
        var gain: Float = 0, step: Double = 1
        var reverseTrackpad = true, reverseMouse = true
        var changed: ((Float) -> Void)?
        var learn: (() -> Void)?
        private var grabOffset: CGFloat = 0
        private var fineStart: (y: CGFloat, gain: Float)?
        private var resetting = false
        private let clicks = ControlClicks()
        override func menu(for event: NSEvent) -> NSMenu? {
            guard learn != nil else { return nil }
            let menu = NSMenu()
            let item = menu.addItem(withTitle: L10n.text("MIDI Learn（コントローラーを割り当て）"), action: #selector(startLearn), keyEquivalent: "")
            item.target = self
            let reset = menu.addItem(withTitle: L10n.text("0 dBに戻す"), action: #selector(resetGain), keyEquivalent: "")
            reset.target = self
            return menu
        }
        @objc private func startLearn() { learn?() }
        @objc private func resetGain() { setGain(0) }
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame); setAccessibilityElement(true); setAccessibilityRole(.slider)
            setAccessibilityLabel(L10n.text("フェーダー")); setAccessibilityMinValue(-60); setAccessibilityMaxValue(12)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        private func setGain(_ value: Float) { gain = min(FaderTravel.maximum, max(FaderTravel.minimum, value)); changed?(gain) }
        private func y(_ event: NSEvent) -> CGFloat { convert(event.locationInWindow, from: nil).y }
        private func move(_ event: NSEvent) {
            let y = y(event)
            if event.modifierFlags.contains(.shift) {
                // Fine: a tenth of the travel, from wherever the cap is now.
                let start = fineStart ?? (y, gain); fineStart = start
                let perPoint = (FaderTravel.maximum - FaderTravel.minimum) / Float(max(1, bounds.height - FaderTravel.inset * 2))
                setGain((start.gain - Float(y - start.y) * perPoint * 0.1).rounded(toPlaces: 2)); return
            }
            if fineStart != nil { fineStart = nil; grabOffset = y - FaderTravel.y(gain, height: bounds.height) }
            setGain(FaderTravel.db(y - grabOffset, height: bounds.height).rounded(toPlaces: 1))
        }
        override func mouseDown(with event: NSEvent) {
            fineStart = nil
            resetting = clicks.count(event) >= 2
            if resetting { setGain(0); return }
            let y = y(event), knob = FaderTravel.y(gain, height: bounds.height)
            // Treat the area 26 points above/below the cap's centre as a grab.
            // Preserve the grab offset so a rough click does not jump the gain.
            grabOffset = abs(y - knob) <= 26 ? y - knob : 0
            move(event)
        }
        override func mouseDragged(with event: NSEvent) { clicks.drag(event); if !resetting { move(event) } }
        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty else { return }
            let delta = event.scrollingDeltaY
            guard delta != 0 else { super.scrollWheel(with: event); return }
            let ticks = event.hasPreciseScrollingDeltas ? Double(delta) / 10 : Double(delta)
            let direction: Double = (event.hasPreciseScrollingDeltas ? reverseTrackpad : reverseMouse) ? -1 : 1
            setGain(gain + Float(min(4, max(-4, ticks)) * step * direction * (event.modifierFlags.contains(.shift) ? 0.1 : 1)))
        }
        override func accessibilityPerformIncrement() -> Bool { setGain(gain + Float(step)); return true }
        override func accessibilityPerformDecrement() -> Bool { setGain(gain - Float(step)); return true }
    }
}

extension Float {
    func rounded(toPlaces places: Int) -> Float { let scale = powf(10, Float(places)); return (self * scale).rounded() / scale }
}
