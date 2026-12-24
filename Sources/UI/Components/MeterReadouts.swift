import SwiftUI
import AppKit

/// Runs one analysis session and hands each frame to the views that show a part of it.
/// SwiftUI is not involved per frame.
@MainActor final class MeterFeed {
    private let views = NSHashTable<ReadoutView>.weakObjects()
    private(set) var session: BusAnalysisSession?
    private(set) var latest: BusAnalysisFrame?
    let spectrum = SpectrumModel()
    private var spectrumToken = 0

    func start(_ analyzer: BusAnalyzer, bus: BusID, configuration: BusAnalysisConfiguration) {
        spectrumToken = spectrum.frames.invalidate()
        session = analyzer.start(bus: bus, configuration: configuration) { [weak self] frame in self?.receive(frame) }
    }
    func stop() { session?.stop(); session = nil }
    func add(_ view: ReadoutView) { views.add(view); if let latest { view.accept(latest) } }
    private func receive(_ frame: BusAnalysisFrame) {
        latest = frame
        for view in views.allObjects { view.accept(frame) }
        if let bins = frame.spectrum { spectrum.frames.publish(bins, generation: spectrumToken) }
    }
}

/// Base of the drawn meters: dark display, palette colours and text in the skin's type.
class ReadoutView: NSView {
    var skin = AppSkin.console { didSet { if skin != oldValue { needsDisplay = true } } }
    func accept(_ frame: BusAnalysisFrame) {}
    /// Spoken name and current reading.
    var name: String { "" }
    var summary: String { "" }
    var reset: (() -> Void)?
    override func mouseDown(with event: NSEvent) { reset?() }
    override func accessibilityLabel() -> String? { name }
    override func accessibilityValue() -> Any? { summary }
    override func accessibilityPerformPress() -> Bool { guard let reset else { return false }; reset(); return true }
    override var isOpaque: Bool { true }
    override required init(frame: NSRect) { super.init(frame: frame); setAccessibilityElement(true); setAccessibilityRole(.staticText); wantsLayer = true; layerContentsRedrawPolicy = .onSetNeedsDisplay }
    required init?(coder: NSCoder) { fatalError() }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); needsDisplay = true }

    var ink: NSColor { NSColor(theme: VMTheme.displayText) }
    var bright: NSColor { NSColor(srgbRed: 0.94, green: 0.94, blue: 0.92, alpha: 1) }
    var grid: NSColor { NSColor(theme: VMTheme.displayGrid) }
    var low: NSColor { NSColor(theme: VMTheme.vuGreen) }
    var mid: NSColor { NSColor(theme: VMTheme.vuYellow) }
    var high: NSColor { NSColor(theme: VMTheme.vuRed) }
    func fill(_ rect: CGRect, _ colour: NSColor) { colour.setFill(); rect.fill(using: .sourceOver) }
    enum Align { case left, centre, right }
    @discardableResult func text(_ string: String, _ size: CGFloat, _ weight: NSFont.Weight = .medium, _ colour: NSColor? = nil, x: CGFloat, y: CGFloat, align: Align = .left, digits: Bool = false) -> CGFloat {
        let line = NSAttributedString(string: string, attributes: [.font: digits ? VMTheme.nsDigits(size, weight) : VMTheme.nsFont(size, weight), .foregroundColor: colour ?? ink]), box = line.size()
        line.draw(at: CGPoint(x: align == .left ? x : align == .right ? x - box.width : x - box.width / 2, y: y - box.height / 2))
        return box.width
    }
    static func number(_ value: Float, digits: Int = 1) -> String { value <= -99 || !value.isFinite ? "−∞" : String(format: "%.\(digits)f", value).replacingOccurrences(of: "-", with: "−") }
}

struct Readout<Meter: ReadoutView>: NSViewRepresentable {
    let feed: MeterFeed
    let skin: AppSkin
    var configure: (Meter) -> Void = { _ in }
    func makeNSView(context: Context) -> Meter { let view = Meter(frame: .zero); view.skin = skin; configure(view); feed.add(view); return view }
    func updateNSView(_ view: Meter, context: Context) { view.skin = skin; configure(view) }
}

// MARK: - Levels

/// Large stereo peak + RMS meter with its scale. Click: clears maxima and clip counters.
final class LevelReadout: ReadoutView {
    private var reading = ScaledMeterReading()
    override var name: String { L10n.text("レベル") }
    override var summary: String { "L \(Self.number(reading.left.peakDB)) / \(Self.number(reading.left.rmsDB)) dBFS, R \(Self.number(reading.right.peakDB)) / \(Self.number(reading.right.rmsDB)) dBFS (Peak / RMS)" }
    override func accept(_ frame: BusAnalysisFrame) { if let next = frame.levels, next != reading { reading = next; needsDisplay = true } }

    /// IEC 60268-18 style scale: the top 20 dB get half the height.
    static func fraction(_ db: Float) -> CGFloat {
        let table: [(Float, CGFloat)] = [(-60, 0), (-50, 0.075), (-40, 0.15), (-30, 0.30), (-20, 0.50), (3, 1.075)]
        guard db > -60 else { return 0 }
        for index in 1..<table.count where db <= table[index].0 {
            let (a, b) = (table[index - 1], table[index])
            return (a.1 + (b.1 - a.1) * CGFloat((db - a.0) / (b.0 - a.0))) / 1.075
        }
        return 1
    }
    override func draw(_ dirty: NSRect) {
        fill(bounds, NSColor(theme: VMTheme.display))
        let area = CGRect(x: 0, y: 34, width: bounds.width, height: max(20, bounds.height - 34 - 34)), centre = bounds.midX
        func y(_ db: Float) -> CGFloat { area.minY + Self.fraction(db) * area.height }
        let bar = min(44, (bounds.width - 58) / 2), leftX = centre - 17 - bar, rightX = centre + 17
        var lastLabel = CGFloat.infinity
        for db in [3, 0, -3, -6, -9, -12, -15, -18, -20, -24, -30, -40, -50, -60] as [Float] {
            let major = [0, -6, -12, -20, -30, -40, -50, -60].contains(db)
            fill(CGRect(x: leftX, y: y(db), width: rightX + bar - leftX, height: 0.5), grid)
            let labelY = min(area.maxY - 4, max(area.minY + 4, y(db)))
            if major, lastLabel - labelY >= 10 { lastLabel = labelY; text(db == 0 ? "0" : "\(Int(-db))", 9, .medium, db == 0 ? bright : ink, x: centre, y: labelY, align: .centre, digits: true) }
        }
        for (channel, x, name) in [(reading.left, leftX, "L"), (reading.right, rightX, "R")] {
            fill(CGRect(x: x, y: area.minY, width: bar, height: area.height), NSColor(theme: VMTheme.vuBackground))
            func column(_ db: Float, _ rect: (CGFloat, CGFloat) -> CGRect, _ alpha: CGFloat) {
                let top = Self.fraction(db)
                for (from, to, colour) in [(Float(-60), Float(-12), low), (-12, -1, mid), (-1, 3, high)] {
                    let a = Self.fraction(from), b = min(top, Self.fraction(to))
                    if b > a { fill(rect(area.minY + a * area.height, (b - a) * area.height), colour.withAlphaComponent(alpha)) }
                }
            }
            column(channel.peakDB, { CGRect(x: x, y: $0, width: bar, height: $1) }, 0.42)
            column(channel.rmsDB, { CGRect(x: x + bar * 0.2, y: $0, width: bar * 0.6, height: $1) }, 1)
            if channel.holdDB > -60 { fill(CGRect(x: x, y: y(channel.holdDB) - 1, width: bar, height: 2), channel.holdDB > -0.1 ? high : bright) }
            let clipped = channel.clips > 0, middle = x + bar / 2
            if clipped { fill(CGRect(x: x, y: area.maxY + 18, width: bar, height: 14), high); text("\(min(999, channel.clips))", 9, .bold, .white, x: middle, y: area.maxY + 25, align: .centre, digits: true) }
            else { text(name, 10, .bold, x: middle, y: area.maxY + 25, align: .centre) }
            text(Self.number(channel.maximumDB), 11, .semibold, channel.maximumDB > -0.1 ? high : bright, x: middle, y: area.maxY + 9, align: .centre, digits: true)
            text(Self.number(channel.rmsDB), 11, .semibold, bright, x: middle, y: 24, align: .centre, digits: true)
        }
        text("PK", 8, .semibold, x: centre, y: area.maxY + 9, align: .centre); text("RMS", 8, .semibold, x: centre, y: 24, align: .centre)
        text("dBFS", 8, .medium, x: centre, y: 9, align: .centre)
    }
}

// MARK: - Loudness

final class LoudnessReadout: ReadoutView {
    var target: Float = -14 { didSet { if target != oldValue { needsDisplay = true } } }
    private var reading = LoudnessReading(), shown = LoudnessReading()
    private var lastText = 0.0
    private var history: [(time: Double, value: Float)] = []
    private static let historySeconds = 60.0
    override func accept(_ frame: BusAnalysisFrame) {
        guard let next = frame.loudness else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if next.measuredSeconds < reading.measuredSeconds { history = [] } // Reset.
        reading = next
        // Digits that change 60 times a second cannot be read.
        if now - lastText > 0.12 || next.measuredSeconds == 0 { shown = next; lastText = now }
        if !next.isPaused, now - (history.last?.time ?? 0) > 0.2 {
            history.append((now, next.shortTerm))
            history.removeAll { now - $0.time > Self.historySeconds }
        }
        needsDisplay = true
    }
    override func draw(_ dirty: NSRect) {
        fill(bounds, NSColor(theme: VMTheme.display))
        let w = bounds.width, top = bounds.maxY, accent = NSColor(theme: VMTheme.textAccent == VMTheme.textPrimary ? VMTheme.on : VMTheme.p.isLight ? VMTheme.on : VMTheme.textAccent)
        // Integrated: the number people deliver by.
        let peak = max(shown.maximumTruePeak.x, shown.maximumTruePeak.y)
        text("INTEGRATED", 9, .bold, x: 12, y: top - 14)
        text(shown.integrated.map { Self.number($0) } ?? "—", 32, .semibold, bright, x: 12, y: top - 41, digits: true)
        text("LUFS", 9, .medium, x: 12, y: top - 66)
        if let integrated = shown.integrated {
            let offset = integrated - target
            text(String(format: "%+.1f LU", offset).replacingOccurrences(of: "-", with: "−"), 11, .semibold, abs(offset) <= 0.5 ? low : offset > 0 ? high : mid, x: 40, y: top - 66, digits: true)
        }
        let columns: [(String, String, NSColor)] = [
            ("MOMENTARY", Self.number(shown.momentary), bright), ("SHORT-TERM", Self.number(shown.shortTerm), bright),
            ("RANGE (LRA)", shown.range.map { Self.number($0) + " LU" } ?? "—", bright), ("TRUE PEAK", Self.number(peak) + " dBTP", peak > -1 ? high : bright)]
        let origin = w * 0.40, step = (w - origin - 10) / 2
        for (index, item) in columns.enumerated() {
            let x = origin + CGFloat(index % 2) * step, y = top - 14 - CGFloat(index / 2) * 35
            text(item.0, 8.5, .bold, x: x, y: y); text(item.1, 14, .semibold, item.2, x: x, y: y - 16, digits: true)
        }
        // Momentary and short-term against the target, -18 ... +9 LU.
        let left: CGFloat = 26, width = w - left - 12
        func x(_ lufs: Float) -> CGFloat { left + CGFloat(min(1, max(0, (lufs - target + 18) / 27))) * width }
        var y = top - 96
        for (name, value) in [("M", reading.momentary), ("S", reading.shortTerm)] {
            text(name, 9, .bold, x: 12, y: y + 4)
            fill(CGRect(x: left, y: y, width: width, height: 8), NSColor(theme: VMTheme.vuBackground))
            for (from, to, colour) in [(target - 18, target - 1, mid), (target - 1, target + 1, low), (target + 1, target + 9, high)] where value > from {
                fill(CGRect(x: x(from), y: y, width: x(min(value, to)) - x(from), height: 8), colour)
            }
            y -= 12
        }
        for offset in stride(from: Float(-18), through: 9, by: width < 225 ? 6 : 3) { text(offset == 0 ? "0" : String(format: "%+.0f", offset).replacingOccurrences(of: "-", with: "−"), 8, .medium, offset == 0 ? bright : ink, x: x(target + offset), y: y + 4, align: .centre, digits: true) }
        fill(CGRect(x: x(target) - 0.5, y: y + 10, width: 1, height: 24), bright)
        // Short-term over the last minute.
        let plot = CGRect(x: left, y: 8, width: width, height: max(0, y - 16))
        guard plot.height > 24 else { return }
        fill(plot, NSColor(theme: VMTheme.vuBackground))
        func py(_ lufs: Float) -> CGFloat { plot.minY + CGFloat(min(1, max(0, (lufs - target + 18) / 27))) * plot.height }
        for offset in [Float(-12), -6, 0, 6] {
            fill(CGRect(x: plot.minX, y: py(target + offset), width: plot.width, height: offset == 0 ? 1 : 0.5), offset == 0 ? bright.withAlphaComponent(0.55) : grid)
            text(offset == 0 ? "0" : String(format: "%+.0f", offset).replacingOccurrences(of: "-", with: "−"), 7.5, x: plot.minX - 4, y: py(target + offset), align: .right, digits: true)
        }
        text("−60 s", 7.5, x: plot.minX + 4, y: plot.minY + 7)
        if let now = history.last?.time {
            let path = NSBezierPath()
            for (index, item) in history.enumerated() {
                let point = CGPoint(x: plot.maxX - CGFloat((now - item.time) / Self.historySeconds) * plot.width, y: py(item.value))
                if index == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.lineWidth = 1.4; accent.setStroke(); path.stroke()
        }
    }
}

// MARK: - Stereo image

/// Vectorscope with correlation, balance and width underneath.
final class StereoReadout: ReadoutView {
    var mode = StereoImageConfiguration.ScopeMode.polarLevel { didSet { if mode != oldValue { trail = []; needsDisplay = true } } }
    private var reading = StereoImageReading()
    /// Earlier point clouds, fading like the phosphor of a scope.
    private var trail: [[SIMD2<Float>]] = []
    override func accept(_ frame: BusAnalysisFrame) {
        guard let next = frame.stereo else { return }
        reading = next
        if !next.points.isEmpty { trail.append(next.points); if trail.count > 4 { trail.removeFirst() } } else { trail = [] }
        needsDisplay = true
    }
    override func draw(_ dirty: NSRect) {
        fill(bounds, NSColor(theme: VMTheme.display))
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let footer: CGFloat = 66, area = CGRect(x: 8, y: footer, width: bounds.width - 16, height: max(20, bounds.height - footer - 6))
        let half = mode == .polarLevel || mode == .polarSample
        let radius = half ? min(area.width / 2 - 4, area.height - 18) : min(area.width, area.height) / 2 - 6
        let centre = CGPoint(x: area.midX, y: half ? area.minY + max(6, (area.height - 12 - radius) / 2) : area.midY)
        func at(_ degrees: CGFloat, _ distance: CGFloat) -> CGPoint { CGPoint(x: centre.x + cos(degrees * .pi / 180) * distance, y: centre.y + sin(degrees * .pi / 180) * distance) }
        // Graticule: L and R lie at 45 degrees; beyond them the channels are out of phase.
        grid.withAlphaComponent(max(0.16, grid.alphaComponent)).setStroke()
        for scale in half ? [CGFloat(0.33), 0.66, 1] : [CGFloat(1)] {
            let ring = NSBezierPath(); ring.appendArc(withCenter: centre, radius: radius * scale, startAngle: 0, endAngle: half ? 180 : 360); ring.lineWidth = scale == 1 ? 1 : 0.6; ring.stroke()
        }
        let lissajous = mode == .lissajous
        for angle in (half ? [0, 45, 90, 135, 180] : [0, 45, 90, 135, 180, 225, 270, 315]) as [CGFloat] {
            let ray = NSBezierPath(); ray.move(to: centre); ray.line(to: at(angle, radius)); ray.lineWidth = 0.6; ray.stroke()
        }
        if lissajous {
            text("R", 9, .bold, x: at(90, radius).x + 5, y: at(90, radius).y - 7); text("L", 9, .bold, x: at(0, radius).x - 5, y: centre.y + 8, align: .right)
        } else {
            text("L", 10, .bold, x: at(135, radius).x - 7, y: at(135, radius).y + 5, align: .centre); text("R", 10, .bold, x: at(45, radius).x + 7, y: at(45, radius).y + 5, align: .centre)
            text("M", 9, .bold, x: centre.x + 4, y: at(90, radius).y + (half ? 7 : -8)); text("S", 9, .bold, x: at(180, radius).x + (half ? 4 : 3), y: centre.y + 7)
        }
        let trace = NSColor(theme: VMTheme.vuGreen)
        if mode == .polarLevel {
            guard reading.polarLevels.count > 1 else { return footerRow(footer) }
            let path = NSBezierPath(), last = CGFloat(reading.polarLevels.count - 1)
            path.move(to: centre)
            for (index, level) in reading.polarLevels.enumerated() { path.line(to: at(180 - 180 * CGFloat(index) / last, radius * CGFloat(min(1, max(0, level))))) }
            path.close()
            trace.withAlphaComponent(0.30).setFill(); path.fill(); trace.setStroke(); path.lineWidth = 1.2; path.lineJoinStyle = .round; path.stroke()
        } else {
            let dot: CGFloat = 1.3
            for (index, points) in trail.enumerated() {
                context.setFillColor(trace.withAlphaComponent([0.12, 0.22, 0.4, 0.85][index + 4 - trail.count]).cgColor)
                context.fill(points.map { CGRect(x: centre.x + CGFloat($0.x) * radius - dot / 2, y: centre.y + CGFloat($0.y) * radius - dot / 2, width: dot, height: dot) })
            }
        }
        footerRow(footer)
    }
    private func footerRow(_ height: CGFloat) {
        // The bar starts at 0: how far it reaches, and on which side, is the correlation.
        let left: CGFloat = 12, width = bounds.width - 24, y = height - 24
        text(L10n.text("位相相関"), 9, .bold, x: left, y: y + 16)
        text(String(format: "%+.2f", reading.correlation).replacingOccurrences(of: "-", with: "−"), 11, .semibold, reading.correlation < -0.05 ? high : bright, x: left + width, y: y + 16, align: .right, digits: true)
        fill(CGRect(x: left, y: y, width: width, height: 8), NSColor(theme: VMTheme.vuBackground))
        let zero = left + width / 2, end = zero + CGFloat(reading.correlation) * width / 2
        fill(CGRect(x: min(zero, end), y: y, width: max(1.5, abs(end - zero)), height: 8), reading.correlation < 0 ? high : low)
        if let bands = reading.bands {
            for (index, value) in [bands.low, bands.mid, bands.high].enumerated() {
                let x = zero + CGFloat(value) * width / 2
                fill(CGRect(x: x - 1, y: y - 1.5, width: 2, height: 11), bright.withAlphaComponent([0.95, 0.7, 0.45][index]))
            }
        }
        for (label, x, align) in [("−1", left, Align.left), ("0", zero, .centre), ("+1", left + width, .right)] { text(label, 8, x: x, y: y - 7, align: align, digits: true) }
        let balance = abs(reading.balanceDB) < 0.05 || reading.midDB <= -99 ? "C" : String(format: "%@ %.1f dB", reading.balanceDB < 0 ? "L" : "R", min(99, abs(reading.balanceDB)))
        text(L10n.text("バランス"), 9, .bold, x: left, y: 9); text(balance, 10, .semibold, bright, x: left + 48, y: 9, digits: true)
        text(L10n.text("幅"), 9, .bold, x: left + width - 34, y: 9, align: .right); text("\(Int((reading.width * 100).rounded()))%", 10, .semibold, bright, x: left + width, y: 9, align: .right, digits: true)
    }
}

// MARK: - Tempo, key and tuner

/// One row: tempo, key with the notes it is based on, and a tuner. Click: starts afresh.
final class MusicReadout: ReadoutView {
    private var reading = MusicReading()
    override var name: String { L10n.text("テンポ・キー・チューナー") }
    override var summary: String {
        var parts = [reading.tempo.map { String(format: "%.1f BPM", $0) } ?? "BPM —"]
        parts.append(reading.key.map { MusicReading.noteNames[$0] + (reading.isMinor ? " min" : " maj") } ?? "KEY —")
        if let pitch = reading.pitch { let note = MusicReading.note(pitch); parts.append("\(MusicReading.noteNames[note.pitchClass])\(note.octave) \(String(format: "%+.0f ct", note.cents))") }
        return parts.joined(separator: ", ")
    }
    override func accept(_ frame: BusAnalysisFrame) { if let next = frame.music, next != reading { reading = next; needsDisplay = true } }

    override func draw(_ dirty: NSRect) {
        fill(bounds, NSColor(theme: VMTheme.display))
        let w = bounds.width, h = bounds.height, middle = h / 2
        // Tempo, and the two readings a listener might count instead.
        text("BPM", 9, .bold, x: 14, y: h - 12)
        text(reading.tempo.map { String(format: "%.1f", $0) } ?? "—", 24, .semibold, bright, x: 14, y: middle - 7, digits: true)
        if let tempo = reading.tempo {
            text(String(format: "×2  %.1f", tempo * 2), 10, x: 104, y: middle + 6, digits: true)
            text(String(format: "½   %.1f", tempo / 2), 10, x: 104, y: middle - 9, digits: true)
        }
        // Key.
        let keyX = w * 0.20
        separator(keyX - 14)
        text("KEY", 9, .bold, x: keyX, y: h - 12)
        if let key = reading.key {
            let end = keyX + text(MusicReading.noteNames[key] + (reading.isMinor ? " min" : " maj"), 22, .semibold, bright, x: keyX, y: middle - 7)
            text(MusicReading.camelot(key: key, isMinor: reading.isMinor), 13, .semibold, low, x: end + 12, y: middle - 8, digits: true)
        } else { text("—", 22, .semibold, bright, x: keyX, y: middle - 7) }
        // The twelve notes as a keyboard-coloured row of columns.
        let notesX = w * 0.36, cell = (w * 0.64 - notesX - 14) / 12, floor: CGFloat = 16
        for (index, name) in MusicReading.noteNames.enumerated() {
            let x = notesX + CGFloat(index) * cell, value = CGFloat(reading.chroma[index]), isRoot = index == reading.key
            fill(CGRect(x: x + 1.5, y: floor, width: cell - 3, height: h - floor - 6), NSColor(theme: VMTheme.vuBackground))
            fill(CGRect(x: x + 1.5, y: floor, width: cell - 3, height: (h - floor - 6) * value), isRoot ? low : ink.withAlphaComponent(0.75))
            text(name, 8.5, isRoot ? .bold : .medium, isRoot ? bright : ink, x: x + cell / 2, y: 8, align: .centre)
        }
        // Tuner: the marker sits at the centre when the note is in tune.
        let tunerX = w * 0.64 + 14
        separator(tunerX - 14)
        text("TUNER", 9, .bold, x: tunerX, y: h - 12)
        let left = tunerX + 92, width = w - left - 74, scaleY = middle - 6
        for cents in stride(from: -50, through: 50, by: 10) {
            let x = left + width * CGFloat(cents + 50) / 100, tall: CGFloat = cents == 0 ? 16 : 8
            fill(CGRect(x: x - 0.5, y: scaleY - tall / 2, width: 1, height: tall), cents == 0 ? bright : grid.withAlphaComponent(max(0.4, grid.alphaComponent)))
        }
        for (label, position) in [("−50", CGFloat(0)), ("0", 0.5), ("+50", 1)] { text(label, 8, x: left + width * position, y: scaleY + 17, align: .centre, digits: true) }
        if let pitch = reading.pitch {
            let note = MusicReading.note(pitch), inTune = abs(note.cents) < 5
            text("\(MusicReading.noteNames[note.pitchClass])\(note.octave)", 22, .semibold, inTune ? low : bright, x: tunerX, y: middle - 7)
            fill(CGRect(x: left + width * CGFloat(note.cents + 50) / 100 - 2, y: scaleY - 11, width: 4, height: 22), inTune ? low : mid)
            text(String(format: "%+.0f ct", note.cents).replacingOccurrences(of: "-", with: "−"), 12, .semibold, inTune ? low : bright, x: w - 12, y: middle + 3, align: .right, digits: true)
            text(String(format: "%.1f Hz", pitch), 10, x: w - 12, y: middle - 12, align: .right, digits: true)
        } else { text("—", 22, .semibold, bright, x: tunerX, y: middle - 7) }
    }
    private func separator(_ x: CGFloat) { fill(CGRect(x: x, y: 8, width: 1, height: bounds.height - 16), grid) }
}

// MARK: - VU pair

/// Left and right VU meters side by side, in one housing.
final class VUPairReadout: ReadoutView {
    private let dials = [VUDialView(), VUDialView()]
    var label = "" { didSet { for dial in dials { dial.label = label } } }
    required init(frame: NSRect) {
        super.init(frame: frame)
        for (dial, name) in zip(dials, ["L", "R"]) { addSubview(dial); dial.setAccessibilityLabel("VU \(name)") }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func accept(_ frame: BusAnalysisFrame) {
        guard let vu = frame.vu else { return }
        dials[0].show(vu.left); dials[1].show(vu.right)
    }
    override func layout() {
        super.layout()
        let gap: CGFloat = 12, inset: CGFloat = 10, foot: CGFloat = 16, height = bounds.height - inset - foot - 2
        let width = min((bounds.width - inset * 2 - gap) / 2, height * 1.62), left = bounds.midX - width - gap / 2
        for (index, dial) in dials.enumerated() { dial.frame = CGRect(x: (left + CGFloat(index) * (width + gap)).rounded(), y: foot + 2, width: width.rounded(), height: height.rounded()) }
    }
    override func draw(_ dirty: NSRect) {
        NSGradient(starting: NSColor(white: 0.17, alpha: 1), ending: NSColor(white: 0.09, alpha: 1))?.draw(in: bounds, angle: -90)
        for (dial, name) in zip(dials, ["LEFT", "RIGHT"]) { text(name, 9, .bold, NSColor(white: 0.72, alpha: 1), x: dial.frame.midX, y: 9, align: .centre) }
    }
}
