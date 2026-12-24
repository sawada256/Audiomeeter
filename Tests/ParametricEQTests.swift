import Foundation

/// Bus EQ: the sound must match the drawn curve, M/S must separate, and nothing may click.
@main struct ParametricEQTests {
    static func run(_ eq: ParametricEQ, _ config: MasterEQConfig, _ samples: inout [Float], rate: Float, block: Int = 256, enabled: Bool = true) {
        samples.withUnsafeMutableBufferPointer { buffer in
            var frame = 0
            while frame < buffer.count / 2 {
                let count = min(block, buffer.count / 2 - frame)
                eq.update(config: config, enabled: enabled, sampleRate: rate)
                eq.process(buffer: buffer.baseAddress! + frame * 2, frames: count)
                frame += count
            }
        }
    }
    /// Gain in dB of a steady sine, by correlation after settling.
    static func measure(_ config: MasterEQConfig, frequency: Double, rate: Double, right: Float = 1) -> (left: Double, right: Double) {
        let settle = Int(rate), cycles = max(1, (frequency * 0.5).rounded()), window = Int((cycles / frequency * rate).rounded())
        var samples = [Float](repeating: 0, count: (settle + window) * 2)
        for i in 0..<settle + window { let v = Float(sin(2 * .pi * frequency * Double(i) / rate) * 0.25); samples[i * 2] = v; samples[i * 2 + 1] = v * right }
        run(ParametricEQ(), config, &samples, rate: Float(rate))
        func level(_ channel: Int) -> Double {
            var re = 0.0, im = 0.0
            for i in settle..<settle + window { let w = 2 * .pi * frequency * Double(i) / rate, v = Double(samples[i * 2 + channel]); re += v * cos(w); im += v * sin(w) }
            return 20 * log10(max(1e-9, (re * re + im * im).squareRoot() * 2 / Double(window) / 0.25))
        }
        return (level(0), level(1))
    }
    static func band(_ type: FilterType, _ frequency: Float, _ gain: Float = 0, _ q: Float = 1, slope: Int? = nil) -> EQBandConfig {
        var band = EQBandConfig(id: 0, type: type, freqHz: frequency, gainDB: gain, q: q); band.slope = slope; return band
    }
    static func config(_ bands: [EQBandConfig], mid: [EQBandConfig]? = nil, side: [EQBandConfig]? = nil) -> MasterEQConfig {
        var config = MasterEQConfig(isEnabled: true); config.bands = bands; config.midBands = mid; config.sideBands = side; return config
    }

    static func main() throws {
        // 1. What is heard is what is drawn, for every type, slope and rate.
        let shapes = [band(.peaking, 1000, 9, 2), band(.peaking, 35, -12, 4), band(.lowShelf, 80, 6, 0.707), band(.lowShelf, 120, -8, 1.4), band(.highShelf, 8000, 7, 0.4),
                      band(.notch, 1000, 0, 4), band(.highPass, 80, 0, 0.707), band(.highPass, 30, 0, 0.707, slope: 4), band(.lowPass, 5000, 0, 2, slope: 3), band(.highPass, 100, 0, 1.5, slope: 2)]
        for rate in [44100.0, 48000, 96000, 192000] {
            for shape in shapes {
                for frequency in [40.0, 100, 700, 3000, 12000] {
                    let drawn = Double(ParametricEQ.responseDB([shape], frequency: Float(frequency), sampleRate: Float(rate)))
                    if drawn < -60 { continue }
                    let heard = measure(config([shape]), frequency: frequency, rate: rate).left
                    precondition(abs(drawn - heard) < 0.03, "\(shape.type) \(shape.freqHz) Hz at \(frequency) Hz / \(rate): drawn \(drawn), heard \(heard)")
                }
            }
        }
        // 2. Cut filters: every slope is -3 dB at the cutoff with the default Q, and as steep as labelled.
        for slope in 1...4 {
            let cut = [band(.highPass, 1000, 0, 0.70710678, slope: slope)]
            precondition(abs(ParametricEQ.responseDB(cut, frequency: 1000, sampleRate: 96000) + 3.0103) < 0.01)
            let octave = ParametricEQ.responseDB(cut, frequency: 400, sampleRate: 96000) - ParametricEQ.responseDB(cut, frequency: 200, sampleRate: 96000)
            precondition(abs(octave - Float(12 * slope)) < 0.3, "\(slope): \(octave)")
        }
        // 3. Saved settings of earlier versions keep their sound: same response as the strip
        // EQ's filters, which still use the original formulas.
        for (type, frequency, gain, q) in [(FilterType.peaking, Float(2500), Float(-8), Float(1)), (.lowShelf, 80, 6, 0.707), (.highShelf, 12000, -10, 0.707), (.highPass, 80, 0, 0.707), (.lowPass, 9000, 0, 1.2)] {
            var old = BiquadFilter(); old.configure(type: type, sampleRate: 48000, freqHz: frequency, gainDB: gain, q: q)
            for f: Float in [60, 200, 1000, 4000, 15000] {
                let difference = abs(old.frequencyResponseDB(freq: f, sampleRate: 48000) - ParametricEQ.responseDB([band(type, frequency, gain, q)], frequency: f, sampleRate: 48000))
                precondition(difference < 0.05 || ParametricEQ.responseDB([band(type, frequency, gain, q)], frequency: f, sampleRate: 48000) < -34, "\(type) \(f): \(difference)")
            }
        }
        // 4. M/S: a mid band leaves a pure side signal alone and the other way round; one
        // channel alone holds both halves.
        let bell = [band(.peaking, 1000, 12, 1)]
        precondition(abs(measure(config([], mid: bell), frequency: 1000, rate: 48000, right: 1).left - 12) < 0.02)
        precondition(abs(measure(config([], mid: bell), frequency: 1000, rate: 48000, right: -1).left) < 0.001)
        precondition(abs(measure(config([], side: bell), frequency: 1000, rate: 48000, right: 1).left) < 0.001)
        precondition(abs(measure(config([], side: bell), frequency: 1000, rate: 48000, right: -1).right - 12) < 0.02)
        let both = measure(config(bell, mid: bell, side: bell), frequency: 1000, rate: 48000, right: 1)
        precondition(abs(both.left - 24) < 0.03 && abs(both.right - 24) < 0.03, "Layers must run in series")
        // 5. Nothing active: not one bit changes. Also after switching off, once faded out.
        let noise = (0..<9600).map { _ in Float.random(in: -1...1) }
        for neutral in [MasterEQConfig(isEnabled: true), config([]), config([], mid: [band(.peaking, 100, 0)], side: [])] {
            var samples = noise; run(ParametricEQ(), neutral, &samples, rate: 48000); precondition(samples == noise)
        }
        let eq = ParametricEQ(); var samples = noise
        run(eq, config(bell, mid: bell), &samples, rate: 48000); precondition(samples != noise)
        samples = noise; run(eq, config(bell, mid: bell), &samples, rate: 48000, enabled: false)
        precondition(Array(samples[2000...]) == Array(noise[2000...]) && samples != noise, "Off must fade to the untouched signal")
        // 6. Edits glide equally at any block size. A click is broadband: with a 100 Hz sine
        // the second difference of the output shows it far above the signal's own.
        var roughness = [Float]()
        for block in [16, 64, 256] {
            let eq = ParametricEQ(); var last: Float = 0, before: Float = 0, largest: Float = 0, phase = 0.0
            for step in 0..<400 {
                var shape = band(.peaking, step % 2 == 0 ? 200 : 400, step % 3 == 0 ? 12 : -12, 1); shape.isEnabled = step % 5 != 0
                let settings = config([shape], mid: step % 7 == 0 ? [shape] : nil)
                var samples = [Float](repeating: 0, count: 1024 * 2)
                for i in 0..<1024 { phase += 2 * .pi * 100 / 48000; samples[i * 2] = Float(sin(phase)) * 0.1; samples[i * 2 + 1] = samples[i * 2] }
                run(eq, settings, &samples, rate: 48000, block: block, enabled: step % 11 != 0)
                for i in 0..<1024 { let now = samples[i * 2]; if step > 0 { largest = max(largest, abs(now - 2 * last + before)) }; before = last; last = now }
            }
            roughness.append(largest)
        }
        // Measured: 0.003 with the 10 ms glide, 0.43 without one.
        precondition(roughness.allSatisfy { $0 < 0.01 }, "Clicks: \(roughness)")
        precondition(roughness.max()! < roughness.min()! * 1.5, "The glide must not depend on the block size: \(roughness)")
        // 7. Hostile values must neither blow up nor stick.
        for bad in [band(.peaking, .nan, 12, 1), band(.lowShelf, 0, 24, 0), band(.highPass, 1e9, 0, .infinity, slope: 99), band(.peaking, 20, .nan, -1)] {
            var samples = noise; let eq = ParametricEQ(); run(eq, config([bad], mid: [bad], side: [bad]), &samples, rate: 44100)
            precondition(samples.allSatisfy { $0.isFinite && abs($0) < 5000 }, "\(bad)")
            samples = [Float](repeating: 0, count: 96000); samples[0] = .nan; run(eq, config(bell), &samples, rate: 44100)
            precondition(samples[90000...].allSatisfy { $0 == 0 || abs($0) < 1e-6 }, "NaN must not stay in the filter")
        }
        // 8. More bands than supported are ignored, not a crash.
        var many = noise; run(ParametricEQ(), config((0..<40).map { band(.peaking, Float(50 * ($0 + 1)), 1) }), &many, rate: 48000); precondition(many.allSatisfy(\.isFinite))
        // 9. Settings files: old ones load, and without M/S nothing new is written.
        let old = #"{"isEnabled":true,"bands":[{"id":0,"type":"Low Shelf","freqHz":80,"gainDB":3,"q":0.707,"isEnabled":true}]}"#
        let decoded = try JSONDecoder().decode(MasterEQConfig.self, from: Data(old.utf8))
        precondition(decoded.midBands == nil && decoded.bands[0].slope == nil && decoded.bands[0].sections == 1)
        let written = String(decoding: try JSONEncoder().encode(MasterEQConfig()), as: UTF8.self)
        precondition(!written.contains("midBands") && !written.contains("slope"))
        // 10. Cost of a full EQ (36 bands).
        let full = config((0..<12).map { band(.peaking, Float(100 * ($0 + 1)), 3) }, mid: (0..<12).map { band(.peaking, Float(100 * ($0 + 1)), 3) }, side: (0..<12).map { band(.peaking, Float(100 * ($0 + 1)), 3) })
        var second = (0..<96000).map { _ in Float.random(in: -0.1...0.1) }; let heavy = ParametricEQ()
        let start = DispatchTime.now().uptimeNanoseconds; run(heavy, full, &second, rate: 48000, block: 64)
        print(String(format: "ParametricEQTests passed; 36 bands use %.2f%% of one core at 48 kHz", Double(DispatchTime.now().uptimeNanoseconds - start) / 1e7))
    }
}
