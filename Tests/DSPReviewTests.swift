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

    static func main() {
        pitchPadAtZeroIsAPlainDelay()
        print("DSP review tests passed: pitch pad at 0 semitones")
    }
}
