import Foundation
import VMNative

/// Real-time sample rate converter with Adaptive Clock Drift Compensation (PID / EMA Controller)
public final class AdaptiveResampler {
    private var sourceSampleRate: Double
    private var targetSampleRate: Double
    private var nominalRatio: Double

    // Adaptive drift tracking state
    private var smoothedFillLevel: Float = 0.5
    private let targetFillLevel: Float
    private let kp: Double = 0.02  // Proportional gain
    private let ki: Double = 0.000002 // Integral gain
    private var integralError: Double = 0.0
    private var currentRatio: Double
    private var outputFrameRemainder: Double = 0.0
    private var inputFrameRemainder: Double = 0.0
    private var sourcePosition: Double = 0

    // Band-limited interpolation: a Kaiser-windowed sinc, `taps` source frames wide,
    // tabulated at `phases` fractional offsets (plus one, so neighbouring rows can be
    // interpolated linearly). `work` holds the kept history followed by the current
    // source block, so the kernel needs no boundary handling in the normal case.
    static let maximumSourceFrames = 8192
    private static let phases = 256
    private static let maximumHistory = 192
    private var taps = 32
    private var historyFrames = 40
    private var table: UnsafeMutablePointer<Float>
    private let work = UnsafeMutablePointer<Float>.allocate(capacity: (maximumHistory + maximumSourceFrames) * 2)
    /// Delay of the conversion itself, in source frames (half the kernel).
    public var latencySourceFrames: Int { taps / 2 }
    /// Current drift correction in parts per million (diagnostics; written by the IO thread).
    private let correctionBits = vm_counter_create()!
    public var correctionPPM: Double { Double(bitPattern: vm_counter_load(correctionBits)) }

    public init(sourceRate: Double, targetRate: Double, targetFill: Float = 0.5) {
        self.targetFillLevel = targetFill
        self.smoothedFillLevel = targetFill
        self.sourceSampleRate = max(sourceRate, 8000.0)
        self.targetSampleRate = max(targetRate, 8000.0)
        self.nominalRatio = self.targetSampleRate / self.sourceSampleRate
        self.currentRatio = self.nominalRatio
        work.initialize(repeating: 0, count: (Self.maximumHistory + Self.maximumSourceFrames) * 2)
        table = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        buildKernel()
    }

    deinit { work.deallocate(); table.deallocate(); vm_counter_destroy(correctionBits) }

    /// Allocates the kernel table for the nominal ratio. Not for the IO thread.
    private func buildKernel() {
        // Converting down, the pass band ends at the target's Nyquist frequency, so the
        // same number of zero crossings needs proportionally more source frames.
        let wanted = nominalRatio >= 1 ? 32.0 : min(128.0, 32.0 / nominalRatio)
        taps = max(32, min(128, Int((wanted / 4).rounded(.up)) * 4))
        // History also covers the phase carried between blocks (up to one output step).
        historyFrames = min(Self.maximumHistory, taps + min(62, Int((1.006 / nominalRatio).rounded(.up)) + 2))
        // -6 dB point as a fraction of the source Nyquist frequency. With 32 taps and
        // beta 9 the transition band is about 0.37 Nyquist wide, centred here.
        let cutoff = min(1.0, nominalRatio) * 0.94, beta = 9.0
        func besselI0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0
            for k in 1..<40 { let factor = x / (2 * Double(k)); term *= factor * factor; sum += term }
            return sum
        }
        let half = taps / 2, window0 = besselI0(beta)
        func coefficient(_ tap: Int, _ fraction: Double) -> Double {
            // Offset of this source frame from the interpolation point.
            let x = Double(tap - half + 1) - fraction
            let position = x / Double(half)
            let window = abs(position) < 1 ? besselI0(beta * (1 - position * position).squareRoot()) / window0 : 0
            return (x == 0 ? cutoff : sin(Double.pi * cutoff * x) / (Double.pi * x)) * window
        }
        table.deallocate()
        table = UnsafeMutablePointer<Float>.allocate(capacity: (Self.phases + 1) * taps)
        for phase in 0...Self.phases {
            let fraction = Double(phase) / Double(Self.phases)
            var sum = 0.0
            for tap in 0..<taps { sum += coefficient(tap, fraction) }
            // Each row sums to 1, so DC passes unchanged at every phase.
            for tap in 0..<taps { table[phase * taps + tap] = Float(coefficient(tap, fraction) / sum) }
        }
    }

    /// Not for the IO thread: a changed ratio rebuilds the kernel table.
    public func updateRates(sourceRate: Double, targetRate: Double) {
        if abs(sourceSampleRate - sourceRate) > 1.0 || abs(targetSampleRate - targetRate) > 1.0 {
            sourceSampleRate = max(sourceRate, 8000.0)
            targetSampleRate = max(targetRate, 8000.0)
            nominalRatio = targetSampleRate / sourceSampleRate
            currentRatio = nominalRatio
            integralError = 0.0
            smoothedFillLevel = targetFillLevel
            outputFrameRemainder = 0.0
            inputFrameRemainder = 0.0
            sourcePosition = 0
            work.update(repeating: 0, count: Self.maximumHistory * 2)
            buildKernel()
        }
    }

    /// Update drift tracking controller based on ring buffer fill level (0.0 to 1.0)
    public func updateDrift(currentFillRatio: Float) {
        // Low-pass filter for smoothed fill level
        let alpha: Float = 0.02
        smoothedFillLevel = smoothedFillLevel * (1.0 - alpha) + currentFillRatio * alpha

        let error = Double(smoothedFillLevel - targetFillLevel) / Double(max(0.001, targetFillLevel))
        integralError += error
        integralError = max(-2500.0, min(2500.0, integralError)) // anti-windup

        // A fuller producer ring must produce fewer frames (and a fuller consumer
        // ring must consume more frames), hence the subtraction here.
        let correction = (kp * error) + (ki * integralError)
        let clampedCorrection = max(-0.005, min(0.005, correction))
        currentRatio = nominalRatio * (1.0 - clampedCorrection)
        vm_counter_store(correctionBits, (-clampedCorrection * 1_000_000).bitPattern)
    }

    /// Number of target-clock frames to produce for a source-clock block.
    /// The fractional carry is essential for small clock corrections: without it,
    /// rounding a 256-frame block makes sub-0.4% corrections disappear entirely.
    public func outputFrameCount(forSourceFrames sourceFrames: Int) -> Int {
        guard sourceFrames > 0 else { return 0 }
        let exact = Double(sourceFrames) * currentRatio + outputFrameRemainder
        let frames = max(1, Int(exact.rounded(.down)))
        outputFrameRemainder = exact - Double(frames)
        return frames
    }

    /// Number of source-clock frames needed to render a target-clock block.
    public func inputFrameCount(forTargetFrames targetFrames: Int) -> Int {
        guard targetFrames > 0 else { return 0 }
        let exact = Double(targetFrames) / currentRatio + inputFrameRemainder
        let frames = max(1, Int(exact.rounded(.down)))
        inputFrameRemainder = exact - Double(frames)
        return frames
    }

    /// Resample stereo interleaved samples with band-limited (windowed-sinc) interpolation
    /// at a continuously variable ratio, without allocating.
    ///
    /// The 4-point cubic Hermite kernel used before has a response that depends on the
    /// fractional position (0 dB on a sample, -2.5 dB at 15 kHz halfway between two) and
    /// almost no image rejection. Every independently clocked device runs slightly off
    /// its nominal ratio, so that fraction sweeps all the time: see the commit message
    /// and Tests/ResamplerQualityTests.swift for the measured effect.
    @discardableResult
    public func resample(
        source: UnsafePointer<Float>,
        sourceFrames: Int,
        destination: UnsafeMutablePointer<Float>,
        targetFrames: Int
    ) -> Int {
        if sourceFrames <= 0 || targetFrames <= 0 { return 0 }
        let frames = min(sourceFrames, Self.maximumSourceFrames)
        // work = kept history, then this block: work frame = source frame + historyFrames.
        memcpy(work.advanced(by: historyFrames * 2), source, frames * 2 * MemoryLayout<Float>.size)
        let available = historyFrames + frames
        let half = taps / 2, phases = Self.phases
        let step = 1.0 / currentRatio
        var position = sourcePosition
        for i in 0..<targetFrames {
            // The kernel is centred half its width behind the read position; that causal
            // delay supplies the look-ahead.
            let centre = position - Double(half)
            let whole = floor(centre)
            let scaled = (centre - whole) * Double(phases)
            let phase = min(phases - 1, Int(scaled))
            let blend = Float(scaled - Double(phase))
            let first = Int(whole) - half + 1 + historyFrames
            let c0 = table.advanced(by: phase * taps), c1 = c0.advanced(by: taps)
            var l0: Float = 0, r0: Float = 0, l1: Float = 0, r1: Float = 0
            if first >= 0 && first + taps <= available {
                let x = work.advanced(by: first * 2)
                for tap in 0..<taps {
                    let left = x[tap * 2], right = x[tap * 2 + 1]
                    l0 += left * c0[tap]; r0 += right * c0[tap]
                    l1 += left * c1[tap]; r1 += right * c1[tap]
                }
            } else {
                // Only when a caller passes frame counts that do not follow
                // outputFrameCount/inputFrameCount: hold the nearest frame.
                for tap in 0..<taps {
                    let frame = max(0, min(available - 1, first + tap))
                    let left = work[frame * 2], right = work[frame * 2 + 1]
                    l0 += left * c0[tap]; r0 += right * c0[tap]
                    l1 += left * c1[tap]; r1 += right * c1[tap]
                }
            }
            destination[i * 2] = l0 + (l1 - l0) * blend
            destination[i * 2 + 1] = r0 + (r1 - r0) * blend
            position += step
        }
        sourcePosition = position - Double(frames)
        memmove(work, work.advanced(by: frames * 2), historyFrames * 2 * MemoryLayout<Float>.size)
        return targetFrames
    }
}
