import SwiftUI
import AppKit
import QuartzCore

@MainActor final class SpectrumModel {
    let frames = SpectrumFrameMailbox()
    var latestPeak: Float = -100
    private let queue = DispatchQueue(label:"Audiomeeter.spectrum",qos:.utility)
    private var timer: DispatchSourceTimer?
    private var generation = 0
    func stop(_ capture: SpectrumCapture) {
        capture.select(nil); timer?.cancel(); timer = nil; generation += 1; frames.invalidate()
    }
    func start(capture: SpectrumCapture, bus: BusID, size: Int, window: SpectrumWindow, average: Float, slope: Float, smoothing: Float, fps: Int) {
        stop(capture)
        let token = generation
        let mailbox = frames
        let frameToken = mailbox.invalidate()
        let timer = DispatchSource.makeTimerSource(queue:queue)
        self.timer = timer
        // All mutable FFT/history state belongs exclusively to this serial queue.
        let fft = SpectrumFFT(size:size,window:window)
        var pending = [Float]()
        pending.reserveCapacity(size*4)
        var averaged = [Float](repeating:0,count:size/2)
        var started = false
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity:32768*2)
        timer.setCancelHandler { scratch.deallocate() }
        queue.async {
            _ = capture.ring.read(into:scratch,frameCount:32768)
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                capture.select(bus)
            }
        }
        var lastPublished = [Float]()
        timer.setEventHandler {
            let count = capture.ring.read(into:scratch,frameCount:32768)
            if count > 0 { pending.append(contentsOf:UnsafeBufferPointer(start:scratch,count:count*2)) }
            let rate = capture.sampleRate
            guard rate > 0 else { return }
            // Bound work: at most four FFT windows per UI tick. Drop visual history when behind.
            let hop = min(size, max(size/4, Int(rate / Float(fps) / 4)))
            if pending.count > (size+4*hop)*2 { pending.removeFirst(pending.count-(size+4*hop)*2) }
            var processed = false
            var steps = 0
            while pending.count >= size*2 && steps < 4 {
                let power = fft.powers(pending)
                let alpha: Float = average > 0 ? expf(-Float(hop)/rate/average) : 0
                for i in averaged.indices { averaged[i] = started ? alpha*averaged[i]+(1-alpha)*power[i] : power[i] }
                started = true; processed = true; steps += 1
                pending.removeFirst(hop*2)
            }
            guard processed else { return }
            let bins = SpectrumFFT.display(averaged,rate:rate,size:size,slope:slope,smoothing:smoothing)
            if bins != lastPublished {
                mailbox.publish(bins, generation: frameToken)
                lastPublished = bins
            }
        }
        timer.schedule(deadline:.now(),repeating:1.0/Double(fps),leeway:.milliseconds(fps >= 60 ? 2 : 8))
        timer.resume()
    }
}

/// Analysis settings, shared by every spectrum in the app.
struct SpectrumControls: View {
    let model: SpectrumModel
    /// The meter page refreshes at the rate of its other meters.
    var showsRate = true
    @AppStorage("spectrumTopDB") private var topDB = 0.0
    @AppStorage("spectrumRangeDB") private var rangeDB = 100.0
    @AppStorage("spectrumFPS") private var fps = 20
    @AppStorage("spectrumSize") private var size = 8192
    @AppStorage("spectrumWindow") private var window = "Hann"
    @AppStorage("spectrumAverage") private var average = 0.3
    @AppStorage("spectrumSlope") private var slope = 3.0103
    @AppStorage("spectrumSmoothing") private var smoothing = 1.0/6
    private func field<Value: Hashable>(_ title: String, _ selection: Binding<Value>, _ options: [(value: Value, title: String)], _ width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(VMTheme.fontLabel).foregroundStyle(VMTheme.textSecondary)
            VMPicker(title, selection: selection, options: options, width: width, compact: true)
        }
    }
    private var response: Binding<Int> {
        Binding(get: { size == 2048 && average <= 0.05 && fps == 60 ? 0 : size == 8192 && average == 0.3 && fps == 20 ? 1 : size == 16384 && average == 0.6 && fps == 20 ? 2 : -1 },
                set: { switch $0 { case 0: size = 2048; average = 0.03; fps = 60; case 1: size = 8192; average = 0.3; fps = 20; default: size = 16384; average = 0.6; fps = 20 } })
    }
    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.text("応答")).font(VMTheme.fontLabel).foregroundStyle(VMTheme.textSecondary)
                VMSegmented(L10n.text("応答"), selection: response, options: [(0, L10n.text("速い")), (1, L10n.text("標準")), (2, L10n.text("精密"))], height: 18, fontSize: 10).frame(width: 138)
            }
            if showsRate { field("FPS", $fps, [20, 30, 60].map { ($0, "\($0)") }, 50) }
            field("FFT", $size, [2048, 4096, 8192, 16384].map { ($0, "\($0)") }, 66)
            field(L10n.text("窓関数"), $window, SpectrumWindow.allCases.map { ($0.rawValue, $0.rawValue) }, 92)
            field(L10n.text("平均"), $average, [0.0, 0.03, 0.05, 0.1, 0.3, 0.6, 1.0].map { ($0, "\(Int($0 * 1000)) ms") }, 74)
            field(L10n.text("傾き補正"), $slope, [0.0, 3.0103, 4.5, 6.0].map { ($0, String(format: "%.1f dB/oct", $0)) }, 88)
            field(L10n.text("平滑化"), $smoothing, [(1.0/12, "1/12 oct"), (1.0/6, "1/6 oct"), (1.0/3, "1/3 oct")], 76)
            field(L10n.text("上端"), $topDB, [-60.0, -48, -36, -24, -12, 0, 12, 24].map { ($0, "\(Int($0)) dB") }, 68)
            field(L10n.text("範囲"), $rangeDB, [40.0, 60, 80, 100, 120].map { ($0, "\(Int($0)) dB") }, 68)
            Button("Auto") { topDB = min(24, max(-60, ceil((Double(model.latestPeak) + 6) / 12) * 12)) }.buttonStyle(.vmCompact).help(L10n.text("現在の音量に合わせて上端を決める"))
        }
    }
}

extension View {
    /// true once the view is in a window that can be seen, false when that window is closed,
    /// minimised or fully covered, or the view is gone.
    func onWindowVisibility(_ changed: @escaping (Bool) -> Void) -> some View { background(WindowVisibility(changed: changed)) }
}
private struct WindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.end() }
    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?, visible = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            }
            // Not from inside a SwiftUI update, which would drop state changes.
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        private func refresh() { report(window.map { $0.occlusionState.contains(.visible) || UIPreview.isActive } ?? false) }
        private func report(_ now: Bool) { if now != visible { visible = now; changed?(now) } }
        func end() { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil; report(false); changed = nil }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

/// Runs the analysis while it is on screen, and draws it.
struct SpectrumPlot: View {
    let model: SpectrumModel
    let capture: SpectrumCapture
    let bus: BusID
    @AppStorage("spectrumTopDB") private var topDB = 0.0
    @AppStorage("spectrumRangeDB") private var rangeDB = 100.0
    @AppStorage("spectrumFPS") private var fps = 20
    @AppStorage("spectrumSize") private var size = 8192
    @AppStorage("spectrumWindow") private var window = "Hann"
    @AppStorage("spectrumAverage") private var average = 0.3
    @AppStorage("spectrumSlope") private var slope = 3.0103
    @AppStorage("spectrumSmoothing") private var smoothing = 1.0/6
    @State private var visible = false
    private struct Signature: Equatable { var bus: BusID; var fps, size: Int; var window: String; var average, slope, smoothing: Double }
    private func refresh() {
        model.start(capture: capture, bus: bus, size: size, window: SpectrumWindow(rawValue: window) ?? .hann,
                    average: Float(average), slope: Float(slope), smoothing: Float(smoothing), fps: [20, 30, 60].contains(fps) ? fps : 20)
    }
    var body: some View {
        SpectrumCurve(model: model, topDB: topDB, rangeDB: rangeDB, colour: NSColor(theme: VMTheme.p.meterLow)).allowsHitTesting(false).accessibilityHidden(true)
            .onWindowVisibility { visible = $0; if $0 { refresh() } else { model.stop(capture) } }
            .onChange(of: Signature(bus: bus, fps: fps, size: size, window: window, average: average, slope: slope, smoothing: smoothing)) { _, _ in if visible { refresh() } }
    }
}
/// Draws spectra analysed elsewhere (published to `model.frames`).
struct SpectrumFrames: View {
    let model: SpectrumModel
    @AppStorage("spectrumTopDB") private var topDB = 0.0
    @AppStorage("spectrumRangeDB") private var rangeDB = 100.0
    var body: some View { SpectrumCurve(model: model, topDB: topDB, rangeDB: rangeDB, colour: NSColor(theme: VMTheme.p.meterLow)).allowsHitTesting(false).accessibilityHidden(true) }
}
/// Frequency lines with their labels in the lowest 18 points.
struct SpectrumFrequencyGrid: View {
    var body: some View {
        Canvas { context, size in
            let height = size.height - 18
            for (hz, name) in [(20.0, "20"), (50, "50"), (100, "100"), (200, "200"), (500, "500"), (1000, "1k"), (2000, "2k"), (5000, "5k"), (10000, "10k"), (20000, "20k")] {
                let x = size.width * CGFloat(log(hz / 20) / log(1000.0))
                context.fill(Path(CGRect(x: min(size.width - 0.5, x), y: 0, width: 0.5, height: height)), with: .color(VMTheme.displayGrid))
                context.draw(Text(name).font(VMTheme.font(8.5, .medium, digits: true)).foregroundColor(VMTheme.displayText), at: CGPoint(x: x, y: height + 9), anchor: hz == 20 ? .leading : hz == 20000 ? .trailing : .center)
            }
            for line in 0...4 { context.fill(Path(CGRect(x: 0, y: height * CGFloat(line) / 4, width: size.width, height: 0.5)), with: .color(VMTheme.displayGrid)) }
        }.accessibilityHidden(true)
    }
}
/// Native layer updates avoid invalidating the SwiftUI tree for every FFT frame.
private struct SpectrumCurve: NSViewRepresentable {
    let model: SpectrumModel
    let topDB: Double, rangeDB: Double
    let colour: NSColor
    func makeNSView(context: Context) -> SpectrumLayerView { SpectrumLayerView(frames: model.frames) }
    func updateNSView(_ view: SpectrumLayerView, context: Context) { view.frames = model.frames; view.model = model; view.topDB = topDB; view.rangeDB = rangeDB; view.colour = colour; view.needsLayout = true }
    static func dismantleNSView(_ view: SpectrumLayerView, coordinator: ()) { view.stop() }
}
final class SpectrumLayerView: NSView {
    var frames: SpectrumFrameMailbox { didSet { if frames !== oldValue { oldValue.setListener(nil); if window != nil { listen() } } } }
    weak var model: SpectrumModel?
    var topDB = 0.0
    var rangeDB = 100.0
    var colour = NSColor.systemGreen { didSet { if colour != oldValue { applyColour() } } }
    private let curve = CAShapeLayer()
    private var bins = [Float]()
    private var lastUpdate: CFTimeInterval = 0
    init(frames: SpectrumFrameMailbox) {
        self.frames = frames
        super.init(frame: .zero)
        wantsLayer = true
        applyColour(); curve.lineWidth = 1; layer?.masksToBounds = true
        layer?.addSublayer(curve)
    }
    required init?(coder: NSCoder) { fatalError() }
    private func applyColour() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        curve.strokeColor = colour.withAlphaComponent(0.7).cgColor; curve.fillColor = colour.withAlphaComponent(0.13).cgColor
        CATransaction.commit()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        listen()
    }
    /// Draws each frame when the analyzer publishes it (at most its own 20-60 fps, and
    /// only when the curve changed) instead of polling the mailbox at 60 Hz.
    private func listen() {
        frames.setListener { [weak self] in DispatchQueue.main.async { self?.displayNewestFrame() } }
        // A frame published while the window was covered is drawn once it shows again.
        if occlusionObserver == nil, let window {
            occlusionObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in self?.displayNewestFrame() }
        }
        displayNewestFrame()
    }
    private var occlusionObserver: NSObjectProtocol?
    func stop() {
        frames.setListener(nil)
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver); self.occlusionObserver = nil }
    }
    private func path() -> CGPath {
        let result = CGMutablePath()
        for i in bins.indices {
            let point = CGPoint(x: bounds.width * CGFloat(i) / CGFloat(max(1,bins.count-1)),
                                y: bounds.height * (1-CGFloat(min(rangeDB,max(0,topDB-Double(bins[i]))))/rangeDB))
            if i == 0 { result.move(to: CGPoint(x: -2, y: -2)); result.addLine(to: CGPoint(x: -2, y: point.y)) }
            result.addLine(to: point)
        }
        // Closed below the visible area, so that the outline shows the curve only.
        if !bins.isEmpty { result.addLine(to: CGPoint(x: bounds.width + 2, y: -2)); result.closeSubpath() }
        return result
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        curve.frame = bounds; curve.path = path()
        CATransaction.commit()
    }
    private func displayNewestFrame() {
        guard window?.occlusionState.contains(.visible) == true, let newest = frames.take() else { return }
        bins = newest
        model?.latestPeak = bins.max() ?? -100
        let now = CACurrentMediaTime()
        let from = curve.presentation()?.path ?? curve.path
        let next = path()
        CATransaction.begin(); CATransaction.setDisableActions(true); curve.path = next; CATransaction.commit()
        if let from, !from.isEmpty {
            let animation = CABasicAnimation(keyPath: "path")
            animation.fromValue = from; animation.toValue = next
            animation.duration = now-lastUpdate > 0.25 ? 1.0/60 : min(0.10,max(1.0/60,now-lastUpdate))
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            curve.add(animation, forKey: "spectrum")
        }
        lastUpdate = now
    }
}
struct SpectrumAxis: View {
    @AppStorage("spectrumTopDB") private var topDB = 0.0
    @AppStorage("spectrumRangeDB") private var rangeDB = 100.0
    var ticks = 5
    var body: some View {
        GeometryReader { geo in
            ForEach(0..<ticks, id: \.self) { tick in
                Text("\(Int(topDB - rangeDB * Double(tick) / Double(ticks - 1)))").font(VMTheme.font(9, .medium, digits: true)).foregroundStyle(VMTheme.p.meterLow.opacity(0.9))
                    .position(x: geo.size.width / 2, y: geo.size.height * CGFloat(tick) / CGFloat(ticks - 1))
            }
        }.help(L10n.text("スペクトラムの表示値（Slope補正後）。EQゲインとは別の軸です。"))
    }
}
