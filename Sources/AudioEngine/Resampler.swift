import Foundation
import Accelerate
import VMNative

/// Real-time sample rate converter with Adaptive Clock Drift Compensation (PI controller)
public final class AdaptiveResampler {
    private var sourceSampleRate: Double
    private var targetSampleRate: Double
    private var nominalRatio: Double

    // Adaptive drift tracking state
    private var smoothedError = 0.0
    private var integral = 0.0
    private var currentRatio: Double
    private var outputFrameRemainder: Double = 0.0
    private var inputFrameRemainder: Double = 0.0
    private var sourcePosition: Double = 0

    // Band-limited interpolation: a Kaiser-windowed sinc, `taps` source frames wide,
    // tabulated at `phases` fractional offsets (plus one, so neighbouring rows can be
    // interpolated linearly). `left` and `right` hold the kept history followed by the
    // current source block, so the kernel needs no boundary handling in the normal case.
    static let maximumSourceFrames = 8192
    private static let phases = 256
    private static let maximumHistory = 192
    private var taps = 32
    private var historyFrames = 40
    private var table: UnsafeMutablePointer<Float>
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: maximumHistory + maximumSourceFrames)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: maximumHistory + maximumSourceFrames)
    /// Delay of the conversion itself, in source frames (half the kernel).
    public var latencySourceFrames: Int { taps / 2 }
    /// Current drift correction in parts per million (diagnostics; written by the IO thread).
    private let correctionBits = vm_counter_create()!
    public var correctionPPM: Double { Double(bitPattern: vm_counter_load(correctionBits)) }

    public init(sourceRate: Double, targetRate: Double) {
        self.sourceSampleRate = max(sourceRate, 8000.0)
        self.targetSampleRate = max(targetRate, 8000.0)
        self.nominalRatio = self.targetSampleRate / self.sourceSampleRate
        self.currentRatio = self.nominalRatio
        for channel in [left, right] { channel.initialize(repeating: 0, count: Self.maximumHistory + Self.maximumSourceFrames) }
        table = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        buildKernel()
    }

    deinit { left.deallocate(); right.deallocate(); table.deallocate(); vm_counter_destroy(correctionBits) }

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
            integral = 0
            smoothedError = 0
            outputFrameRemainder = 0.0
            inputFrameRemainder = 0.0
            sourcePosition = 0
            for channel in [left, right] { channel.update(repeating: 0, count: Self.maximumHistory) }
            buildKernel()
        }
    }

    /// Steers the ratio so that `error` (StereoRingBuffer.playbackError, in frames of a ring
    /// running at `ringRate`) goes to zero. `seconds` is the length of this callback's block.
    ///
    /// Everything is defined in seconds, so the loop behaves the same at every buffer size:
    /// an offset is worked off over about 5 s, and the constant part (the difference between
    /// the two crystals, normally below 100 ppm) is learned within about 20 s. Steady state
    /// moves by a few ppm, far below what can be heard as pitch.
    public func updateDrift(error: Double, ringRate: Double, seconds: Double) {
        guard error.isFinite, seconds > 0, ringRate > 0 else { return }
        smoothedError += (error - smoothedError) * min(1, seconds / 0.5)
        let proportional = smoothedError / (ringRate * 5)
        integral = max(-0.002, min(0.002, integral + proportional * seconds / 20))

        // A fuller producer ring must produce fewer frames (and a fuller consumer
        // ring must consume more frames), hence the subtraction here.
        let correction = max(-0.005, min(0.005, proportional + integral))
        currentRatio = nominalRatio * (1.0 - correction)
        vm_counter_store(correctionBits, (-correction * 1_000_000).bitPattern)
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
        // Kept history, then this block: buffer frame = source frame + historyFrames.
        for frame in 0..<frames { left[historyFrames + frame] = source[frame * 2]; right[historyFrames + frame] = source[frame * 2 + 1] }
        let available = historyFrames + frames
        let half = taps / 2, phases = Self.phases
        let step = 1.0 / currentRatio
        var position = sourcePosition
        // Silence in, silence out: only the read position moves on, as it would otherwise.
        var peaks: (Float, Float) = (0, 0)
        vDSP_maxmgv(left, 1, &peaks.0, vDSP_Length(available)); vDSP_maxmgv(right, 1, &peaks.1, vDSP_Length(available))
        if peaks.0 == 0 && peaks.1 == 0 {
            memset(destination, 0, targetFrames * 2 * MemoryLayout<Float>.size)
            sourcePosition = position + Double(targetFrames) * step - Double(frames)
            return targetFrames
        }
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
            if first >= 0 && first + taps <= available {
                let l = UnsafeRawPointer(left + first), r = UnsafeRawPointer(right + first), k0 = UnsafeRawPointer(c0), k1 = UnsafeRawPointer(c1)
                var sumL = SIMD4<Float>.zero, sumR = SIMD4<Float>.zero
                for offset in stride(from: 0, to: taps * 4, by: 16) { // `taps` is a multiple of 4.
                    let a = k0.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self), b = k1.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self)
                    let kernel = a + (b - a) * blend
                    sumL.addProduct(kernel, l.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self))
                    sumR.addProduct(kernel, r.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self))
                }
                destination[i * 2] = sumL.sum(); destination[i * 2 + 1] = sumR.sum()
            } else {
                // Only when a caller passes frame counts that do not follow
                // outputFrameCount/inputFrameCount: hold the nearest frame.
                var sumL: Float = 0, sumR: Float = 0
                for tap in 0..<taps {
                    let frame = max(0, min(available - 1, first + tap)), kernel = c0[tap] + (c1[tap] - c0[tap]) * blend
                    sumL += left[frame] * kernel; sumR += right[frame] * kernel
                }
                destination[i * 2] = sumL; destination[i * 2 + 1] = sumR
            }
            position += step
        }
        sourcePosition = position - Double(frames)
        memmove(left, left + frames, historyFrames * MemoryLayout<Float>.size)
        memmove(right, right + frames, historyFrames * MemoryLayout<Float>.size)
        return targetFrames
    }
}
