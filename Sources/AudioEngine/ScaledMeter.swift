import Foundation
import Accelerate

struct ScaledMeterConfiguration: Equatable, Sendable {
    /// Time constant of the RMS average.
    var rmsSeconds = 0.3
    /// Adds 3.01 dB to the RMS so that a full-scale sine reads 0 (AES17), instead of -3.01.
    var rmsReadsSineAsPeak = false
    /// How fast the peak bar and, after its hold time, the peak-hold mark fall.
    var decayDBPerSecond = 20.0
    /// .infinity keeps the mark until resetPeaks().
    var holdSeconds = 1.5
    /// A sample at or above this counts as clipped.
    var clipDBFS = 0.0
}

struct ScaledMeterReading: Equatable, Sendable {
    struct Channel: Equatable, Sendable {
        var peakDB = AnalysisLevel.floorDB
        var rmsDB = AnalysisLevel.floorDB
        var holdDB = AnalysisLevel.floorDB
        /// Highest sample since the last resetPeaks().
        var maximumDB = AnalysisLevel.floorDB
        /// Runs of consecutive clipped samples since the last resetPeaks().
        var clips = 0
    }
    var left = Channel(), right = Channel()
}

/// Sample peak, RMS, peak hold and clip counter. Advances in 1 ms steps, like VUBallistics.
final class ScaledMeter {
    private struct Channel {
        var sum = 0.0, stepPeak: Float = 0
        var meanSquare = 0.0, peak = 0.0, hold = 0.0, holdLeft = 0.0, maximum = 0.0
        var clips = 0, wasClipped = false
    }
    var configuration: ScaledMeterConfiguration { didSet { if configuration != oldValue { updateCoefficients() } } }
    private var sampleRate: Double
    private var left = Channel(), right = Channel()
    private var filled = 0, stepFrames = 48, stepSeconds = 0.001
    private var fall = 1.0, smoothing = 1.0, clipLevel: Float = 1

    init(configuration: ScaledMeterConfiguration = ScaledMeterConfiguration(), sampleRate: Double = 48000) {
        self.configuration = configuration
        self.sampleRate = sampleRate
        updateCoefficients()
    }
    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        filled = 0
        left.sum = 0; left.stepPeak = 0; right.sum = 0; right.stepPeak = 0
        updateCoefficients()
    }
    private func updateCoefficients() {
        stepFrames = max(1, Int((sampleRate / 1000).rounded()))
        stepSeconds = Double(stepFrames) / sampleRate
        fall = pow(10, -AnalysisLevel.limited(configuration.decayDBPerSecond, 0, 10_000) * stepSeconds / 20)
        smoothing = 1 - exp(-stepSeconds / AnalysisLevel.limited(configuration.rmsSeconds, 0.001, 60))
        clipLevel = Float(pow(10, configuration.clipDBFS / 20))
    }

    /// Clears the hold marks, maxima and clip counters.
    func resetPeaks() {
        func clear(_ channel: inout Channel) { channel.hold = 0; channel.holdLeft = 0; channel.maximum = 0; channel.clips = 0 }
        clear(&left); clear(&right)
    }

    /// Inputs must be finite (see AnalysisBlock).
    func process(left l: UnsafePointer<Float>, right r: UnsafePointer<Float>, frames: Int) {
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, stepFrames - filled)
            accumulate(&left, l + offset, count); accumulate(&right, r + offset, count)
            filled += count; offset += count
            if filled == stepFrames { step(&left); step(&right); filled = 0 }
        }
    }
    @inline(__always) private func accumulate(_ channel: inout Channel, _ samples: UnsafePointer<Float>, _ count: Int) {
        var highest: Float = 0, squares: Float = 0
        vDSP_maxmgv(samples, 1, &highest, vDSP_Length(count))
        vDSP_svesq(samples, 1, &squares, vDSP_Length(count))
        channel.sum += Double(squares)
        channel.stepPeak = max(channel.stepPeak, highest)
        guard highest >= clipLevel else { channel.wasClipped = false; return }
        for i in 0..<count {
            let clipped = abs(samples[i]) >= clipLevel
            if clipped && !channel.wasClipped { channel.clips += 1 }
            channel.wasClipped = clipped
        }
    }
    @inline(__always) private func step(_ channel: inout Channel) {
        channel.meanSquare += (channel.sum / Double(stepFrames) - channel.meanSquare) * smoothing
        if channel.meanSquare < 1e-14 { channel.meanSquare = 0 }
        let value = Double(channel.stepPeak)
        channel.peak = max(value, channel.peak * fall)
        if channel.peak < 1e-7 { channel.peak = 0 }
        channel.maximum = max(channel.maximum, value)
        if value >= channel.hold && value > 0 {
            channel.hold = value; channel.holdLeft = max(0, configuration.holdSeconds)
        } else if channel.holdLeft > 0 {
            channel.holdLeft -= stepSeconds
        } else {
            channel.hold = max(channel.peak, channel.hold * fall)
            if channel.hold < 1e-7 { channel.hold = 0 }
        }
        channel.sum = 0; channel.stepPeak = 0
    }

    var reading: ScaledMeterReading {
        let gain = configuration.rmsReadsSineAsPeak ? 2.0 : 1.0
        func value(_ channel: Channel) -> ScaledMeterReading.Channel {
            .init(peakDB: AnalysisLevel.dB(amplitude: channel.peak), rmsDB: AnalysisLevel.dB(power: channel.meanSquare * gain),
                  holdDB: AnalysisLevel.dB(amplitude: channel.hold), maximumDB: AnalysisLevel.dB(amplitude: channel.maximum), clips: channel.clips)
        }
        return ScaledMeterReading(left: value(left), right: value(right))
    }
}
