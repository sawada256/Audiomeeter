import Foundation
import VMNative

/// Stereo test signals and helpers. Levels are the peak of each channel in dBFS.
private struct Tone {
    var db: Double?          // nil = silence
    var seconds: Double
}
private func amplitude(_ db: Double) -> Double { pow(10, db / 20) }
/// precondition() drops its message in -O builds, and these tests need -O to be quick.
private func fail(_ message: String, _ line: UInt) -> Never {
    FileHandle.standardError.write(Data("BusAnalysisTests.swift:\(line): \(message)\n".utf8)); exit(1)
}
private func require(_ condition: Bool, _ message: @autoclosure () -> String = "failed", line: UInt = #line) { if !condition { fail(message(), line) } }
private func check(_ value: Double, _ expected: Double, _ tolerance: Double, _ what: String, line: UInt = #line) {
    require(abs(value - expected) <= tolerance, "\(what): \(value), expected \(expected) ±\(tolerance)", line: line)
}
private func check(_ value: Float?, _ expected: Double, _ tolerance: Double, _ what: String, line: UInt = #line) {
    guard let value else { fail("\(what): no value", line) }
    check(Double(value), expected, tolerance, what, line: line)
}

/// Phase-continuous sine segments, fed in blocks. `eachBlock` receives the time after the block.
private func render(_ tones: [Tone], rate: Double, frequency: Double = 1000, left: Double = 1, right: Double = 1, block: Int = 480,
                    _ sink: (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void, eachBlock: (Double) -> Void = { _ in }) {
    var l = [Float](repeating: 0, count: block), r = l, filled = 0, index = 0
    for tone in tones {
        let gain = tone.db.map(amplitude) ?? 0
        for _ in 0..<Int((tone.seconds * rate).rounded()) {
            let value = gain * sin(2 * .pi * frequency * Double(index) / rate)
            l[filled] = Float(value * left); r[filled] = Float(value * right)
            filled += 1; index += 1
            if filled == block { sink(l, r, block); filled = 0; eachBlock(Double(index) / rate) }
        }
    }
    if filled > 0 { sink(l, r, filled); eachBlock(Double(index) / rate) }
}
private func loudness(_ tones: [Tone], rate: Double = 48000, frequency: Double = 1000, left: Double = 1, right: Double = 1, block: Int = 480,
                      eachBlock: (Double, LoudnessMeter) -> Void = { _, _ in }) -> LoudnessReading {
    let meter = LoudnessMeter(configuration: .init(measuresTruePeak: false), sampleRate: rate)
    render(tones, rate: rate, frequency: frequency, left: left, right: right, block: block, { meter.process(left: $0, right: $1, frames: $2) }, eachBlock: { eachBlock($0, meter) })
    return meter.reading
}
private struct Random { // xorshift64*, so every run uses the same noise.
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    mutating func next() -> Float {
        state ^= state >> 12; state ^= state << 25; state ^= state >> 27
        return Float(Double((state &* 2_685_821_657_736_338_717) >> 11) / 9_007_199_254_740_992 * 2 - 1)
    }
}

@main struct BusAnalysisTests {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        vuMovement()
        vuScaleAndLamp()
        ppm()
        kWeighting()
        loudnessTech3341()
        loudnessRangeTech3342()
        loudnessControls()
        truePeak()
        stereoImage()
        levels()
        tapGating()
        tapRace()
        analyzer()
        analyzerTimer()
        brokenInput()
        silence()
        if CommandLine.arguments.contains("--benchmark") { benchmark() }
        print("Bus analysis passed")
    }

    // MARK: VU

    /// Needle position after every millisecond of a tone followed by silence.
    static func needle(rate: Double, block: Int, toneSeconds: Double = 2, silenceSeconds: Double = 1) -> [Double] {
        var vu = VUBallistics(configuration: VUConfiguration(referenceDBFS: -18), sampleRate: rate)
        var curve: [Double] = []
        let step = rate / 1000
        var fed = 0.0
        render([Tone(db: -18, seconds: toneSeconds), Tone(db: nil, seconds: silenceSeconds)], rate: rate, block: block) { l, _, frames in
            vu.process(l, frames: frames); fed += Double(frames)
            while Double(curve.count + 1) * step <= fed { curve.append(vu.position) }
        }
        return curve
    }
    static func vuMovement() {
        let zero = VUBallistics.position(vu: 0)
        for rate in [44100.0, 48000, 96000, 192000] {
            let curve = needle(rate: rate, block: 1)
            let settled = curve[1900]
            // 48 samples per cycle average 0.14 % below the continuous sine: 0.012 dB.
            check(settled, zero, 0.0015, "A sine at the reference level reads 0 VU at \(rate)")
            let rise = curve.firstIndex { $0 >= 0.99 * settled }! + 1
            check(Double(rise), 300, 3, "VU rise to 99 % at \(rate) (ms)")
            let overshoot = curve[0..<1900].max()! / settled - 1
            require(overshoot >= 0.01 && overshoot <= 0.015, "VU overshoot \(overshoot)")
            let fall = curve[2000...].firstIndex { $0 <= 0.01 * settled }! - 2000 + 1
            check(Double(fall), Double(rise), 3, "VU falls as fast as it rises (ms)")
            print(String(format: "VU %6.0f Hz: 99 %% after %d ms, overshoot %.2f %%, fall %d ms, settles at %+.3f VU", rate, rise, overshoot * 100, fall, VUBallistics.vu(position: settled)))
        }
        // The block size decides only when the result becomes visible, never what it is.
        let reference = needle(rate: 48000, block: 1)
        for block in [32, 511, 512, 4096] {
            var vu = VUBallistics(configuration: VUConfiguration(referenceDBFS: -18), sampleRate: 48000)
            var fed = 0, worst = 0.0
            render([Tone(db: -18, seconds: 1), Tone(db: nil, seconds: 0.5)], rate: 48000, block: block) { l, _, frames in
                vu.process(l, frames: frames); fed += frames
                if fed >= 48 && fed / 48 <= 1000 { worst = max(worst, abs(vu.position - reference[fed / 48 - 1])) }
            }
            require(worst < 1e-6, "Block size \(block) changed the needle by \(worst)")
        }
        // The sample rate may only change rounding.
        let high = needle(rate: 192000, block: 64), low = needle(rate: 44100, block: 64)
        let difference = zip(high, low).map { abs($0 - $1) }.max()!
        require(difference < 0.006, "Sample rate changes the movement by \(difference)")
        for (time, amount) in [(0.1, 0.02), (1.0, 0.05), (0.3, 0.0)] { // Custom movements stay stable and settle.
            var vu = VUBallistics(configuration: VUConfiguration(referenceDBFS: -18, ballistics: .custom(riseTime: time, overshoot: amount)), sampleRate: 96000)
            var atRise = 0.0
            render([Tone(db: -18, seconds: 6)], rate: 96000, block: 96, { l, _, n in vu.process(l, frames: n) }) { if $0 <= time + 0.0005 { atRise = vu.position } }
            check(atRise / zero, 0.99, 0.02, "Custom rise time \(time)")
            check(vu.position, zero, 0.001, "Custom movement settles")
        }
    }
    static func vuScaleAndLamp() {
        check(VUBallistics.position(vu: 0), 0.708, 0.001, "0 VU mark")
        check(VUBallistics.position(vu: 3), 1, 1e-12, "+3 VU mark")
        check(VUBallistics.position(vu: -20), 0.0708, 0.001, "-20 VU mark")
        func settle(_ configuration: VUConfiguration, _ db: Double, seconds: Double = 2) -> VUBallistics {
            var vu = VUBallistics(configuration: configuration, sampleRate: 48000)
            render([Tone(db: db, seconds: seconds)], rate: 48000) { l, _, n in vu.process(l, frames: n) }
            return vu
        }
        for reference in [-20.0, -18, -14, -12] {
            check(settle(.init(referenceDBFS: reference), reference).vu, 0, 0.02, "Reference \(reference)")
            check(settle(.init(referenceDBFS: reference), reference - 10).vu, -10, 0.02, "10 dB below the reference")
        }
        check(settle(.init(referenceDBFS: -18, padDB: -6), -12).vu, 0, 0.02, "PAD attenuates")
        check(settle(.init(referenceDBFS: -18, padDB: 12), -30).vu, 0, 0.02, "PAD amplifies")
        // Far too hot: the needle bounces off the pin once and then leans on it.
        var vu = VUBallistics(configuration: .init(referenceDBFS: -18), sampleRate: 48000)
        var curve: [Double] = []
        render([Tone(db: 0, seconds: 1), Tone(db: nil, seconds: 3)], rate: 48000, block: 48) { l, _, n in vu.process(l, frames: n); curve.append(vu.position) }
        let hit = curve.firstIndex(of: 1)!, dip = curve[hit..<900].min()!
        require(curve.allSatisfy { $0 >= 0 && $0 <= 1 } && dip < 0.995 && dip > 0.85 && curve[900] == 1, "Upper pin: dip \(dip), then \(curve[900])")
        require(curve.last == 0 && vu.isAtRest, "The needle returns to the rest pin")
        // Overload lamp: on the sample level, regardless of the PAD, with hold.
        require(!settle(.init(padDB: 20), -1.5).isLampLit && settle(.init(padDB: -20), -0.9).isLampLit)
        var lamp = VUBallistics(configuration: .init(lampHoldSeconds: 0.5), sampleRate: 48000), lit = 0
        render([Tone(db: 0, seconds: 0.002), Tone(db: nil, seconds: 1)], rate: 48000, block: 48) { l, _, n in lamp.process(l, frames: n); if lamp.isLampLit { lit += 1 } }
        require(abs(lit - 502) <= 2, "Lamp hold: \(lit) ms")
        // One needle for the sum.
        let mono = VUMeter(configuration: .init(source: .monoSum)), both = VUMeter()
        render([Tone(db: -18, seconds: 2)], rate: 48000, left: 1, right: -1) { l, r, n in mono.process(left: l, right: r, frames: n); both.process(left: l, right: r, frames: n) }
        require(mono.reading.left.position < 0.001 && mono.reading.left == mono.reading.right && abs(both.reading.right.vu) < 0.02)
        // Settings from outside must never break the needle.
        for bad in [Double.nan, .infinity, -.infinity] {
            let vu = settle(.init(referenceDBFS: bad, padDB: bad, ballistics: .custom(riseTime: bad, overshoot: bad), lampDBFS: bad, lampHoldSeconds: bad), -18, seconds: 0.1)
            require(vu.position.isFinite && vu.position >= 0 && vu.position <= 1)
        }
    }
    static func ppm() {
        // Burst response relative to steady tone (IEC 60268-10), and the fall time.
        for (type, burst, fallDB, fallSeconds) in [(VUConfiguration.Ballistics.ppmTypeI, 0.005, 20.0, 1.7), (.ppmTypeII, 0.010, 24.0, 2.8)] {
            for rate in [44100.0, 48000, 192000] {
                func highest(_ seconds: Double) -> VUBallistics {
                    var vu = VUBallistics(configuration: .init(referenceDBFS: -10, ballistics: type), sampleRate: rate)
                    render([Tone(db: -10, seconds: seconds)], rate: rate, frequency: 5000, block: 32) { l, _, n in vu.process(l, frames: n) }
                    return vu
                }
                var steady = highest(1)
                check(steady.vu, 0, 0.1, "PPM steady reading")
                check(highest(burst).vu, -2, 0.5, "PPM burst")
                let before = steady.vu
                render([Tone(db: nil, seconds: fallSeconds)], rate: rate) { l, _, n in steady.process(l, frames: n) }
                check(before - steady.vu, fallDB, 0.2, "PPM fall")
            }
        }
    }

    // MARK: Loudness

    static func kWeighting() {
        // Coefficients printed in ITU-R BS.1770-4, tables 1 and 2.
        let table = KWeighting(sampleRate: 48000)
        for (value, expected) in [(table.shelf.b0, 1.53512485958697), (table.shelf.b1, -2.69169618940638), (table.shelf.b2, 1.19839281085285),
                                  (table.shelf.a1, -1.69065929318241), (table.shelf.a2, 0.73248077421585), (table.highpass.b0, 1), (table.highpass.b1, -2),
                                  (table.highpass.b2, 1), (table.highpass.a1, -1.99004745483398), (table.highpass.a2, 0.99007225036621)] {
            check(value, expected, 1e-8, "K-weighting coefficient at 48 kHz")
        }
        func response(_ filter: KWeighting, _ hz: Double, _ rate: Double) -> Double { 20 * log10(filter.shelf.gain(at: hz, sampleRate: rate) * filter.highpass.gain(at: hz, sampleRate: rate)) }
        for rate in [44100.0, 96000, 176400, 192000] {
            var worst = 0.0
            for hz in [20.0, 38, 60, 100, 500, 997, 2000, 4000, 8000, 10000] { worst = max(worst, abs(response(KWeighting(sampleRate: rate), hz, rate) - response(table, hz, 48000))) }
            print(String(format: "K-weighting %6.0f Hz: within %.3f dB of the 48 kHz response, 20 Hz-10 kHz", rate, worst))
            require(worst < 0.1, "K-weighting deviates by \(worst) dB at \(rate)")
        }
        // BS.1770-4: 997 Hz at 0 dBFS in one front channel is -3.01 LKFS. Two add their power: 0.00.
        for rate in [44100.0, 48000, 96000, 192000] {
            let one = loudness([Tone(db: 0, seconds: 4)], rate: rate, frequency: 997, right: 0), two = loudness([Tone(db: 0, seconds: 4)], rate: rate, frequency: 997)
            print(String(format: "0 dBFS 997 Hz at %6.0f Hz: one channel %.3f, both %.3f LUFS", rate, one.integrated!, two.integrated!))
            for value in [one.integrated, one.momentary, one.shortTerm] { check(value, -3.01, 0.02, "One channel at \(rate)") }
            for value in [two.integrated, two.momentary, two.shortTerm] { check(value, 0, 0.02, "Both channels at \(rate)") }
        }
    }
    static func loudnessTech3341() {
        var results: [String] = []
        func integrated(_ number: Int, _ tones: [Tone], _ expected: Double, right: Double = 1) {
            for (rate, block) in [(48000.0, 480), (44100, 1023)] {
                let value = loudness(tones, rate: rate, right: right, block: block)
                check(value.integrated, expected, 0.1, "Tech 3341 case \(number) at \(rate)")
                if number <= 2 { check(value.momentary, expected, 0.1, "case \(number) M"); check(value.shortTerm, expected, 0.1, "case \(number) S") }
                if rate == 48000 { results.append(String(format: "#%d %.2f", number, value.integrated!)) }
            }
        }
        integrated(1, [Tone(db: -23, seconds: 20)], -23)
        integrated(2, [Tone(db: -33, seconds: 20)], -33)
        integrated(3, [Tone(db: -36, seconds: 10), Tone(db: -23, seconds: 60), Tone(db: -36, seconds: 10)], -23)
        integrated(4, [Tone(db: -72, seconds: 10), Tone(db: -36, seconds: 10), Tone(db: -23, seconds: 60), Tone(db: -36, seconds: 10), Tone(db: -72, seconds: 10)], -23)
        integrated(5, [Tone(db: -26, seconds: 20), Tone(db: -20, seconds: 20.1), Tone(db: -26, seconds: 20)], -23)
        // Case 6 is a 5.0 signal and cannot be fed to a stereo meter. This only checks that a
        // stereo tone with the same weighted power (surrounds count 1.41 times) reads the same.
        let power = 2 * pow(10, -2.8) + pow(10, -2.4) + 2 * 1.41 * pow(10, -3.0)
        check(loudness([Tone(db: 10 * log10(power / 2), seconds: 20)]).integrated, -23, 0.1, "Stereo equivalent of case 6")

        // 9 and 12: windows must slide in fine steps to stay constant.
        var low = 0.0, high = -200.0
        _ = loudness((0..<5).flatMap { _ in [Tone(db: -20, seconds: 1.34), Tone(db: -30, seconds: 1.66)] }) { time, meter in
            if time > 3 { low = min(low, Double(meter.reading.shortTerm)); high = max(high, Double(meter.reading.shortTerm)) }
        }
        check(low, -23, 0.1, "case 9 minimum S"); check(high, -23, 0.1, "case 9 maximum S")
        results.append(String(format: "#9 S %.2f...%.2f", low, high))
        low = 0; high = -200
        _ = loudness((0..<25).flatMap { _ in [Tone(db: -20, seconds: 0.18), Tone(db: -30, seconds: 0.22)] }) { time, meter in
            if time > 1 { low = min(low, Double(meter.reading.momentary)); high = max(high, Double(meter.reading.momentary)) }
        }
        check(low, -23, 0.1, "case 12 minimum M"); check(high, -23, 0.1, "case 12 maximum M")
        results.append(String(format: "#12 M %.2f...%.2f", low, high))
        for i in 0..<20 { // 10 and 13, plus an offset that never lines up with the 10 ms steps.
            let extra = i % 2 == 0 ? 0 : 0.005
            check(loudness([Tone(db: nil, seconds: Double(i) * 0.15 + extra), Tone(db: -23, seconds: 3), Tone(db: nil, seconds: 1)]).maximumShortTerm, -23, 0.1, "case 10.\(i)")
            check(loudness([Tone(db: nil, seconds: Double(i) * 0.02 + extra), Tone(db: -23, seconds: 0.4), Tone(db: nil, seconds: 1)]).maximumMomentary, -23, 0.1, "case 13.\(i)")
        }
        // 11 and 14: successive maxima on a running meter.
        for (number, length) in [(11, 3.0), (14, 0.4)] {
            let gap = length / 20
            var maxima = [Double](repeating: -200, count: 20)
            var tones: [Tone] = []
            for i in 0..<20 { tones += [Tone(db: nil, seconds: Double(i) * gap), Tone(db: -38 + Double(i), seconds: length), Tone(db: nil, seconds: length - Double(i) * gap)] }
            _ = loudness(tones) { time, meter in
                let segment = min(19, Int((time - 0.0001) / (2 * length)))
                maxima[segment] = max(maxima[segment], Double(number == 11 ? meter.reading.shortTerm : meter.reading.momentary))
            }
            for i in 0..<20 { check(maxima[i], -38 + Double(i), 0.1, "case \(number).\(i)") }
        }
        print("EBU Tech 3341: " + results.joined(separator: ", ") + ", #10 #11 #13 #14 within 0.1")
    }
    static func loudnessRangeTech3342() {
        var results: [String] = []
        for (number, levels, expected) in [(1, [-20.0, -30], 10.0), (2, [-20, -15], 5), (3, [-40, -20], 20), (4, [-50, -35, -20, -35, -50], 15)] {
            let tones = levels.map { Tone(db: $0, seconds: 20) }
            let once = loudness(tones).range, twice = loudness(tones + tones, rate: 44100, block: 441).range
            check(once, expected, 1, "Tech 3342 case \(number)"); check(twice, expected, 1, "Tech 3342 case \(number) repeated")
            results.append(String(format: "#%d %.2f", number, once!))
        }
        print("EBU Tech 3342 LRA: " + results.joined(separator: ", "))
        // The histogram against the exact definition, on irregular levels.
        var random = Random(), histogram = GatedLoudnessHistogram(), energies: [Double] = []
        for _ in 0..<20_000 { let energy = pow(10, (Double(random.next()) * 25 - 35) / 10); energies.append(energy); histogram.add(energy: energy) }
        func mean(_ values: [Double]) -> Double { GatedLoudnessHistogram.loudness(energy: values.reduce(0, +) / Double(values.count)) }
        let gate = mean(energies) - 10, exact = mean(energies.filter { GatedLoudnessHistogram.loudness(energy: $0) > gate })
        check(histogram.integrated!, exact, 0.005, "Histogram integration")
        let sorted = energies.map { GatedLoudnessHistogram.loudness(energy: $0) }.filter { $0 > mean(energies) - 20 }.sorted()
        func rank(_ p: Double) -> Double { sorted[Int((Double(sorted.count - 1) * p).rounded())] }
        check(histogram.range!, rank(0.95) - rank(0.1), 0.02, "Histogram percentiles")
    }
    static func loudnessControls() {
        let meter = LoudnessMeter()
        func feed(_ db: Double?, _ seconds: Double) { render([Tone(db: db, seconds: seconds)], rate: 48000) { meter.process(left: $0, right: $1, frames: $2) } }
        require(meter.reading == LoudnessReading(), "Nothing measured yet")
        feed(-23, 5); meter.isPaused = true; feed(-3, 5)
        let paused = meter.reading
        check(paused.integrated, -23, 0.05, "Paused integration"); check(paused.momentary, -3, 0.05, "Momentary runs on during a pause")
        check(paused.measuredSeconds, 5, 0.011, "Paused time"); check(paused.maximumTruePeak.x, -23, 0.3, "Paused maximum")
        meter.isPaused = false; feed(-23, 5)
        let resumed = meter.reading
        check(resumed.integrated, -23, 0.05, "Nothing from the pause may leak in"); check(resumed.maximumShortTerm, -23, 0.05, "Maximum S after the pause")
        check(resumed.measuredSeconds, 10, 0.011, "Resumed time")
        meter.prepare(sampleRate: 96000) // The clock changed: the measurement survives.
        check(meter.reading.integrated, -23, 0.05, "Integration survives a rate change")
        meter.reset()
        require(meter.reading == LoudnessReading(), "Reset clears everything")
    }
    static func truePeak() {
        /// Highest reading of a tapered tone.
        func measure(_ divisor: Double, _ amplitude: Double, _ degrees: Double, rate: Double = 48000, block: Int = 480) -> Double {
            let detector = TruePeakDetector(sampleRate: rate), frames = Int(rate / 4), fade = rate / 100
            var l = (0..<frames).map { i -> Float in
                let phase: Double = 2 * Double.pi * Double(i) / divisor + degrees * Double.pi / 180
                let taper: Double = min(1, Double(min(i, frames - i)) / fade)
                return Float(amplitude * sin(phase) * taper)
            }
            var highest: Float = 0, offset = 0
            while offset < frames { let n = min(block, frames - offset); l.withUnsafeMutableBufferPointer { let p = $0.baseAddress! + offset; highest = max(highest, detector.process(left: p, right: p, frames: n).max()) }; offset += n }
            return 20 * log10(Double(highest))
        }
        func pass(_ value: Double, _ expected: Double, _ what: String) { require(value <= expected + 0.2 && value >= expected - 0.4, "\(what): \(value) dBTP, expected \(expected) +0.2/-0.4") }
        var results: [String] = []
        for (number, divisor, amplitude, degrees, expected) in [(15, 4.0, 0.5, 0.0, -6.0), (16, 4, 0.5, 45, -6), (17, 6, 0.5, 60, -6), (18, 8, 0.5, 67.5, -6), (19, 4, 1.41, 45, 3)] {
            let value = measure(divisor, amplitude, degrees)
            pass(value, expected, "Tech 3341 case \(number)")
            require(abs(value - measure(divisor, amplitude, degrees, block: 7)) < 1e-5, "True peak depends on the block size")
            results.append(String(format: "#%d %+.2f", number, value))
        }
        // The same tones in Hz at higher rates, where less oversampling is used.
        for (rate, factor) in [(96000.0, 2.0), (192000, 4)] { pass(measure(4 * factor, 0.5, 45 / factor, rate: rate), -6, "12 kHz at \(rate)") }
        require([44100.0, 48000, 88200, 96000, 176400, 192000].map { TruePeakDetector(sampleRate: $0).oversampling } == [4, 4, 2, 2, 1, 1])
        // 20–23: one full-scale period of fs/4 inside an fs/6 tone, made at 4 fs, band-limited, then decimated.
        let taps = 511
        let lowpass = (0..<taps).map { i -> Double in
            let x = Double(i - taps / 2) / 4, turn = 2 * Double.pi * Double(i - taps / 2) / Double(taps)
            let sinc: Double = x == 0 ? 1 : sin(.pi * x) / (.pi * x)
            let blackman: Double = 0.42 + 0.5 * cos(turn) + 0.08 * cos(2 * turn)
            return sinc / 4 * blackman
        }
        var fine: [Double] = []
        for i in 0..<2400 { fine.append(0.5 * sin(2 * .pi * Double(i) / 24)) }
        for i in 0..<16 { fine.append(sin(2 * .pi * Double(i) / 16)) }
        for i in 0..<2400 { fine.append(0.5 * sin(2 * .pi * Double(i) / 24)) }
        for i in fine.indices { fine[i] *= min(1, Double(min(i, fine.count - 1 - i)) / 480) }
        let limited = fine.indices.map { n -> Double in
            var sum = 0.0
            for k in 0..<taps { let j = n + k - taps / 2; if j >= 0 && j < fine.count { sum += lowpass[k] * fine[j] } }
            return sum
        }
        for offset in 0..<4 {
            let samples = stride(from: offset, to: limited.count, by: 4).map { Float(limited[$0]) }
            let value = 20 * log10(Double(TruePeakDetector(sampleRate: 48000).process(left: samples, right: samples, frames: samples.count).max()))
            pass(value, 0, "Tech 3341 case \(20 + offset)")
            results.append(String(format: "#%d %+.2f", 20 + offset, value))
        }
        print("True peak (dBTP): " + results.joined(separator: ", "))
    }

    // MARK: Stereo and levels

    static func stereoImage() {
        func run(_ rate: Double = 48000, seconds: Double = 3, block: Int = 512, configuration: StereoImageConfiguration = .init(), _ signal: (Int) -> (Float, Float)) -> StereoImageReading {
            let analyzer = StereoImageAnalyzer(configuration: configuration, sampleRate: rate)
            var index = 0, l = [Float](repeating: 0, count: block), r = l
            while index < Int(seconds * rate) {
                for i in 0..<block { (l[i], r[i]) = signal(index + i) }
                analyzer.process(left: l, right: r, frames: block); index += block
            }
            return analyzer.reading
        }
        var a = Random(), b = Random(state: 12345)
        let mono = run { _ in let x = a.next() * 0.5; return (x, x) }
        check(mono.correlation, 1, 1e-5, "Mono"); check(mono.width, 0, 1e-3, "Mono width"); check(mono.balance, 0, 1e-6, "Mono balance")
        require(mono.sideDB == AnalysisLevel.floorDB && mono.points.allSatisfy { abs($0.x) < 1e-6 }, "Mono is a vertical line")
        for value in [mono.bands!.low, mono.bands!.mid, mono.bands!.high] { check(value, 1, 1e-4, "Mono bands") }
        let inverted = run { _ in let x = a.next() * 0.5; return (x, -x) }
        check(inverted.correlation, -1, 1e-5, "Inverted"); check(inverted.width, 1, 1e-3, "Inverted width")
        require(inverted.points.allSatisfy { abs($0.y) < 1e-6 }, "Out of phase is a horizontal line")
        let noise = run(seconds: 10, configuration: .init(correlationSeconds: 2)) { _ in (a.next() * 0.5, b.next() * 0.5) }
        check(noise.correlation, 0, 0.03, "Uncorrelated"); check(noise.width, 0.5, 0.02, "Uncorrelated width")
        let left = run { _ in (a.next() * 0.5, 0) }
        require(left.correlation == 0 && left.balance == -1 && left.balanceDB < -100 && left.points.contains { $0.x < -0.3 && $0.y > 0.3 })
        let quieter = run { _ in let x = a.next() * 0.5; return (x, x / 2) }
        check(quieter.balanceDB, -6.02, 0.01, "Balance in dB")
        // 90 degrees between the channels: no correlation; one phase per band.
        let quadrature = run { i in (0.5 * sinf(2 * .pi * Float(i % 48) / 48), 0.5 * cosf(2 * .pi * Float(i % 48) / 48)) }
        check(quadrature.correlation, 0, 1e-3, "Quadrature")
        check(quadrature.midDB, -12.04, 0.01, "Mid level: half of each channel's power"); check(quadrature.sideDB, -12.04, 0.01, "Side level")
        for rate in [44100.0, 192000] {
            let split = run(rate) { i in
                let t = Double(i) / rate, low = Float(0.3 * sin(2 * .pi * 50 * t)), mid = Float(0.3 * sin(2 * .pi * 1000 * t)), high = Float(0.3 * sin(2 * .pi * 12000 * t))
                return (low + mid + high, low - mid + high)
            }
            require(split.bands!.low > 0.98 && split.bands!.mid < -0.95 && split.bands!.high > 0.95, "Bands: \(split.bands!)")
            check(split.correlation, 1.0 / 3, 0.01, "Mixed bands")
        }
        // Same audio, other blocks: same statistics, same points.
        let first = run(seconds: 2.56, block: 512) { i in (sinf(Float(i) * 0.05), sinf(Float(i) * 0.031)) }, second = run(seconds: 2.56, block: 128) { i in (sinf(Float(i) * 0.05), sinf(Float(i) * 0.031)) }
        check(first.correlation, Double(second.correlation), 1e-5, "Block size"); require(first.points == second.points)
        // Scope: bounded, ready to draw, and a tone at a multiple of the pick rate still draws its circle.
        let circle = run(configuration: .init(scopeMode: .lissajous, scopeSeconds: 0.128 / 2)) { i in (0.01 * sinf(2 * .pi * Float(i % 3) / 3), 0.01 * cosf(2 * .pi * Float(i % 3) / 3)) }
        require(Set(circle.points.map { Int(($0.x * 100).rounded()) }).count >= 3 && circle.points.count == 1024)
        require(circle.scopeGainDB > 38 && circle.points.map { max(abs($0.x), abs($0.y)) }.max()! > 0.9, "Auto gain")
        let polar = run(configuration: .init(scopeMode: .polarSample)) { _ in (a.next(), b.next()) }
        require(polar.points.allSatisfy { $0.y >= 0 && abs($0.x) <= 1 && $0.y <= 1 })
        for (gain, bin) in [((Float(1), Float(1)), 45), ((1, 0), 23), ((0, 1), 68), ((-1, 1), 0)] {
            let level = run(configuration: .init(scopeMode: .polarLevel)) { _ in let x = a.next(); return (x * gain.0, x * gain.1) }
            let strongest = level.polarLevels.firstIndex(of: level.polarLevels.max()!)!
            require(level.points.isEmpty && level.polarLevels.count == StereoImageAnalyzer.polarBins && (abs(strongest - bin) <= 1 || (bin == 0 && strongest == 90)), "Direction \(gain) in bin \(strongest)")
        }
        // A bad setting must not trap.
        _ = run(configuration: .init(correlationSeconds: .nan, lowCrossover: .nan, highCrossover: -1, scopePoints: -5, scopeSeconds: .infinity)) { _ in (0.1, 0.1) }
    }
    static func levels() {
        let meter = ScaledMeter(configuration: .init(rmsSeconds: 0.05, decayDBPerSecond: 20, holdSeconds: 1))
        func feed(_ tones: [Tone], right: Double = 0.5) { render(tones, rate: 48000, right: right) { meter.process(left: $0, right: $1, frames: $2) } }
        feed([Tone(db: -6, seconds: 1)])
        check(meter.reading.left.peakDB, -6, 0.01, "Peak"); check(meter.reading.right.peakDB, -12.02, 0.01, "Right peak")
        check(meter.reading.left.rmsDB, -9.01, 0.02, "RMS of a sine")
        meter.configuration.rmsReadsSineAsPeak = true
        check(meter.reading.left.rmsDB, -6, 0.02, "AES17 RMS")
        feed([Tone(db: nil, seconds: 0.5)])
        check(meter.reading.left.peakDB, -16, 0.1, "20 dB/s decay"); check(meter.reading.left.holdDB, -6, 0.01, "Hold")
        feed([Tone(db: nil, seconds: 1)])
        check(meter.reading.left.holdDB, -16, 0.1, "Mark falls after the hold time"); check(meter.reading.left.maximumDB, -6, 0.01, "Maximum stays")
        // Three runs of clipped samples, one of them across a block border.
        var samples = [Float](repeating: 0, count: 960)
        for i in [10, 11, 12, 478, 479, 480, 481, 900] { samples[i] = i % 2 == 0 ? 1 : -1.2 }
        samples.withUnsafeBufferPointer { for start in [0, 480] { meter.process(left: $0.baseAddress! + start, right: $0.baseAddress! + start, frames: 480) } }
        require(meter.reading.left.clips == 3, "Clips: \(meter.reading.left.clips)")
        meter.resetPeaks()
        require(meter.reading.left.clips == 0 && meter.reading.left.maximumDB == AnalysisLevel.floorDB)
        meter.configuration.holdSeconds = .infinity
        feed([Tone(db: -3, seconds: 0.1), Tone(db: nil, seconds: 20)])
        check(meter.reading.left.holdDB, -3, 0.01, "Endless hold"); require(meter.reading.left.peakDB == AnalysisLevel.floorDB)
    }

    // MARK: Tap

    static func tapGating() {
        let tap = BusAnalysisTap(capacityFrames: 4096), analyzer = BusAnalyzer(tap: tap)
        let audio = [Float](repeating: 0.5, count: 1024), scratch = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
        defer { scratch.deallocate() }
        for bus in BusID.allCases { require(bus.rawValue < BusAnalysisTap.slotCount); tap.write(bus: bus, audio, frames: 512) }
        require(!tap.isActive && !analyzer.isRunning && BusID.allCases.allSatisfy { tap.framesWritten($0) == 0 }, "Disabled means no writes and no timer")
        require(tap.read(bus: .A1, into: scratch, maxFrames: 4096).frames == 0)
        tap.setEnabled(true, bus: .B1)
        for bus in BusID.allCases { tap.write(bus: bus, audio, frames: 512) }
        require(tap.isActive && BusID.allCases.allSatisfy { tap.framesWritten($0) == ($0 == .B1 ? 512 : 0) }, "Only the enabled bus is captured")
        var chunk = tap.read(bus: .B1, into: scratch, maxFrames: 100)
        require(chunk.startsSegment && chunk.frames == 100 && chunk.sampleRate == 48000)
        chunk = tap.read(bus: .B1, into: scratch, maxFrames: 100)
        require(!chunk.startsSegment && chunk.frames == 100)
        // What was left over when the bus was disabled must not come back.
        tap.setEnabled(false, bus: .B1)
        tap.write(bus: .B1, audio, frames: 512)
        require(tap.framesWritten(.B1) == 512)
        tap.setEnabled(true, bus: .B1)
        require(tap.read(bus: .B1, into: scratch, maxFrames: 4096).frames == 0, "Stale audio before the first new block")
        tap.write(bus: .B1, [Float](repeating: 0.25, count: 64), frames: 32)
        chunk = tap.read(bus: .B1, into: scratch, maxFrames: 4096)
        require(chunk.startsSegment && chunk.frames == 32 && scratch[0] == 0.25, "Stale audio after enabling")
        // The rate travels with the audio.
        tap.write(bus: .B1, audio, frames: 512); tap.setSampleRate(96000); tap.setSampleRate(.nan); tap.setSampleRate(0)
        require(tap.sampleRate == 96000 && tap.read(bus: .B1, into: scratch, maxFrames: 4096).frames == 0)
        tap.write(bus: .B1, audio, frames: 10)
        chunk = tap.read(bus: .B1, into: scratch, maxFrames: 4096)
        require(chunk.startsSegment && chunk.frames == 10 && chunk.sampleRate == 96000)
        // Overflow is counted in frames.
        for _ in 0..<10 { tap.write(bus: .B1, audio, frames: 512) }
        require(tap.droppedFrames(.B1) == 5120 - 4096, "\(tap.droppedFrames(.B1))")
    }

    /// The control side switches the bus and the rate while a producer writes and a consumer reads.
    /// Every sample carries its frame number, so stale, reordered or torn audio is detected.
    static func tapRace() {
        let tap = BusAnalysisTap(capacityFrames: 1 << 14)
        let progress = vm_counter_create()!, enabledAt = vm_counter_create()!, stop = vm_counter_create()!
        let segments = vm_counter_create()!, received = vm_counter_create()!
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInteractive).async(group: group) {
            let block = UnsafeMutablePointer<Float>.allocate(capacity: 256); defer { block.deallocate() }
            var frame: UInt64 = 0
            while vm_counter_load(stop) == 0 {
                for i in 0..<128 { let n = frame + UInt64(i); block[i * 2] = Float(n >> 20); block[i * 2 + 1] = Float(n & 0xfffff) }
                vm_counter_store(progress, frame)
                tap.write(bus: .A2, block, frames: 128)
                frame += 128
                if frame % 4096 == 0 { usleep(50) }
            }
        }
        tap.setEnabled(true, bus: .A2)
        DispatchQueue.global(qos: .utility).async(group: group) {
            let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 4096); defer { scratch.deallocate() }
            var next: UInt64?
            while vm_counter_load(stop) == 0 {
                let floor = vm_counter_load(enabledAt) // Taken first: a later segment may only be newer.
                let dropped = tap.droppedFrames(.A2)
                let chunk = tap.read(bus: .A2, into: scratch, maxFrames: 2048)
                if chunk.startsSegment { next = nil; vm_counter_store(segments, vm_counter_load(segments) + 1) }
                for i in 0..<chunk.frames {
                    let n = UInt64(scratch[i * 2]) << 20 | UInt64(scratch[i * 2 + 1])
                    if next == nil && chunk.startsSegment { require(n >= floor, "Stale audio: \(n) < \(floor)") }
                    if let next, n != next { require(n > next && tap.droppedFrames(.A2) > 0, "Torn audio: \(n) after \(next), dropped \(dropped)") }
                    next = n + 1
                }
                vm_counter_store(received, vm_counter_load(received) + UInt64(chunk.frames))
            }
        }
        for i in 0..<3000 {
            tap.setEnabled(false, bus: .A2)
            vm_counter_store(enabledAt, vm_counter_load(progress))
            tap.setEnabled(true, bus: .A2)
            if i % 3 == 0 { tap.setSampleRate(i % 2 == 0 ? 48000 : 96000) }
            usleep(100)
        }
        vm_counter_store(stop, 1); group.wait()
        require(vm_counter_load(segments) > 100 && vm_counter_load(received) > 100_000, "The race test must actually run: \(vm_counter_load(segments)) segments")
        print("Tap race: \(vm_counter_load(segments)) segments, \(vm_counter_load(received)) frames, none stale or torn")
        for counter in [progress, enabledAt, stop, segments, received] { vm_counter_destroy(counter) }
    }

    // MARK: Analyzer

    static func interleavedTone(_ db: Double, frames: Int, from start: Int = 0, rate: Double = 48000) -> [Float] {
        (0..<frames * 2).map { Float(amplitude(db) * sin(2 * .pi * 1000 * Double(start + $0 / 2) / rate)) }
    }
    static func analyzer() {
        let tap = BusAnalysisTap(), analyzer = BusAnalyzer(tap: tap, automatic: false)
        var clock = 0
        func play(_ seconds: Double, db: Double, buses: [BusID], ticksPerSecond: Double = 60) {
            for _ in 0..<Int(seconds * ticksPerSecond) {
                let frames = Int(48000 / ticksPerSecond), audio = interleavedTone(db, frames: frames, from: clock)
                for bus in buses { tap.write(bus: bus, audio, frames: frames) }
                clock += frames; analyzer.runOnce(elapsed: 1 / ticksPerSecond)
            }
        }
        // A strip VU on every bus, plus the bridge on one of them.
        var sessions = BusID.allCases.map { analyzer.start(bus: $0, configuration: .init(modules: .vu, framesPerSecond: 60)) }
        var bridge: BusAnalysisSession? = analyzer.start(bus: .A1, configuration: .init(modules: .all, framesPerSecond: 30, vu: .init(padDB: -6)))
        require(analyzer.sessionCount == BusID.allCases.count + 1 && BusID.allCases.allSatisfy(tap.isEnabled))
        play(4, db: -18, buses: BusID.allCases)
        for session in sessions {
            let frame = session.mailbox.take()!
            check(frame.vu!.left.vu, 0, 0.02, "Strip VU of \(session.bus.name)")
            require(frame.bus == session.bus && frame.levels == nil && frame.loudness == nil && frame.stereo == nil && frame.spectrum == nil && frame.droppedFrames == 0 && frame.isReceiving)
            require(session.mailbox.take() == nil, "Only the newest frame is kept")
        }
        let frame = bridge!.mailbox.take()!
        check(frame.vu!.right.vu, -6, 0.05, "Own PAD on the same bus"); check(frame.loudness!.integrated, -18, 0.1, "Integrated")
        check(frame.stereo!.correlation, 1, 1e-4, "Correlation"); check(frame.levels!.left.peakDB, -18, 0.02, "Peak")
        check(frame.loudness!.maximumTruePeak.x, -18, 0.2, "True peak")
        let loudest = frame.spectrum!.indices.max { frame.spectrum![$0] < frame.spectrum![$1] }!
        check(20 * pow(1000, Double(loudest) / 255), 1000, 60, "Spectrum peak (Hz)")
        require(frame.spectrum!.count == 256 && abs(Int(frame.sequence) - 120) <= 2, "30 frames per second from 60 ticks: \(frame.sequence)")

        // Settings change without restarting what is measured.
        bridge!.update(.init(modules: [.vu, .loudness], framesPerSecond: 60, vu: .init(padDB: 0)))
        play(0.02, db: -18, buses: [.A1])
        var after = bridge!.mailbox.take()!
        check(after.loudness!.measuredSeconds, 4, 0.05, "Measurement continues"); require(after.stereo == nil && after.vu!.left.vu < -5, "The needle moves to its new place instead of jumping")
        bridge!.resetLoudness(); analyzer.runOnce(elapsed: 1.0 / 60); after = bridge!.mailbox.take()!
        require(after.loudness!.integrated == nil && after.loudness!.measuredSeconds == 0)

        // A display at 1 fps loses no loudness data.
        bridge!.update(.init(modules: .loudness, framesPerSecond: 1))
        play(10, db: -23, buses: [.A1], ticksPerSecond: 5)
        after = bridge!.mailbox.take()!
        check(after.loudness!.measuredSeconds, 10, 0.02, "All audio measured"); check(after.loudness!.integrated, -23, 0.1, "at 1 fps"); require(after.droppedFrames == 0)
        // A stalled consumer is reported, not hidden.
        let block = [Float](repeating: 0, count: 8192)
        for _ in 0..<40 { tap.write(bus: .A1, block, frames: 4096) }
        for _ in 0..<5 { analyzer.runOnce(elapsed: 0.2) }
        require(bridge!.mailbox.take()!.droppedFrames == UInt64(40 * 4096 - tap.capacityFrames))

        // Stopping: one session leaves the bus running for the other, the last one ends the capture.
        bridge!.stop(); bridge!.stop()
        require(tap.isEnabled(.A1) && bridge!.mailbox.take() == nil)
        bridge = nil
        for session in sessions.dropFirst() { session.stop() }
        require(tap.isEnabled(.A1) && !tap.isEnabled(.B1) && analyzer.sessionCount == 1)
        let last = sessions[0].mailbox
        sessions = [] // Releasing a session stops it too.
        require(!tap.isActive && analyzer.sessionCount == 0)
        let written = tap.framesWritten(.A1)
        play(0.1, db: -18, buses: BusID.allCases)
        require(tap.framesWritten(.A1) == written && last.take() == nil, "Stopped means nothing is written, read or published")
    }

    static func analyzerTimer() {
        let tap = BusAnalysisTap(), analyzer = BusAnalyzer(tap: tap)
        require(!analyzer.isRunning)
        var frames = 0, latest: BusAnalysisFrame?
        let session = analyzer.start(bus: .A3, configuration: .init(modules: [.vu, .loudness], framesPerSecond: 60)) { frame in
            require(Thread.isMainThread); frames += 1; latest = frame
        }
        require(analyzer.isRunning && tap.isActive)
        var clock = 0
        let begin = Date()
        while Date().timeIntervalSince(begin) < 1 { // Audio in real time from this thread, main run loop in between.
            while Double(clock) < Date().timeIntervalSince(begin) * 48000 { tap.write(bus: .A3, interleavedTone(-18, frames: 480, from: clock), frames: 480); clock += 480 }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        require(frames > 25 && frames <= 65 && abs(latest!.vu!.left.vu) < 0.3, "\(frames) frames in a second")
        // The engine stops: the needle falls to rest and the loudness clock stands still.
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        require(latest!.vu!.left.position == 0 && !latest!.isReceiving && latest!.loudness!.measuredSeconds <= 1.02, "\(latest!)")
        let resting = frames
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        require(frames == resting, "A resting meter publishes nothing")
        session.stop()
        require(!analyzer.isRunning && !tap.isActive)
        tap.write(bus: .A3, interleavedTone(0, frames: 480), frames: 480)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        require(frames == resting && analyzer.sessionCount == 0)
        for _ in 0..<200 { // Fast window toggling.
            let a = analyzer.start(bus: .A1, configuration: .init(modules: .all, framesPerSecond: 120)), b = analyzer.start(bus: .B2, configuration: .init())
            a.update(.init(modules: [.stereo], framesPerSecond: 60)); a.stop(); b.stop()
        }
        require(!analyzer.isRunning && !tap.isActive)
    }

    // MARK: Robustness

    static func brokenInput() {
        for rate in [48000.0, 192000] {
            let processor = BusAnalysisProcessor(configuration: .init(modules: .all), sampleRate: rate)
            var bad = [Float](repeating: 0.1, count: 2048)
            bad[3] = .nan; bad[100] = .infinity; bad[101] = -.infinity; bad[700] = 1e38; bad[1500] = -.greatestFiniteMagnitude; bad[1501] = .signalingNaN
            for _ in 0..<50 { processor.process(interleaved: bad, frames: 1024) }
            func isFinite(_ frame: BusAnalysisFrame) -> Bool {
                let l = frame.loudness!, s = frame.stereo!, v = frame.levels!
                return [frame.vu!.left.position, frame.vu!.right.position, l.momentary, l.shortTerm, l.integrated ?? 0, l.range ?? 0, l.truePeak.x, l.maximumTruePeak.y, s.correlation, s.balance, s.balanceDB,
                        s.midDB, s.sideDB, s.width, s.bands!.low, s.bands!.high, v.left.peakDB, v.left.rmsDB, v.right.holdDB].allSatisfy(\.isFinite) && frame.spectrum!.allSatisfy(\.isFinite) && s.points.allSatisfy { $0.x.isFinite && $0.y.isFinite }
            }
            require(isFinite(processor.frame(bus: .A1, elapsed: 0.03)), "Broken input leaked into a reading")
            // The processor recovers completely: it soon reads what an untouched one reads.
            processor.resetLoudness(); processor.resetPeaks()
            let clean = BusAnalysisProcessor(configuration: .init(modules: .all), sampleRate: rate)
            var tone = interleavedTone(-18, frames: Int(rate) * 10, rate: rate)
            for i in stride(from: 1, to: tone.count, by: 2) { tone[i] *= 0.5 }
            processor.process(interleaved: tone, frames: tone.count / 2); clean.process(interleaved: tone, frames: tone.count / 2)
            let a = processor.frame(bus: .A1, elapsed: 5), b = clean.frame(bus: .A1, elapsed: 5)
            check(a.vu!.left.vu, Double(b.vu!.left.vu), 0.001, "VU recovers"); check(a.loudness!.integrated, Double(b.loudness!.integrated!), 0.01, "Loudness recovers")
            check(a.stereo!.correlation, 1, 1e-4, "Correlation recovers"); check(a.stereo!.bands!.low, Double(b.stereo!.bands!.low), 0.01, "Bands recover")
            check(a.levels!.left.rmsDB, Double(b.levels!.left.rmsDB), 0.001, "RMS recovers")
        }
    }
    static func silence() {
        let processor = BusAnalysisProcessor(configuration: .init(modules: .all), sampleRate: 48000)
        processor.process(interleaved: interleavedTone(0, frames: 48000), frames: 48000)
        let quiet = [Float](repeating: 0, count: 48000 * 2)
        for _ in 0..<15 { processor.process(interleaved: quiet, frames: 48000) }
        let frame = processor.frame(bus: .A1, elapsed: 60), floor = AnalysisLevel.floorDB
        require(frame.vu == VUReading(), "\(frame.vu!)")
        require(frame.levels!.left.peakDB == floor && frame.levels!.left.rmsDB == floor && frame.levels!.left.holdDB == floor)
        require(frame.loudness!.momentary == floor && frame.loudness!.shortTerm == floor && frame.loudness!.truePeak.x == floor)
        require(frame.stereo!.correlation == 0 && frame.stereo!.bands == .init() && frame.stereo!.balance == 0 && frame.stereo!.width == 0 && frame.stereo!.points.allSatisfy { $0 == .zero })
        // 7 full gating blocks and 3 that run 75, 50 and 25 % into the tone's end: 10 log (8.5 / 10).
        check(frame.loudness!.integrated, -0.706, 0.02, "Silence is gated out of the integrated value")
    }

    // MARK: Cost

    static func benchmark() {
        func microseconds(_ body: () -> Void) -> Double { let start = DispatchTime.now().uptimeNanoseconds; body(); return Double(DispatchTime.now().uptimeNanoseconds - start) / 1000 }
        print("Analysis CPU time per second of audio, one bus (10 000 us = 1 % of a core), frames included")
        for rate in [48000.0, 192000] {
            var random = Random()
            let audio = (0..<Int(rate) * 2).map { _ in random.next() * 0.5 }, seconds = 10
            for (name, modules, fps) in [("VU only, 30 fps", BusAnalysisModules.vu, 30), ("VU only, 60 fps", .vu, 60), ("levels, 60 fps", .levels, 60), ("loudness, 60 fps", .loudness, 60),
                                         ("stereo, 60 fps", .stereo, 60), ("spectrum, 30 fps", .spectrum, 30), ("everything, 30 fps", .all, 30), ("everything, 60 fps", .all, 60)] {
                let processor = BusAnalysisProcessor(configuration: .init(modules: modules, framesPerSecond: fps), sampleRate: rate)
                let chunk = Int(rate) / fps
                var sink: UInt64 = 0
                let time = microseconds {
                    for _ in 0..<seconds {
                        audio.withUnsafeBufferPointer { for i in 0..<fps { processor.process(interleaved: $0.baseAddress! + i * chunk * 2, frames: chunk); sink &+= UInt64(processor.frame(bus: .A1, elapsed: 1 / Double(fps)).sampleRate) } }
                    }
                }
                print(String(format: "  %6.0f Hz  %@ %7.0f us", rate, name.padding(toLength: 20, withPad: " ", startingAt: 0), time / Double(seconds)) + (sink == 0 ? "!" : ""))
            }
        }
        // The audio thread's share.
        let tap = BusAnalysisTap(), block = [Float](repeating: 0.1, count: 1024), calls = 2_000_000
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 1 << 18); defer { scratch.deallocate() }
        let off = block.withUnsafeBufferPointer { p in microseconds { for _ in 0..<calls { tap.write(bus: .A1, p.baseAddress!, frames: 512) } } }
        tap.setEnabled(true, bus: .A1)
        var on = 0.0
        block.withUnsafeBufferPointer { p in
            for _ in 0..<200 { on += microseconds { for _ in 0..<200 { tap.write(bus: .A1, p.baseAddress!, frames: 512) } }; _ = tap.read(bus: .A1, into: scratch, maxFrames: 1 << 17) }
        }
        print(String(format: "  Audio thread, per bus and 512-frame block: %.1f ns hidden, %.0f ns while captured", off * 1000 / Double(calls), on * 1000 / 40000))
    }
}
