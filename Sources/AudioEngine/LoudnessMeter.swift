import Foundation
import Accelerate

/// K-weighting of ITU-R BS.1770-4 for any sample rate.
///
/// The recommendation only tabulates 48 kHz coefficients. Both stages are therefore
/// designed from the analogue prototypes behind that table (bilinear transform, prewarped
/// at each stage's own frequency): at 48 kHz this reproduces the table, elsewhere it keeps
/// the same response in Hz.
struct KWeighting {
    struct Biquad {
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
        private var z1 = SIMD2<Double>(), z2 = SIMD2<Double>()
        init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
            self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
        }
        /// Both channels at once. Double precision: a 38 Hz pole pair at 192 kHz is too close to 1 for Float.
        @inline(__always) mutating func process(_ x: SIMD2<Double>) -> SIMD2<Double> {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
        mutating func reset() { z1 = .zero; z2 = .zero }
        /// Ends the tail of a recursive filter instead of letting it decay through denormals.
        mutating func flushTail() { if (z1 * z1 + z2 * z2).max() < 1e-40 { reset() } }
        func gain(at frequency: Double, sampleRate: Double) -> Double {
            let w = 2 * Double.pi * frequency / sampleRate
            func magnitude(_ c0: Double, _ c1: Double, _ c2: Double) -> Double {
                hypot(c0 + c1 * cos(w) + c2 * cos(2 * w), c1 * sin(w) + c2 * sin(2 * w))
            }
            return magnitude(b0, b1, b2) / magnitude(1, a1, a2)
        }
    }
    var shelf: Biquad, highpass: Biquad

    init(sampleRate: Double) {
        var k = tan(.pi * 1681.974450955533 / sampleRate)
        var q = 0.7071752369554196
        let high = pow(10, 3.999843853973347 / 20), middle = pow(high, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        shelf = Biquad(b0: (high + middle * k / q + k * k) / a0, b1: 2 * (k * k - high) / a0, b2: (high - middle * k / q + k * k) / a0,
                       a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        // The table's numerator is a bare 1, -2, 1, which includes this much gain at 48 kHz.
        q = 0.5003270373238773
        func normaliser(_ rate: Double) -> (k: Double, a0: Double) { let k = tan(.pi * 38.13547087602444 / rate); return (k, 1 + k / q + k * k) }
        (k, a0) = normaliser(sampleRate)
        let b = normaliser(48000).a0 / a0
        highpass = Biquad(b0: b, b1: -2 * b, b2: b, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }
    @inline(__always) mutating func process(_ x: SIMD2<Double>) -> SIMD2<Double> { highpass.process(shelf.process(x)) }
}

/// Counts loudness values between the absolute gate (-70 LUFS) and +30 LUFS in 0.01 LU bins.
/// Every bin also keeps the exact energy of what it counted, so means carry no rounding from
/// the bins; only a relative gate can be off by one bin. Memory is fixed however long it runs.
struct GatedLoudnessHistogram {
    static let absoluteGate = -70.0
    private static let binsPerLU = 100.0, binCount = 10_000
    private var counts = [Int](repeating: 0, count: binCount)
    private var energies = [Double](repeating: 0, count: binCount)
    private var lowest = binCount, highest = -1

    static func loudness(energy: Double) -> Double { energy > 0 ? -0.691 + 10 * log10(energy) : -.infinity }

    mutating func add(energy: Double) {
        let loudness = Self.loudness(energy: energy)
        guard loudness > Self.absoluteGate else { return }
        let bin = Int(min(Double(Self.binCount - 1), (loudness - Self.absoluteGate) * Self.binsPerLU))
        counts[bin] += 1; energies[bin] += energy
        lowest = min(lowest, bin); highest = max(highest, bin)
    }
    mutating func reset() {
        guard highest >= lowest else { return }
        for bin in lowest...highest { counts[bin] = 0; energies[bin] = 0 }
        lowest = Self.binCount; highest = -1
    }
    /// First bin above `relativeGate` LU below the mean of everything past the absolute gate.
    private func firstBin(relativeGate: Double) -> Int? {
        guard highest >= lowest else { return nil }
        var count = 0, energy = 0.0
        for bin in lowest...highest { count += counts[bin]; energy += energies[bin] }
        let gate = Self.loudness(energy: energy / Double(count)) + relativeGate
        return (lowest...highest).first { counts[$0] > 0 && value($0) > gate }
    }
    private func value(_ bin: Int) -> Double { Self.loudness(energy: energies[bin] / Double(counts[bin])) }

    /// BS.1770-4 integrated loudness: mean energy past both gates.
    var integrated: Double? {
        guard let first = firstBin(relativeGate: -10) else { return nil }
        var count = 0, energy = 0.0
        for bin in first...highest { count += counts[bin]; energy += energies[bin] }
        return Self.loudness(energy: energy / Double(count))
    }
    /// EBU Tech 3342: 10th to 95th percentile past the absolute and the -20 LU gate.
    var range: Double? {
        guard let first = firstBin(relativeGate: -20) else { return nil }
        let total = counts[first...highest].reduce(0, +)
        func percentile(_ fraction: Double) -> Double {
            var remaining = Int((Double(total - 1) * fraction).rounded())
            for bin in first...highest { if remaining < counts[bin] { return value(bin) }; remaining -= counts[bin] }
            return value(highest)
        }
        return percentile(0.95) - percentile(0.10)
    }
}

/// True peak after BS.1770-4 Annex 2: 4x oversampling up to 80 kHz, 2x up to 160 kHz, none above.
final class TruePeakDetector {
    static let taps = 12
    /// The 48-tap, 4-phase interpolator printed in Annex 2 (phases 2 and 3 mirror 1 and 0).
    static let annex2: [[Float]] = [
        [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
         0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500],
        [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
         0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375],
        [-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000, -0.2003173828125, 0.7797851562500,
         0.4650878906250, -0.1665039062500, 0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875],
        [-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750, -0.1022949218750, 0.9721679687500,
         0.1373291015625, -0.0594482421875, 0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750]
    ]
    /// Half-sample interpolator (Hann-windowed sinc, unity at DC) for 2x; the other phase is the input itself.
    static let halfSample: [[Float]] = {
        let raw = (0..<taps).map { i -> Double in
            let x = Double(i) - Double(taps - 1) / 2
            return sin(.pi * x) / (.pi * x) * (0.5 + 0.5 * cos(2 * .pi * x / Double(taps + 1)))
        }
        let sum = raw.reduce(0, +)
        return [raw.map { Float($0 / sum) }]
    }()

    let oversampling: Int
    private let phases: [[Float]]
    private let capacity: Int
    private let history: UnsafeMutablePointer<Float> // Two channels of taps - 1 old + capacity new samples.
    private let output: UnsafeMutablePointer<Float>
    private var stride: Int { Self.taps - 1 + capacity }

    init(sampleRate: Double, capacity: Int = 512) {
        oversampling = sampleRate < 80_000 ? 4 : sampleRate < 160_000 ? 2 : 1
        phases = oversampling == 4 ? Self.annex2 : oversampling == 2 ? Self.halfSample : []
        self.capacity = capacity
        let size = (Self.taps - 1 + capacity) * 2
        history = .allocate(capacity: size); history.initialize(repeating: 0, count: size)
        output = .allocate(capacity: capacity); output.initialize(repeating: 0, count: capacity)
    }
    deinit { history.deallocate(); output.deallocate() }

    /// Highest absolute value (linear) of the reconstructed signal in this block. The sample
    /// peak is included, so a true peak never reads below the sample peak beside it.
    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) -> SIMD2<Float> {
        SIMD2(channel(0, left, frames), channel(1, right, frames))
    }
    private func channel(_ index: Int, _ samples: UnsafePointer<Float>, _ frames: Int) -> Float {
        let tail = Self.taps - 1, line = history + index * stride
        var highest: Float = 0, offset = 0
        while offset < frames {
            let count = min(frames - offset, capacity), length = vDSP_Length(count)
            var value: Float = 0
            vDSP_maxmgv(samples + offset, 1, &value, length)
            highest = max(highest, value)
            if !phases.isEmpty {
                line.advanced(by: tail).update(from: samples + offset, count: count)
                for phase in phases {
                    // Correlation instead of convolution: the set of phases is symmetric, so the maximum is the same.
                    vDSP_conv(line, 1, phase, 1, output, 1, length, vDSP_Length(Self.taps))
                    vDSP_maxmgv(output, 1, &value, length)
                    highest = max(highest, value)
                }
                memmove(line, line + count, tail * MemoryLayout<Float>.stride)
            }
            offset += count
        }
        return highest
    }
}

struct LoudnessConfiguration: Equatable, Sendable {
    /// Roughly half of the module's cost below 80 kHz.
    var measuresTruePeak = true
}

struct LoudnessReading: Equatable, Sendable {
    /// LUFS, AnalysisLevel.floorDB for silence.
    var momentary = AnalysisLevel.floorDB
    var shortTerm = AnalysisLevel.floorDB
    /// nil until something passed the gates (at least 400 ms for `integrated`, 3 s for `range`).
    var integrated: Float?
    var range: Float?
    var maximumMomentary = AnalysisLevel.floorDB
    var maximumShortTerm = AnalysisLevel.floorDB
    /// dBTP, left and right: highest of the last 400 ms, and since the reset.
    var truePeak = SIMD2<Float>(repeating: AnalysisLevel.floorDB)
    var maximumTruePeak = SIMD2<Float>(repeating: AnalysisLevel.floorDB)
    /// Audio time the integrated value covers so far, without pauses.
    var measuredSeconds = 0.0
    var isPaused = false
}

/// EBU R128 meter for a stereo bus. Momentary and short-term windows slide in 10 ms steps
/// (a 400 ms burst is caught within 5 ms); gating blocks are taken every 100 ms.
final class LoudnessMeter {
    private static let momentarySteps = 40, shortTermSteps = 300, gatingSteps = 10

    var configuration: LoudnessConfiguration
    private var sampleRate: Double
    private var filter: KWeighting
    private var detector: TruePeakDetector
    private var stepFrames: Int
    private var filled = 0, sum = 0.0, stepPeak = SIMD2<Float>()
    // The last 3 s: mean square per step (both channels summed) and its true peak.
    private var energies = [Double](repeating: 0, count: shortTermSteps)
    private var peaks = [SIMD2<Float>](repeating: .zero, count: momentarySteps)
    private var position = 0
    /// Steps since the windows were last cleared. Only full windows enter the statistics.
    private var steps = 0
    private var momentary = 0.0, shortTerm = 0.0 // Energies.
    // The measurement.
    private var integratedBlocks = GatedLoudnessHistogram(), rangeBlocks = GatedLoudnessHistogram()
    private var maximumMomentary = 0.0, maximumShortTerm = 0.0, maximumPeak = SIMD2<Float>()
    private var measuredSeconds = 0.0 // Accumulated per step because the rate may change.
    private var integrated: Double?, range: Double?, isStale = false

    /// Holds integrated loudness, LRA and all maxima; momentary and short-term keep running.
    /// Resuming clears the windows first, so nothing heard during the pause is counted.
    var isPaused = false { didSet { if oldValue && !isPaused { clearWindows() } } }

    init(configuration: LoudnessConfiguration = LoudnessConfiguration(), sampleRate: Double = 48000) {
        self.configuration = configuration
        self.sampleRate = sampleRate
        filter = KWeighting(sampleRate: sampleRate)
        detector = TruePeakDetector(sampleRate: sampleRate)
        stepFrames = max(1, Int((sampleRate / 100).rounded()))
    }

    /// New clock or a gap in the audio: filters and windows restart, the measurement goes on.
    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        filter = KWeighting(sampleRate: sampleRate)
        detector = TruePeakDetector(sampleRate: sampleRate)
        stepFrames = max(1, Int((sampleRate / 100).rounded()))
        clearWindows()
    }
    private func clearWindows() {
        filled = 0; sum = 0; stepPeak = .zero; position = 0; steps = 0; momentary = 0; shortTerm = 0
        for i in energies.indices { energies[i] = 0 }
        for i in peaks.indices { peaks[i] = .zero }
    }
    /// Starts a new measurement.
    func reset() {
        clearWindows()
        integratedBlocks.reset(); rangeBlocks.reset()
        maximumMomentary = 0; maximumShortTerm = 0; maximumPeak = .zero; measuredSeconds = 0
        integrated = nil; range = nil; isStale = false
    }

    /// Inputs must be finite (see AnalysisBlock).
    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) {
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, stepFrames - filled)
            let l = left + offset, r = right + offset
            var weighting = filter, squares = SIMD2<Double>() // Locals, so the loop runs in registers.
            for i in 0..<count {
                let y = weighting.process(SIMD2(Double(l[i]), Double(r[i])))
                squares += y * y
            }
            filter = weighting
            sum += squares.sum()
            if configuration.measuresTruePeak {
                let value = detector.process(left: l, right: r, frames: count)
                stepPeak = SIMD2(max(stepPeak.x, value.x), max(stepPeak.y, value.y))
            }
            filled += count; offset += count
            if filled == stepFrames { step() }
        }
    }

    private func step() {
        filter.shelf.flushTail(); filter.highpass.flushTail()
        energies[position] = sum / Double(stepFrames)
        peaks[steps % Self.momentarySteps] = stepPeak
        position = (position + 1) % Self.shortTermSteps
        steps += 1
        // Summed afresh every time: 300 additions per 10 ms, and no drift over hours.
        var recent = 0.0, all = 0.0
        for age in 0..<Self.shortTermSteps {
            let energy = energies[(position - 1 - age + Self.shortTermSteps) % Self.shortTermSteps]
            all += energy
            if age == Self.momentarySteps - 1 { recent = all }
        }
        momentary = recent / Double(Self.momentarySteps); shortTerm = all / Double(Self.shortTermSteps)
        if !isPaused {
            measuredSeconds += Double(stepFrames) / sampleRate
            maximumMomentary = max(maximumMomentary, momentary)
            maximumShortTerm = max(maximumShortTerm, shortTerm)
            maximumPeak = SIMD2(max(maximumPeak.x, stepPeak.x), max(maximumPeak.y, stepPeak.y))
            if steps % Self.gatingSteps == 0 {
                if steps >= Self.momentarySteps { integratedBlocks.add(energy: momentary); isStale = true }
                if steps >= Self.shortTermSteps { rangeBlocks.add(energy: shortTerm) }
            }
        }
        filled = 0; sum = 0; stepPeak = .zero
    }

    var reading: LoudnessReading {
        if isStale { integrated = integratedBlocks.integrated; range = rangeBlocks.range; isStale = false } // At most 10 times a second.
        func lufs(_ energy: Double) -> Float { max(AnalysisLevel.floorDB, Float(GatedLoudnessHistogram.loudness(energy: energy))) }
        func dBTP(_ peak: SIMD2<Float>) -> SIMD2<Float> { SIMD2(AnalysisLevel.dB(amplitude: Double(peak.x)), AnalysisLevel.dB(amplitude: Double(peak.y))) }
        let peak = peaks.reduce(SIMD2<Float>()) { SIMD2(max($0.x, $1.x), max($0.y, $1.y)) }
        return LoudnessReading(momentary: lufs(momentary), shortTerm: lufs(shortTerm), integrated: integrated.map { Float($0) }, range: range.map { Float($0) },
                               maximumMomentary: lufs(maximumMomentary), maximumShortTerm: lufs(maximumShortTerm),
                               truePeak: dBTP(peak), maximumTruePeak: dBTP(maximumPeak), measuredSeconds: measuredSeconds, isPaused: isPaused)
    }
}
