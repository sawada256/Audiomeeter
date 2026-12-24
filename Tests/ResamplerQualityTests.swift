// Run: ./Tests/run_audio_tests.sh
// Quality of the drift-compensating sample rate converter (2026-12 engine review).
import Foundation

@main struct ResamplerQualityTests {
    /// Converts a 0.5-amplitude sine of `frequency` in 512-frame blocks and returns the output (left).
    static func convert(from: Double, to: Double, frequency: Double, blocks: Int = 200) -> [Float] {
        let converter = AdaptiveResampler(sourceRate: from, targetRate: to)
        var input = [Float](repeating: 0, count: 1024), output = [Float](repeating: 0, count: 16384), result = [Float](), phase = 0.0
        for _ in 0..<blocks {
            for frame in 0..<512 { let value = Float(0.5 * sin(phase)); phase += 2 * Double.pi * frequency / from; input[frame * 2] = value; input[frame * 2 + 1] = -value }
            let frames = converter.outputFrameCount(forSourceFrames: 512)
            input.withUnsafeBufferPointer { source in output.withUnsafeMutableBufferPointer { target in
                _ = converter.resample(source: source.baseAddress!, sourceFrames: 512, destination: target.baseAddress!, targetFrames: frames)
            } }
            for frame in 0..<frames { result.append(output[frame * 2]) }
        }
        return Array(result.dropFirst(4000))
    }
    /// Least-squares fit of a sine at `frequency`: (gain in dB re 0.5, dB between it and everything else).
    static func analyse(_ samples: [Float], frequency: Double, rate: Double) -> (gain: Double, snr: Double) {
        let w = 2 * Double.pi * frequency / rate
        var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0, xx = 0.0
        for index in samples.indices {
            let s = sin(w * Double(index)), c = cos(w * Double(index)), value = Double(samples[index])
            ss += s * s; cc += c * c; sc += s * c; xs += value * s; xc += value * c; xx += value * value
        }
        let determinant = ss * cc - sc * sc, a = (xs * cc - xc * sc) / determinant, b = (xc * ss - xs * sc) / determinant
        let tone = a * a * ss + b * b * cc + 2 * a * b * sc
        return (20 * log10((a * a + b * b).squareRoot() / 0.5), 10 * log10(tone / max(xx - tone, 1e-30)))
    }
    static func level(_ samples: [Float]) -> Double {
        20 * log10((samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot() / (0.5 / 2.0.squareRoot()))
    }

    static func main() {
        // Equal nominal rates with a 100 ppm clock correction: what every secondary device runs through.
        // The cubic Hermite kernel measured -1.2 dB / 17 dB SNR at 15 kHz here and modulated the tone by 2.5 dB.
        for (from, to) in [(48004.8, 48000.0), (47995.2, 48000.0), (44100.0, 48000.0), (48000.0, 44100.0), (48000.0, 96000.0), (96000.0, 48000.0), (192000.0, 48000.0)] {
            for frequency in [1000.0, 5000, 10000, 15000, 18000] {
                let output = convert(from: from, to: to, frequency: frequency)
                let (gain, snr) = analyse(output, frequency: frequency, rate: to)
                precondition(abs(gain) < 0.3 && snr > 80, "\(from) -> \(to), \(frequency) Hz: \(gain) dB, SNR \(snr) dB")
            }
        }
        // No slow amplitude modulation of high frequencies while the fraction sweeps.
        let swept = convert(from: 48004.8, to: 48000, frequency: 15000, blocks: 400)
        var lowest = Double.infinity, highest = -Double.infinity
        for start in stride(from: 0, to: swept.count - 512, by: 512) {
            let value = level(Array(swept[start..<(start + 512)])); lowest = min(lowest, value); highest = max(highest, value)
        }
        precondition(highest - lowest < 0.05, "15 kHz level moves by \(highest - lowest) dB with the interpolation phase")
        // Converting down must filter what the target rate cannot carry (was: 0 dB, folded to 18 kHz).
        let aliased = level(convert(from: 96000, to: 48000, frequency: 30000))
        precondition(aliased < -80, "30 kHz at 96 kHz leaves \(aliased) dB of alias at 48 kHz")
        precondition(level(convert(from: 48000, to: 44100, frequency: 23500)) < -30, "23.5 kHz must be attenuated before 44.1 kHz")
        // DC is exact and the delay is the reported half kernel, whatever the block size.
        let converter = AdaptiveResampler(sourceRate: 48000, targetRate: 48000)
        var impulse = [Float](repeating: 0, count: 2048); impulse[200] = 1; impulse[201] = 1
        var output = [Float](repeating: 0, count: 2048)
        var offset = 0
        for frames in [3, 61, 256, 7, 512, 185] {
            impulse.withUnsafeBufferPointer { source in output.withUnsafeMutableBufferPointer { target in
                _ = converter.resample(source: source.baseAddress! + offset * 2, sourceFrames: frames, destination: target.baseAddress! + offset * 2, targetFrames: frames)
            } }
            offset += frames
        }
        let peak = (0..<1024).max { abs(output[$0 * 2]) < abs(output[$1 * 2]) }!
        precondition(peak == 100 + converter.latencySourceFrames && abs(output[peak * 2] - 1) < 0.07, "Impulse at frame \(peak), \(output[peak * 2])")
        let constant = AdaptiveResampler(sourceRate: 44100, targetRate: 48000)
        let flat = [Float](repeating: 0.25, count: 1024)
        for _ in 0..<8 {
            let frames = constant.outputFrameCount(forSourceFrames: 512)
            flat.withUnsafeBufferPointer { source in output.withUnsafeMutableBufferPointer { target in
                _ = constant.resample(source: source.baseAddress!, sourceFrames: 512, destination: target.baseAddress!, targetFrames: frames)
            } }
        }
        precondition((0..<500).allSatisfy { abs(output[$0 * 2] - 0.25) < 0.00001 }, "DC must pass unchanged at every phase")
        print("Resampler quality passed: flat within 0.3 dB to 18 kHz and > 80 dB SNR at 7 ratios, no phase-dependent level, anti-aliasing, delay, DC")
    }
}
