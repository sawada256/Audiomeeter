import SwiftUI
import AppKit

/// Geometry shared by the EQ graph and the spectrum behind it.
struct EQPlot {
    static let insets = NSEdgeInsets(top: 12, left: 34, bottom: 18, right: 34)
    var size: CGSize
    /// Half height of the graph in dB.
    var range: Float
    var rect: CGRect { CGRect(x: Self.insets.left, y: Self.insets.top, width: max(1, size.width - Self.insets.left - Self.insets.right), height: max(1, size.height - Self.insets.top - Self.insets.bottom)) }
    func x(_ frequency: Float) -> CGFloat { rect.minX + rect.width * CGFloat(log10f(min(20000, max(20, frequency)) / 20) / 3) }
    func frequency(_ x: CGFloat) -> Float { 20 * powf(1000, Float(min(1, max(0, (x - rect.minX) / rect.width)))) }
    /// Always inside the graph, whatever the value: a point can never be lost.
    func y(_ decibels: Float) -> CGFloat { rect.midY - rect.height / 2 * CGFloat(min(range, max(-range, decibels)) / range) }
    func decibels(_ y: CGFloat) -> Float { Float(min(1, max(-1, (rect.midY - y) / (rect.height / 2)))) * range }

    /// Values as they are worth reading: 0.1 Hz steps at the bottom, 10 Hz at the top.
    static func rounded(_ frequency: Float) -> Float { frequency < 100 ? (frequency * 10).rounded() / 10 : frequency < 1000 ? frequency.rounded() : (frequency / 10).rounded() * 10 }
    static func note(_ frequency: Float) -> String {
        let semitones = 69 + 12 * log2f(frequency / 440), nearest = Int(semitones.rounded())
        let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"], cents = Int(((semitones - Float(nearest)) * 100).rounded())
        return "\(names[((nearest % 12) + 12) % 12])\(nearest / 12 - 1) \(cents >= 0 ? "+" : "−")\(abs(cents))"
    }
}

extension EQBandConfig {
    /// Height of the band's handle. Cut filters sit on their own curve at the cutoff, where
    /// the level is exactly the Q, so dragging them up and down sets the resonance.
    var handleDB: Float { usesGain ? gainDB : isCut ? 20 * log10f(max(0.01, q)) : 0 }
    var shortType: String {
        switch type {
        case .peaking: return "Bell"; case .lowShelf: return "Low Shelf"; case .highShelf: return "High Shelf"
        case .highPass: return "Low Cut"; case .lowPass: return "High Cut"; case .notch: return "Notch"
        }
    }
}

enum EQColours {
    private static let bands: [UInt32] = [0xff6b5e, 0xffa63d, 0xf2d43a, 0x8fd94c, 0x3fd1a0, 0x45c4f0, 0x6f9bff, 0xb58bff, 0xf07fd2, 0xd9a978, 0xa9c0cf, 0xe8e2d0]
    static func band(_ id: Int) -> Color { SkinPalette.hex(bands[((id % bands.count) + bands.count) % bands.count]) }
    /// The display glass is dark in every skin, so these need no variants.
    static func layer(_ layer: EQLayer) -> Color {
        switch layer { case .stereo: return SkinPalette.hex(0xeef2f5); case .mid: return SkinPalette.hex(0xffbf47); case .side: return SkinPalette.hex(0x5fd0e8) }
    }
}

/// The editing surface. One AppKit view: a drag redraws this view alone, at the display's
/// rate, while the mixer and the rest of the dialog stay as they are.
struct EQGraph: NSViewRepresentable {
    @ObservedObject var editor: EQEditor
    var sampleRate: Float
    var range: Float
    var skin: AppSkin
    func makeNSView(context: Context) -> GraphView { GraphView(editor: editor) }
    func updateNSView(_ view: GraphView, context: Context) {
        view.editor = editor; view.sampleRate = sampleRate
        if view.range != range || view.skin != skin { view.range = range; view.skin = skin }
        view.needsDisplay = true
        view.setAccessibilityValue(L10n.text("{0}バンド", [String(editor.bands.count)]))
    }
    static func dismantleNSView(_ view: GraphView, coordinator: ()) { view.finishScroll() }

    final class GraphView: NSView {
        var editor: EQEditor
        var sampleRate: Float = 48000
        var range: Float = 12
        var skin = VMTheme.skin
        private var plot: EQPlot { EQPlot(size: bounds.size, range: range) }
        private var hovered: Int?
        private var cursor: NSPoint?
        private struct Drag { var index: Int; var origin: NSPoint; var handle: NSPoint; var q: Float; var gain: Float; var fine: Bool; var width: Bool; var moved = false; var axis: Int? }
        private var drag: Drag?
        private var tracking: NSTrackingArea?
        private var scrollEnd: DispatchWorkItem?

        init(editor: EQEditor) {
            self.editor = editor
            super.init(frame: .zero)
            wantsLayer = true; layerContentsRedrawPolicy = .onSetNeedsDisplay
            setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel(L10n.text("EQグラフ"))
        }
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }
        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var focusRingType: NSFocusRingType { get { .none } set {} }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area); tracking = area
        }

        // MARK: Mouse

        private let clicks = ControlClicks()
        private func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }
        private func handle(_ band: EQBandConfig) -> NSPoint { NSPoint(x: plot.x(band.freqHz), y: plot.y(band.handleDB)) }
        /// Nearest handle; the selected one wins where several lie on top of each other.
        private func hit(_ point: NSPoint) -> Int? {
            var best: (index: Int, distance: CGFloat)?
            for (index, band) in editor.bands.enumerated() {
                let position = handle(band)
                var distance = hypot(position.x - point.x, position.y - point.y)
                guard distance < 15 else { continue }
                if index == editor.selection { distance -= 6 }
                if best == nil || distance < best!.distance { best = (index, distance) }
            }
            return best?.index
        }
        override func mouseMoved(with event: NSEvent) { cursor = point(event); hovered = hit(cursor!); needsDisplay = true }
        override func mouseExited(with event: NSEvent) { cursor = nil; hovered = nil; needsDisplay = true }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self); finishScroll()
            let location = point(event), double = clicks.count(event) == 2
            guard let index = hit(location) else {
                if double, plot.rect.insetBy(dx: -4, dy: -8).contains(location) {
                    editor.add(frequency: EQPlot.rounded(plot.frequency(location.x)), gain: (plot.decibels(location.y) * 10).rounded() / 10)
                    beginDrag(location, event) // The new point follows the mouse at once.
                } else { editor.selection = nil }
                needsDisplay = true; return
            }
            editor.selection = index
            if double {
                editor.editBand(index) { band in if band.usesGain { band.gainDB = 0 } else { band.q = band.type == .notch ? 4 : 0.707 } }
                editor.commit(); drag = nil; needsDisplay = true; return
            }
            beginDrag(location, event)
        }
        private func beginDrag(_ location: NSPoint, _ event: NSEvent) {
            guard let index = editor.selection, let band = editor.selectedBand else { return }
            drag = Drag(index: index, origin: location, handle: handle(band), q: band.q, gain: band.gainDB, fine: event.modifierFlags.contains(.shift), width: event.modifierFlags.contains(.option))
        }
        override func mouseDragged(with event: NSEvent) {
            clicks.drag(event)
            guard var drag, editor.bands.indices.contains(drag.index) else { return }
            let location = point(event); cursor = location
            if !drag.moved, hypot(location.x - drag.origin.x, location.y - drag.origin.y) < 2 { return }
            let fine = event.modifierFlags.contains(.shift), width = event.modifierFlags.contains(.option)
            if fine != drag.fine || width != drag.width {
                // Changing the mode mid-drag continues from here instead of jumping.
                beginDrag(location, event); self.drag?.moved = true; return
            }
            drag.moved = true
            let dx = location.x - drag.origin.x, dy = location.y - drag.origin.y, speed: CGFloat = fine ? 0.1 : 1
            let band = editor.bands[drag.index]
            // Command keeps to the axis the drag started along.
            var move = (x: dx * speed, y: dy * speed)
            if event.modifierFlags.contains(.command) {
                if drag.axis == nil, max(abs(dx), abs(dy)) > 5 { drag.axis = abs(dx) > abs(dy) ? 0 : 1 }
                if drag.axis == 0 { move.y = 0 } else if drag.axis == 1 { move.x = 0 }
            } else { drag.axis = nil }
            self.drag = drag
            let target = NSPoint(x: drag.handle.x + move.x, y: drag.handle.y + move.y), plot = plot
            editor.editBand(drag.index) { next in
                if width { next.q = drag.q * powf(2, Float(-move.y / 45)); return }
                next.freqHz = EQPlot.rounded(plot.frequency(target.x))
                let level = plot.decibels(target.y)
                if band.usesGain {
                    // A gain outside the visible range stays until the point is really moved up or down.
                    if move.y != 0 { next.gainDB = abs(level) < 0.15 ? 0 : (level * 10).rounded() / 10 }
                } else if band.isCut { next.q = powf(10, level / 20) } else { next.q = drag.q * powf(2, Float(-move.y / 45)) }
            }
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) { drag = nil; editor.commit(); hovered = hit(point(event)); needsDisplay = true }
        override func rightMouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self); finishScroll()
            let location = point(event)
            guard let index = hit(location) else {
                let menu = NSMenu(), frequency = EQPlot.rounded(plot.frequency(location.x)), gain = (plot.decibels(location.y) * 10).rounded() / 10
                for type in FilterType.allCases {
                    let sample = EQBandConfig(id: 0, type: type, freqHz: 1000)
                    menu.addItem(ActionItem(L10n.text("{0} を追加", [sample.shortType]), enabled: editor.canAdd) { [editor] in editor.add(type: type, frequency: frequency, gain: sample.usesGain ? gain : 0); editor.commit() })
                }
                NSMenu.popUpContextMenu(menu, with: event, for: self); return
            }
            editor.selection = index; needsDisplay = true
            let band = editor.bands[index], menu = NSMenu()
            menu.addItem(ActionItem(band.isEnabled ? L10n.text("バンドをOFF") : L10n.text("バンドをON")) { [editor] in editor.editBand(index) { $0.isEnabled.toggle() }; editor.commit() })
            menu.addItem(.separator())
            for type in FilterType.allCases { menu.addItem(ActionItem(EQBandConfig(id: 0, type: type, freqHz: 1000).shortType, on: type == band.type) { [editor] in editor.setType(type, index) }) }
            if band.isCut {
                menu.addItem(.separator())
                for slope in 1...EQSection.perBand { menu.addItem(ActionItem("\(slope * 12) dB/oct", on: band.sections == slope) { [editor] in editor.editBand(index) { $0.slope = slope }; editor.commit() }) }
            }
            menu.addItem(.separator())
            menu.addItem(ActionItem(L10n.text("バンドを削除")) { [editor] in editor.remove(index) })
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
        private final class ActionItem: NSMenuItem {
            private let run: () -> Void
            init(_ title: String, on: Bool = false, enabled: Bool = true, run: @escaping () -> Void) {
                self.run = run; super.init(title: title, action: enabled ? #selector(chosen) : nil, keyEquivalent: ""); target = enabled ? self : nil; state = on ? .on : .off
            }
            required init(coder: NSCoder) { fatalError() }
            @objc private func chosen() { run() }
        }

        /// Wheel and pinch set the width (Q) of the point under the mouse, or the selected one.
        private func widen(_ octaves: Float) {
            guard octaves != 0, let index = drag?.index ?? hovered ?? editor.selection, editor.bands.indices.contains(index) else { return }
            if editor.selection != index { editor.selection = index }
            editor.editBand(index) { $0.q *= powf(2, octaves) }
            needsDisplay = true
            guard drag == nil else { return }
            scrollEnd?.cancel()
            let end = DispatchWorkItem { [weak self] in self?.finishScroll() }
            scrollEnd = end; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: end)
        }
        func finishScroll() { if scrollEnd != nil { scrollEnd?.cancel(); scrollEnd = nil; editor.commit() } }
        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty else { return }
            let step = event.hasPreciseScrollingDeltas ? Float(event.scrollingDeltaY) / 60 : max(-3, min(3, Float(event.scrollingDeltaY))) / 5
            widen(step * (event.modifierFlags.contains(.shift) ? 0.2 : 1))
        }
        override func magnify(with event: NSEvent) { widen(-Float(event.magnification) * 2) }

        override func keyDown(with event: NSEvent) {
            guard let index = editor.selection else { super.keyDown(with: event); return }
            let fine: Float = event.modifierFlags.contains(.shift) ? 0.2 : 1
            switch event.keyCode {
            case 51, 117: editor.remove(index)
            case 123, 124: editor.editBand(index) { $0.freqHz *= powf(2, (event.keyCode == 124 ? 1 : -1) * fine / 24) }
            case 125, 126: editor.editBand(index) { band in
                let up: Float = event.keyCode == 126 ? 1 : -1
                if band.usesGain { band.gainDB = ((band.gainDB + up * 0.5 * fine) * 10).rounded() / 10 } else { band.q *= powf(2, up * fine / 8) }
            }
            case 48:
                let count = editor.bands.count; if count > 0 { editor.selection = (index + (event.modifierFlags.contains(.shift) ? count - 1 : 1)) % count }
            default: super.keyDown(with: event); return
            }
            needsDisplay = true
        }
        override func keyUp(with event: NSEvent) { editor.commit() }

        // MARK: Drawing

        private func text(_ string: String, _ colour: NSColor, size: CGFloat = 9, at point: NSPoint, align: CGFloat = 0.5) {
            let line = NSAttributedString(string: string, attributes: [.font: VMTheme.nsDigits(size), .foregroundColor: colour])
            let width = line.size()
            line.draw(at: NSPoint(x: min(bounds.width - width.width - 2, max(2, point.x - width.width * align)), y: point.y - width.height / 2))
        }
        private func curve(_ response: [Float], in rect: CGRect) -> NSBezierPath {
            let path = NSBezierPath()
            for (index, value) in response.enumerated() {
                let point = NSPoint(x: rect.minX + rect.width * CGFloat(index) / CGFloat(response.count - 1), y: rect.midY - rect.height / 2 * CGFloat(max(-range * 1.6, min(range * 1.6, value)) / range))
                if index == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.lineJoinStyle = .round
            return path
        }
        override func draw(_ dirty: NSRect) {
            let plot = plot, rect = plot.rect, grid = NSColor(theme: VMTheme.displayGrid), label = NSColor(theme: VMTheme.displayText)
            // Grid
            for frequency: Float in [20, 30, 40, 50, 60, 70, 80, 90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 20000] {
                let decade = [20, 100, 1000, 10000, 20000].contains(frequency)
                grid.withAlphaComponent(grid.alphaComponent * (decade ? 1.5 : 0.55)).setFill()
                NSRect(x: plot.x(frequency).rounded() - 0.5, y: rect.minY, width: 1, height: rect.height).fill()
            }
            for frequency: Float in [20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000] { text(frequency >= 1000 ? "\(Int(frequency / 1000))k" : "\(Int(frequency))", label, at: NSPoint(x: plot.x(frequency), y: bounds.height - 9)) }
            let step: Float = range > 12 ? 6 : range > 6 ? 3 : 2
            var level = -range
            while level <= range {
                let zero = abs(level) < 0.01
                (zero ? label.withAlphaComponent(0.55) : grid).setFill()
                NSRect(x: rect.minX, y: plot.y(level).rounded() - 0.5, width: rect.width, height: 1).fill()
                text(zero ? "0" : String(format: "%+.0f", level), label, at: NSPoint(x: rect.minX - 6, y: plot.y(level)), align: 1)
                level += step
            }
            guard let context = NSGraphicsContext.current else { return }
            let on = editor.config.isEnabled && !editor.comparing, points = max(201, Int(rect.width / 2))
            context.saveGraphicsState(); NSBezierPath(rect: rect).addClip()
            // The other layers stay visible behind the one being edited.
            for layer in EQLayer.allCases where layer != editor.layer && editor.config.isActive(layer) {
                NSColor(theme: EQColours.layer(layer)).withAlphaComponent(on ? 0.42 : 0.2).setStroke()
                let path = curve(ParametricEQ.responseCurve(editor.config[layer], sampleRate: sampleRate, points: points), in: rect); path.lineWidth = 1.2; path.stroke()
            }
            let bands = editor.bands, colour = NSColor(theme: EQColours.layer(editor.layer))
            func fill(_ path: NSBezierPath, _ colour: NSColor) {
                let area = path.copy() as! NSBezierPath
                area.line(to: NSPoint(x: rect.maxX, y: rect.midY)); area.line(to: NSPoint(x: rect.minX, y: rect.midY)); area.close(); colour.setFill(); area.fill()
            }
            if let index = editor.selection ?? hovered, bands.indices.contains(index), !bands[index].isNeutral {
                fill(curve(ParametricEQ.responseCurve([bands[index]], sampleRate: sampleRate, points: points), in: rect), NSColor(theme: EQColours.band(bands[index].id)).withAlphaComponent(on ? 0.22 : 0.1))
            }
            let sum = curve(ParametricEQ.responseCurve(bands, sampleRate: sampleRate, points: points), in: rect)
            fill(sum, colour.withAlphaComponent(on ? 0.09 : 0.03))
            colour.withAlphaComponent(on ? 1 : 0.35).setStroke(); sum.lineWidth = 2; sum.stroke()
            context.restoreGraphicsState()

            // Handles, selected one on top.
            for index in bands.indices.filter({ $0 != editor.selection }) + (editor.selection.map { [$0] } ?? []) where bands.indices.contains(index) {
                let band = bands[index], centre = handle(band), selected = index == editor.selection, radius: CGFloat = selected ? 9 : index == hovered ? 8.5 : 7.5
                let tint = NSColor(theme: EQColours.band(band.id)), disc = NSBezierPath(ovalIn: NSRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
                if selected { let halo = NSBezierPath(ovalIn: NSRect(x: centre.x - 13, y: centre.y - 13, width: 26, height: 26)); tint.withAlphaComponent(0.28).setFill(); halo.fill() }
                (band.isEnabled ? tint : NSColor(theme: VMTheme.display)).setFill(); disc.fill()
                (selected ? NSColor.white : band.isEnabled ? NSColor.black.withAlphaComponent(0.45) : tint).setStroke(); disc.lineWidth = selected ? 1.8 : 1.2; disc.stroke()
                text("\(index + 1)", band.isEnabled ? .black : tint, at: centre)
            }
            // Read-out: the band being changed, or the frequency under the mouse.
            var readout: String?
            if let index = drag?.index ?? hovered, bands.indices.contains(index) {
                let band = bands[index]
                readout = "\(index + 1)  \(RotaryKnobView.format(band.freqHz, unit: "Hz", isDB: false))  \(EQPlot.note(band.freqHz))" + (band.usesGain ? String(format: "  %+.1f dB", band.gainDB) : "") + String(format: "  Q %.2f", band.q)
            } else if let cursor, rect.contains(cursor) {
                let frequency = plot.frequency(cursor.x)
                readout = "\(RotaryKnobView.format(frequency, unit: "Hz", isDB: false))  \(EQPlot.note(frequency))" + String(format: "  %+.1f dB", ParametricEQ.responseDB(bands, frequency: frequency, sampleRate: sampleRate))
            }
            if let readout { text(readout, NSColor(theme: EQColours.layer(.stereo)), size: 10.5, at: NSPoint(x: rect.maxX - 6, y: rect.minY + 10), align: 1) }
        }
    }
}
