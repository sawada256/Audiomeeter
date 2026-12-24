// Run: ./Tests/run_audio_tests.sh
// Regression tests for the 2026-12 engine review: DSP blocks on their own.
import Foundation

@main struct DSPReviewTests {
    /// PITCH pad brought back to exactly 0 (double-click reset) must be a plain delay
    /// of the reported latency, whatever phase the shifter stopped at.
    static func pitchPadAtZeroIsAPlainDelay() {
        for (rate, smooth) in [(Float(48000), false), (48000, true), (44100, false), (96000, false)] {
            for movedBlocks in [0, 37, 53, 111] {
                let pad = InputPadDSP(), frames = 256
                let latency = InputPadDSP.latencyFrames(mode: .pitch, smooth: smooth, rate: rate)
                var input = [Float](), output = [Float](), seed: UInt32 = 12345
                func block(_ x: Float) {
                    var buffer = [Float](repeating: 0, count: frames * 2)
                    for frame in 0..<frames {
                        seed = seed &* 1664525 &+ 1013904223
                        let value = Float(seed >> 8) / Float(1 << 24) - 0.5 // White noise: every comb notch shows.
                        buffer[frame * 2] = value; buffer[frame * 2 + 1] = -value
                    }
                    input += stride(from: 0, to: frames * 2, by: 2).map { buffer[$0] }
                    buffer.withUnsafeMutableBufferPointer { pad.process(buffer: $0.baseAddress!, frames: frames, rate: rate, mode: .pitch, state: PadState(x: x, y: 0), smooth: smooth) }
                    output += stride(from: 0, to: frames * 2, by: 2).map { buffer[$0] }
                }
                for _ in 0..<movedBlocks { block(0.3) }
                for _ in 0..<40 { block(0) }
                // Skip the 5 ms fade to the centre tap, then compare sample by sample.
                let start = (movedBlocks + 8) * frames
                for index in start..<output.count {
                    precondition(abs(output[index] - input[index - latency]) < 0.0001,
                                 "rate \(rate) smooth \(smooth) moved \(movedBlocks): frame \(index) is \(output[index]), expected the input \(latency) frames earlier (\(input[index - latency]))")
                }
            }
        }
        // Leaving 0 again must not click: the first samples continue the delayed input.
        let pad = InputPadDSP(), frames = 256
        var previous: Float = 0, largest: Float = 0, phase: Float = 0
        for index in 0..<80 {
            var buffer = [Float](repeating: 0, count: frames * 2)
            for frame in 0..<frames { phase += 2 * Float.pi * 200 / 48000; buffer[frame * 2] = 0.5 * sinf(phase); buffer[frame * 2 + 1] = buffer[frame * 2] }
            let x: Float = index < 20 ? 0.4 : index < 50 ? 0 : -0.4
            buffer.withUnsafeMutableBufferPointer { pad.process(buffer: $0.baseAddress!, frames: frames, rate: 48000, mode: .pitch, state: PadState(x: x, y: 0), smooth: false) }
            if index >= 15 { for frame in 0..<frames { largest = max(largest, abs(buffer[frame * 2] - previous)); previous = buffer[frame * 2] } }
            else { previous = buffer[(frames - 1) * 2] }
        }
        // A 200 Hz sine at 0.5 moves 0.013 per sample; shifted up 0.4 octaves, 0.018.
        precondition(largest < 0.03, "Entering or leaving 0 semitones steps by \(largest) in one sample")
    }

    /// Low filters at high sample rates must be the filter that was asked for.
    static func lowFiltersAreAccurateAtHighRates() {
        /// Gain in dB of the running filter for a sine, by correlation over the last second.
        func measured(_ rate: Double, _ frequency: Double, _ configure: (inout BiquadFilter) -> Void) -> Double {
            var filter = BiquadFilter(); configure(&filter)
            let count = Int(rate * 2)
            var buffer = [Float](repeating: 0, count: count * 2)
            for index in 0..<count { buffer[index * 2] = Float(0.5 * sin(2 * Double.pi * frequency * Double(index) / rate)) }
            buffer.withUnsafeMutableBufferPointer { pointer in
                var offset = 0
                while offset < count { let frames = min(480, count - offset); filter.processBlock(pointer.baseAddress! + offset * 2, frames: frames); offset += frames }
            }
            var sine = 0.0, cosine = 0.0
            for index in (count / 2)..<count {
                let phase = 2 * Double.pi * frequency * Double(index) / rate
                sine += Double(buffer[index * 2]) * sin(phase); cosine += Double(buffer[index * 2]) * cos(phase)
            }
            return 20 * log10(2 * (sine * sine + cosine * cosine).squareRoot() / Double(count - count / 2) / 0.5)
        }
        /// Cookbook peaking response in Double.
        func ideal(_ rate: Double, _ centre: Double, _ frequency: Double) -> Double {
            let A = pow(10, 12.0 / 40), w0 = 2 * Double.pi * centre / rate, alpha = sin(w0) / 8, a0 = 1 + alpha / A
            let b = [(1 + alpha * A) / a0, -2 * cos(w0) / a0, (1 - alpha * A) / a0], a = [1, -2 * cos(w0) / a0, (1 - alpha / A) / a0]
            let w = 2 * Double.pi * frequency / rate
            let numerator = pow(b[0] + b[1] * cos(w) + b[2] * cos(2 * w), 2) + pow(b[1] * sin(w) + b[2] * sin(2 * w), 2)
            let denominator = pow(a[0] + a[1] * cos(w) + a[2] * cos(2 * w), 2) + pow(a[1] * sin(w) + a[2] * sin(2 * w), 2)
            return 10 * log10(numerator / denominator)
        }
        for rate in [48000.0, 96000, 192000] {
            for frequency in [16.0, 20, 25] {
                let actual = measured(rate, frequency) { $0.setPeaking(sampleRate: Float(rate), freqHz: 20, Q: 4, gainDB: 12) }
                precondition(abs(actual - ideal(rate, 20, frequency)) < 0.05,
                             "+12 dB Q 4 peak at 20 Hz, \(Int(rate)) Hz: \(actual) dB at \(frequency) Hz, expected \(ideal(rate, 20, frequency))")
            }
            // 12 dB/octave high-pass at 30 Hz: -3.01 dB at the corner, -12.3 dB an octave below.
            let corner = measured(rate, 30) { $0.setHighPass(sampleRate: Float(rate), freqHz: 30, Q: 0.707) }
            let below = measured(rate, 15) { $0.setHighPass(sampleRate: Float(rate), freqHz: 30, Q: 0.707) }
            precondition(abs(corner + 3.01) < 0.05 && abs(below + 12.31) < 0.05, "30 Hz high-pass at \(Int(rate)) Hz: \(corner) dB, \(below) dB")
        }
    }

    static func main() {
        pitchPadAtZeroIsAPlainDelay()
        lowFiltersAreAccurateAtHighRates()
        print("DSP review tests passed: pitch pad at 0 semitones, low filters at 96/192 kHz")
    }
}
