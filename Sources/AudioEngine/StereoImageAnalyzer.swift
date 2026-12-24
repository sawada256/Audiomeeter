import Foundation

struct StereoImageConfiguration: Equatable, Sendable {
    enum ScopeMode: String, CaseIterable, Sendable {
        /// x = left, y = right.
        case lissajous
        /// Lissajous turned by 45 degrees: mono is vertical, left leans left, out of phase is horizontal.
        case midSide
        /// midSide folded into the upper half circle: direction = panning, radius = level.
        case polarSample
        /// The same half circle as an envelope: `polarLevels` holds one falling peak per direction.
        case polarLevel
    }
    /// Averaging time of correlation, balance, mid/side and width.
    var correlationSeconds = 0.3
    /// Adds the low / mid / high correlation (12 dB/oct crossovers).
    var measuresBands = true
    var lowCrossover = 250.0, highCrossover = 4000.0
    var scopeMode = ScopeMode.midSide
    /// Points per frame (64...8192), spread over the last `scopeSeconds`.
    var scopePoints = 1024
    var scopeSeconds = 0.05
    /// Scales the scope so the loudest recent point nearly touches the edge (at most +40 dB).
    var scopeAutoGain = true
}

struct StereoImageReading: Equatable, Sendable {
    struct Bands: Equatable, Sendable { var low: Float = 0, mid: Float = 0, high: Float = 0 }
    /// -1 (out of phase) ... 0 (unrelated, one-sided or silent) ... +1 (mono).
    var correlation: Float = 0
    var bands: Bands?
    /// -1 (only left) ... +1 (only right), by RMS amplitude; and the same as right minus left in dB (±120).
    var balance: Float = 0
    var balanceDB: Float = 0
    /// RMS of (L + R) / 2 and (L - R) / 2 in dBFS.
    var midDB = AnalysisLevel.floorDB
    var sideDB = AnalysisLevel.floorDB
    /// Side share of the RMS amplitude: 0 mono, 0.5 unrelated channels, 1 side only.
    var width: Float = 0
    /// Oldest first, inside -1...1 on both axes, ready to draw. Empty in polarLevel mode.
    var points: [SIMD2<Float>] = []
    /// polarLevel mode only: radius 0...1 per direction, from out of phase on the left (0) over left only
    /// (a quarter), mono (the middle) and right only to out of phase on the right.
    var polarLevels: [Float] = []
    /// Gain applied to the points.
    var scopeGainDB: Float = 0
}

/// Correlation, balance, width and vectorscope of a stereo bus. Statistics advance in 5 ms steps.
final class StereoImageAnalyzer {
    static let polarBins = 91
    private struct Sums {
        var squares = SIMD2<Double>(), product = 0.0
        @inline(__always) mutating func add(_ x: SIMD2<Double>) { squares += x * x; product += x.x * x.y }
        mutating func follow(_ target: Sums, divisor: Double, smoothing: Double) {
            squares += (target.squares / divisor - squares) * smoothing
            product += (target.product / divisor - product) * smoothing
            if squares.max() < 1e-13 { self = Sums() } // -130 dBFS: silence has no direction.
        }
        var correlation: Float {
            let scale = (squares.x * squares.y).squareRoot()
            return scale > 1e-13 ? Float(min(1, max(-1, product / scale))) : 0
        }
    }
    private struct BandSplitter {
        var low: KWeighting.Biquad, midHigh: KWeighting.Biquad, mid: KWeighting.Biquad, high: KWeighting.Biquad
        init(low lowHz: Double, high highHz: Double, sampleRate: Double) {
            func design(_ hz: Double, highpass: Bool) -> KWeighting.Biquad {
                let k = tan(.pi * hz / sampleRate), a0 = 1 + k * 2.0.squareRoot() + k * k, b = (highpass ? 1 : k * k) / a0
                return .init(b0: b, b1: highpass ? -2 * b : 2 * b, b2: b, a1: 2 * (k * k - 1) / a0, a2: (1 - k * 2.0.squareRoot() + k * k) / a0)
            }
            let first = AnalysisLevel.limited(lowHz, 20, sampleRate * 0.4), second = AnalysisLevel.limited(highHz, first, sampleRate * 0.45)
            low = design(first, highpass: false); midHigh = design(first, highpass: true)
            mid = design(second, highpass: false); high = design(second, highpass: true)
        }
        mutating func flushTails() { low.flushTail(); midHigh.flushTail(); mid.flushTail(); high.flushTail() }
    }

    var configuration: StereoImageConfiguration { didSet { if configuration != oldValue { configure(old: oldValue) } } }
    private var sampleRate: Double
    private var stepFrames = 240, filled = 0, smoothing = 1.0
    private var pending = Sums(), pendingLow = Sums(), pendingMid = Sums(), pendingHigh = Sums()
    private var total = Sums(), low = Sums(), mid = Sums(), high = Sums()
    private var splitter: BandSplitter
    // Scope: raw left/right picks in a ring, so a mode change shows at once.
    private var picks: [SIMD2<Float>] = []
    private var pickPosition = 0, pickSpacing = 1.0, untilPick = 0.0
    private var random: UInt32 = 0x9E37_79B9
    private var scopePeak: Float = 0, scopeFall: Float = 1
    private var polar = [Float](repeating: 0, count: polarBins), polarFall: Float = 1

    init(configuration: StereoImageConfiguration = StereoImageConfiguration(), sampleRate: Double = 48000) {
        self.configuration = configuration
        self.sampleRate = sampleRate
        splitter = BandSplitter(low: configuration.lowCrossover, high: configuration.highCrossover, sampleRate: sampleRate)
        configure(old: nil)
    }
    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        filled = 0; pending = Sums(); pendingLow = Sums(); pendingMid = Sums(); pendingHigh = Sums()
        configure(old: nil)
    }
    private func configure(old: StereoImageConfiguration?) {
        stepFrames = max(1, Int((sampleRate / 200).rounded()))
        let dt = Double(stepFrames) / sampleRate
        smoothing = 1 - exp(-dt / AnalysisLevel.limited(configuration.correlationSeconds, 0.005, 60))
        scopeFall = Float(exp(-dt / 1.5)); polarFall = Float(exp(-dt / 0.3))
        if old == nil || old!.lowCrossover != configuration.lowCrossover || old!.highCrossover != configuration.highCrossover || old!.measuresBands != configuration.measuresBands {
            splitter = BandSplitter(low: configuration.lowCrossover, high: configuration.highCrossover, sampleRate: sampleRate)
            low = Sums(); mid = Sums(); high = Sums()
        }
        let count = min(8192, max(64, configuration.scopePoints))
        if old == nil || picks.count != count {
            picks = [SIMD2<Float>](repeating: .zero, count: count); pickPosition = 0; untilPick = 0
        }
        pickSpacing = max(1, sampleRate * AnalysisLevel.limited(configuration.scopeSeconds, 0.001, 2) / Double(count))
        if configuration.scopeMode != old?.scopeMode { for i in polar.indices { polar[i] = 0 } }
    }

    /// Inputs must be finite (see AnalysisBlock).
    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) {
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, stepFrames - filled)
            let l = left + offset, r = right + offset
            var all = pending // Locals, so the loops run in registers.
            if configuration.measuresBands {
                var split = splitter, a = pendingLow, b = pendingMid, c = pendingHigh
                for i in 0..<count {
                    let x = SIMD2(Double(l[i]), Double(r[i]))
                    all.add(x)
                    a.add(split.low.process(x))
                    b.add(split.mid.process(split.midHigh.process(x)))
                    c.add(split.high.process(x))
                }
                splitter = split; pendingLow = a; pendingMid = b; pendingHigh = c
            } else {
                for i in 0..<count { all.add(SIMD2(Double(l[i]), Double(r[i]))) }
            }
            pending = all
            pick(l, r, count)
            filled += count; offset += count
            if filled == stepFrames { step() }
        }
    }

    private func step() {
        let divisor = Double(stepFrames)
        total.follow(pending, divisor: divisor, smoothing: smoothing)
        if configuration.measuresBands {
            low.follow(pendingLow, divisor: divisor, smoothing: smoothing)
            mid.follow(pendingMid, divisor: divisor, smoothing: smoothing)
            high.follow(pendingHigh, divisor: divisor, smoothing: smoothing)
            splitter.flushTails()
        }
        pending = Sums(); pendingLow = Sums(); pendingMid = Sums(); pendingHigh = Sums()
        scopePeak = scopePeak < 1e-6 ? 0 : scopePeak * scopeFall
        if configuration.scopeMode == .polarLevel { for i in polar.indices { polar[i] = polar[i] < 1e-6 ? 0 : polar[i] * polarFall } }
        filled = 0
    }

    /// Keeps individual samples instead of filtering: every one is a true point of the figure.
    /// The spacing is randomised, because a fixed one would collapse a tone near a multiple
    /// of the pick rate into a few dots.
    private func pick(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ count: Int) {
        let isPolarLevel = configuration.scopeMode == .polarLevel
        while untilPick < Double(count) {
            let index = Int(untilPick), point = SIMD2(l[index], r[index])
            picks[pickPosition] = point
            pickPosition += 1; if pickPosition == picks.count { pickPosition = 0 }
            let rotated = Self.rotate(point)
            scopePeak = max(scopePeak, configuration.scopeMode == .lissajous ? max(abs(point.x), abs(point.y)) : (rotated * rotated).sum().squareRoot())
            if isPolarLevel, rotated != .zero {
                let folded = Self.fold(rotated), radius = (folded * folded).sum().squareRoot()
                // pi = pure side leaning left (bin 0), pi / 2 = mono, 0 = pure side leaning right.
                let angle = atan2f(folded.y, folded.x)
                let bin = min(Self.polarBins - 1, max(0, Int((1 - angle / .pi) * Float(Self.polarBins - 1) + 0.5)))
                polar[bin] = max(polar[bin], radius)
            }
            guard pickSpacing > 1 else { untilPick += 1; continue }
            random ^= random << 13; random ^= random >> 17; random ^= random << 5
            untilPick += max(1, pickSpacing * (0.5 + Double(random) / 4_294_967_296))
        }
        untilPick -= Double(count)
    }
    /// x = side, y = mid. A full-scale mono signal reaches (0, 1), one full-scale channel (±0.5, 0.5).
    @inline(__always) private static func rotate(_ p: SIMD2<Float>) -> SIMD2<Float> { SIMD2((p.y - p.x) / 2, (p.x + p.y) / 2) }
    @inline(__always) private static func fold(_ p: SIMD2<Float>) -> SIMD2<Float> { p.y < 0 ? -p : p }

    var reading: StereoImageReading {
        var result = StereoImageReading()
        result.correlation = total.correlation
        if configuration.measuresBands { result.bands = .init(low: low.correlation, mid: mid.correlation, high: high.correlation) }
        let l = total.squares.x.squareRoot(), r = total.squares.y.squareRoot()
        if l + r > 0 {
            result.balance = Float((r - l) / (r + l))
            result.balanceDB = AnalysisLevel.dB(amplitude: r) - AnalysisLevel.dB(amplitude: l)
        }
        let m = max(0, total.squares.sum() + 2 * total.product) / 4, s = max(0, total.squares.sum() - 2 * total.product) / 4
        result.midDB = AnalysisLevel.dB(power: m); result.sideDB = AnalysisLevel.dB(power: s)
        if m + s > 0 { result.width = Float(s.squareRoot() / (m.squareRoot() + s.squareRoot())) }

        let gain: Float = configuration.scopeAutoGain ? min(100, 0.95 / max(scopePeak, 0.0001)) : 1
        result.scopeGainDB = 20 * log10f(gain)
        let mode = configuration.scopeMode
        if mode == .polarLevel {
            result.polarLevels = polar.map { min(1, $0 * gain) }
        } else {
            let one = SIMD2<Float>(repeating: 1)
            result.points = [SIMD2<Float>](unsafeUninitializedCapacity: picks.count) { buffer, count in
                for i in picks.indices {
                    let index = pickPosition + i
                    var p = picks[index < picks.count ? index : index - picks.count]
                    if mode != .lissajous { p = Self.rotate(p) }
                    if mode == .polarSample { p = Self.fold(p) }
                    (buffer.baseAddress! + i).initialize(to: (p * gain).clamped(lowerBound: -one, upperBound: one))
                }
                count = picks.count
            }
        }
        return result
    }
}
