import Foundation
import Accelerate

/// Shared readings floor: "nothing here", instead of -infinity which the UI would have to guard.
enum AnalysisLevel {
    static let floorDB: Float = -120
    /// Settings come from saved preferences and sliders: keep them in range, NaN included.
    static func limited(_ value: Double, _ low: Double, _ high: Double) -> Double { value > low ? min(high, value) : low }
    @inline(__always) static func dB(amplitude: Double) -> Float { amplitude > 1e-6 ? Float(20 * log10(amplitude)) : floorDB }
    @inline(__always) static func dB(power: Double) -> Float { power > 1e-12 ? Float(10 * log10(power)) : floorDB }
}

struct VUConfiguration: Equatable, Sendable {
    enum Ballistics: Equatable, Sendable {
        /// IEC 60268-17: 99 % of a steady tone after 300 ms, 1–1.5 % overshoot, same fall as rise.
        case vu
        /// Quasi-peak programme meters after IEC 60268-10, drawn on the same scale.
        /// Type I integrates over 5 ms and falls 20 dB in 1.7 s, type II over 10 ms and 24 dB in 2.8 s.
        case ppmTypeI, ppmTypeII
        /// The VU movement with another time to 99 % (seconds) and overshoot (0.0125 = 1.25 %).
        case custom(riseTime: Double, overshoot: Double)
    }
    enum Source: Equatable, Sendable {
        case stereo
        /// Both needles show (L + R) / 2, for a single-needle meter.
        case monoSum
    }
    /// Peak level of the sine that reads 0 VU (usually -20, -18, -14 or -12).
    var referenceDBFS = -18.0
    /// Gain in front of the meter only. It moves the needle, not the overload lamp.
    var padDB = 0.0
    var ballistics = Ballistics.vu
    var source = Source.stereo
    /// Sample level that lights the overload lamp, and how long it stays lit.
    var lampDBFS = -1.0
    var lampHoldSeconds = 1.0
}

/// One needle. Feed it audio, read `position`.
///
/// The rectified signal is averaged over steps of 1 ms of *samples*, and the movement
/// (a damped rotating mass on a spring) advances by its exact solution for that step.
/// Steps carry over between calls, so neither the block size nor the UI frame rate has any
/// influence, and the exact solution is stable at every sample rate.
struct VUBallistics {
    /// Top of the scale and position of the upper pin.
    static let maximumVU = 3.0
    /// Deflection 0...1 of a scale mark. The needle is linear in voltage: 0 VU sits at 0.708,
    /// -20 VU at 0.071, and rest (no signal) at 0.
    static func position(vu: Double) -> Double { pow(10, (vu - maximumVU) / 20) }
    static func vu(position: Double) -> Double { position > 0 ? maximumVU + 20 * log10(position) : -.infinity }

    private(set) var sampleRate: Double
    var configuration: VUConfiguration { didSet { if configuration != oldValue { updateCoefficients() } } }

    /// Needle deflection, 0 (rest pin) ... 1 (+3 VU, upper pin).
    var position: Double { min(1, max(0, needle)) }
    var vu: Double { Self.vu(position: position) }
    var isLampLit: Bool { lampSteps > 0 }
    var isAtRest: Bool { needle == 0 && velocity == 0 && envelope == 0 && lampSteps == 0 }

    private var needle = 0.0, velocity = 0.0 // Position units, and per second.
    private var envelope = 0.0               // PPM only.
    private var lampSteps = 0
    // The step in progress.
    private var filled = 0, sum = 0.0, peak: Float = 0
    // Derived from the configuration.
    private var stepFrames = 48, scale = 1.0, lampThreshold: Float = 1, lampHold = 0
    private var m00 = 0.0, m01 = 0.0, m10 = 0.0, m11 = 0.0
    private var attack = 0.0, release = 0.0, isQuasiPeak = false

    init(configuration: VUConfiguration = VUConfiguration(), sampleRate: Double = 48000) {
        self.configuration = configuration
        self.sampleRate = sampleRate
        updateCoefficients()
    }

    /// Restarts the step in progress; the needle keeps its place, as a real one would.
    mutating func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        filled = 0; sum = 0; peak = 0
        updateCoefficients()
    }

    /// Damping ratio and undamped angular frequency for a step response that first reaches
    /// 99 % at `riseTime` and peaks at 1 + `overshoot`.
    static func movement(riseTime: Double, overshoot: Double) -> (damping: Double, omega: Double) {
        let decay = -log(AnalysisLevel.limited(overshoot, 0.0001, 0.5))
        let damping = decay / (Double.pi * Double.pi + decay * decay).squareRoot()
        let damped = (1 - damping * damping).squareRoot()
        // Normalised step response; it rises monotonically up to its peak at pi / damped.
        func response(_ t: Double) -> Double { 1 - exp(-damping * t) * (cos(damped * t) + damping / damped * sin(damped * t)) }
        var low = 0.0, high = Double.pi / damped
        for _ in 0..<60 { let middle = (low + high) / 2; if response(middle) < 0.99 { low = middle } else { high = middle } }
        return (damping, high / AnalysisLevel.limited(riseTime, 0.005, 60))
    }

    private mutating func updateCoefficients() {
        stepFrames = max(1, Int((sampleRate / 1000).rounded()))
        let dt = Double(stepFrames) / sampleRate
        let reference = pow(10, AnalysisLevel.limited(configuration.referenceDBFS, -80, 40) / 20)
        // Volts of the detector -> deflection. The mean of a rectified sine is 2 / pi of its peak.
        let deflection = Self.position(vu: 0) * pow(10, AnalysisLevel.limited(configuration.padDB, -80, 80) / 20) / reference
        lampThreshold = Float(pow(10, configuration.lampDBFS / 20))
        lampHold = max(1, Int((AnalysisLevel.limited(configuration.lampHoldSeconds, 0, 3600) / dt).rounded()))
        isQuasiPeak = false
        var rise = 0.3, overshoot = 0.0125
        switch configuration.ballistics {
        case .vu: break
        case .custom(let time, let amount): rise = time; overshoot = amount
        case .ppmTypeI: usePPM(attackSeconds: Self.ppmAttackI, fallDBPerSecond: 20 / 1.7, steady: Self.ppmSteadyI)
        case .ppmTypeII: usePPM(attackSeconds: Self.ppmAttackII, fallDBPerSecond: 24 / 2.8, steady: Self.ppmSteadyII)
        }
        if isQuasiPeak { scale *= deflection; return }
        envelope = 0
        scale = deflection * .pi / 2
        let (damping, omega) = Self.movement(riseTime: rise, overshoot: overshoot)
        let damped = omega * (1 - damping * damping).squareRoot(), sigma = damping * omega
        let decay = exp(-sigma * dt), c = cos(damped * dt), s = sin(damped * dt)
        m00 = decay * (c + sigma / damped * s); m01 = decay * s / damped
        m10 = -decay * omega * omega / damped * s; m11 = decay * (c - sigma / damped * s)
    }

    // One-pole charge times that give IEC 60268-10's -2 dB for a 5 / 10 ms burst of 5 kHz,
    // and what the detector then settles at for a steady sine of peak 1.
    private static let ppmAttackI = 0.001361, ppmSteadyI = 0.9792
    private static let ppmAttackII = 0.002771, ppmSteadyII = 0.9730
    private mutating func usePPM(attackSeconds: Double, fallDBPerSecond: Double, steady: Double) {
        isQuasiPeak = true
        attack = 1 - exp(-1 / (sampleRate * attackSeconds))
        release = pow(10, -fallDBPerSecond / 20 / sampleRate)
        scale = 1 / steady
    }

    /// `samples` must be finite (see AnalysisBlock).
    mutating func process(_ samples: UnsafePointer<Float>, frames: Int) {
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, stepFrames - filled)
            let chunk = samples + offset
            var highest: Float = 0
            vDSP_maxmgv(chunk, 1, &highest, vDSP_Length(count))
            peak = max(peak, highest)
            if isQuasiPeak {
                if highest > 0 || envelope > 0 {
                    for i in 0..<count {
                        let value = Double(abs(chunk[i]))
                        envelope *= release
                        if value > envelope { envelope += (value - envelope) * attack }
                    }
                }
            } else {
                var magnitude: Float = 0
                vDSP_svemg(chunk, 1, &magnitude, vDSP_Length(count))
                sum += Double(magnitude)
            }
            filled += count; offset += count
            if filled == stepFrames { step() }
        }
    }

    private mutating func step() {
        if peak >= lampThreshold { lampSteps = lampHold } else if lampSteps > 0 { lampSteps -= 1 }
        if isQuasiPeak {
            if envelope < 1e-7 { envelope = 0 }
            needle = min(1, envelope * scale); velocity = 0
        } else {
            // The driver amplifier saturates too: more than 3x full scale only slams the pin harder.
            let target = min(3, sum / Double(stepFrames) * scale)
            let error = needle - target
            needle = target + m00 * error + m01 * velocity
            velocity = m10 * error + m11 * velocity
            if needle >= 1 { needle = 1; strikePin(outward: velocity > 0) }
            if needle <= 0 { needle = 0; strikePin(outward: velocity < 0) }
            if target < 1e-7, needle < 1e-5, abs(velocity) < 1e-3 { needle = 0; velocity = 0 }
        }
        filled = 0; sum = 0; peak = 0
    }

    /// The pins return a quarter of the speed: one small visible bounce, then the needle leans on it.
    private mutating func strikePin(outward: Bool) {
        guard outward else { return }
        velocity = abs(velocity) < 0.05 ? 0 : -velocity * 0.25
    }
}

struct VUReading: Equatable, Sendable {
    struct Needle: Equatable, Sendable {
        /// 0 (rest) ... 1 (+3 VU, upper pin); draw scale marks at VUBallistics.position(vu:).
        var position: Float = 0
        /// The same as a number, AnalysisLevel.floorDB at rest.
        var vu: Float = AnalysisLevel.floorDB
        /// Overload lamp.
        var isLampLit = false
    }
    var left = Needle(), right = Needle()
}

/// The two needles of a bus.
final class VUMeter {
    private var left: VUBallistics, right: VUBallistics
    private var sum: [Float] = []
    var configuration: VUConfiguration { didSet { left.configuration = configuration; right.configuration = configuration } }

    init(configuration: VUConfiguration = VUConfiguration(), sampleRate: Double = 48000) {
        self.configuration = configuration
        left = VUBallistics(configuration: configuration, sampleRate: sampleRate); right = left
    }
    func prepare(sampleRate: Double) { left.prepare(sampleRate: sampleRate); right.prepare(sampleRate: sampleRate) }

    func process(left l: UnsafePointer<Float>, right r: UnsafePointer<Float>, frames: Int) {
        guard configuration.source == .monoSum else {
            left.process(l, frames: frames); right.process(r, frames: frames)
            return
        }
        if sum.count < frames { sum = [Float](repeating: 0, count: frames) }
        var half: Float = 0.5
        vDSP_vasm(l, 1, r, 1, &half, &sum, 1, vDSP_Length(frames))
        left.process(sum, frames: frames)
        right = left
    }

    var reading: VUReading {
        func value(_ needle: VUBallistics) -> VUReading.Needle {
            .init(position: Float(needle.position), vu: max(AnalysisLevel.floorDB, Float(needle.vu)), isLampLit: needle.isLampLit)
        }
        return VUReading(left: value(left), right: value(right))
    }
}
