// Stages take a short cut when nothing can come out of them: silence into a filter that has rung
// out, a flat band, a level nobody looks at. The sound must be the same with and without it.
import Foundation

@main struct RestPathTests {
    static let frames = 256
    /// Bursts of noise with silence between. The reference gets a signal 500 dB down in place
    /// of the zeros: just as silent, but it never meets the short cuts.
    static func input(_ block: Int, zeros: Bool, seed: UInt64) -> [Float] {
        var state = seed &+ UInt64(block) &* 0x9E3779B97F4A7C15
        func random() -> Float {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        let loud = block % 200 < 20
        return (0..<frames * 2).map { _ in let value = random(); return loud ? value * 0.7 : zeros ? 0 : (value < 0 ? -1e-25 : 1e-25) }
    }
    static func difference(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) } }

    static func engine(_ order: BusEQPosition) throws -> AudiomeeterEngine {
        let engine = AudiomeeterEngine()
        try engine.configureClock(rate: 48000, frames: UInt32(frames))
        engine.busProcessingOrder = order.order
        for strip in StripID.allCases { engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix() } }
        engine.updateStripSettings(strip: .hardware1) {
            $0.routing = RoutingMatrix(a1: true); $0.dynamics.gateKnob = 4; $0.dynamics.compKnob = 5
            $0.colorPad = PadState(x: 0.3, y: 0.6)
        }
        engine.updateStripSettings(strip: .hardware2) { $0.routing = RoutingMatrix(a1: true); $0.padMode = .formant; $0.padFormant = PadState(x: 0.5, y: 0.2); $0.gainDB = -3 }
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true, b1: true); $0.eq.lowGainDB = 6; $0.pan = 0.4 }
        engine.updateStripSettings(strip: .virtualAUX) { $0.routing = RoutingMatrix(b1: true); $0.eq.highGainDB = -5; $0.isKaraoke = true }
        var eq = MasterEQConfig(isEnabled: true)
        eq.bands[0].type = .highPass; eq.bands[0].freqHz = 25; eq.bands[0].slope = 2; eq.bands[2].gainDB = 6; eq.bands[2].q = 6
        eq.sideBands = [EQBandConfig(id: 0, type: .highShelf, freqHz: 5000, gainDB: 4, q: 0.7)]
        engine.updateBusSettings(bus: .A1) { $0.isEQEnabled = true; $0.eqConfig = eq; $0.isLimiterEnabled = true; $0.gainDB = 4 }
        engine.updateBusSettings(bus: .B1) { $0.mode = .mono; $0.limiterLookaheadMS = 5; $0.isLimiterEnabled = true }
        return engine
    }

    static func main() throws {
        for order in BusEQPosition.allCases {
            let quick = try engine(order), reference = try engine(order)
            var worst: Float = 0, loudest: Float = 0
            for block in 0..<1300 {
                // A fader and an EQ band that move in silence must be in place when the sound returns.
                if block == 310 { for item in [quick, reference] {
                    item.updateBusSettings(bus: .A1) { $0.gainDB = -2; $0.eqConfig.bands[4].gainDB = 5 }
                    item.updateStripSettings(strip: .virtualVAIO) { $0.gainDB = -6; $0.eq.midGainDB = 4 }
                } }
                for (index, strip) in [StripID.hardware1, .hardware2, .virtualVAIO, .virtualAUX].enumerated() {
                    quick.feedOffline(strip, input(block, zeros: true, seed: UInt64(index + 1)))
                    reference.feedOffline(strip, input(block, zeros: false, seed: UInt64(index + 1)))
                }
                let a = quick.renderOffline(), b = reference.renderOffline()
                for bus in [BusID.A1, .B1] { worst = max(worst, difference(a[bus]!, b[bus]!)); loudest = max(loudest, a[bus]!.reduce(0) { max($0, abs($1)) }) }
            }
            precondition(worst < 1e-6 && loudest > 0.3, "\(order): the short cuts change the sound by \(worst) (peak \(loudest))")
        }

        // Clock correction: the read position moves on through the silence.
        for (from, to) in [(48003.0, 48000.0), (44100.0, 48000.0), (96000.0, 44100.0)] {
            let quick = AdaptiveResampler(sourceRate: from, targetRate: to), reference = AdaptiveResampler(sourceRate: from, targetRate: to)
            var worst: Float = 0
            for block in 0..<900 {
                var outputs = [[Float](repeating: 9, count: frames * 4), [Float](repeating: 9, count: frames * 4)], counts = [0, 0]
                for (index, converter) in [quick, reference].enumerated() {
                    let source = input(block, zeros: index == 0, seed: 7)
                    converter.updateDrift(error: 20, ringRate: to, seconds: Double(frames) / from)
                    counts[index] = converter.outputFrameCount(forSourceFrames: frames)
                    _ = converter.resample(source: source, sourceFrames: frames, destination: &outputs[index], targetFrames: counts[index])
                }
                precondition(counts[0] == counts[1]); worst = max(worst, difference(outputs[0], outputs[1]))
            }
            precondition(worst < 1e-4, "\(from) -> \(to): silence moves the read position (\(worst))")
        }

        // The delay history copies whole runs; compared with one frame at a time.
        let history = StereoSampleHistory()
        var written: [Float] = [], valid = 0, seed: UInt64 = 99
        func random(_ limit: Int) -> Int { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Int(seed % UInt64(limit)) }
        for step in 0..<3000 { // Passes the end of the ring once.
            let count = 1 + random(4096), block = (0..<count * 2).map { Float(($0 + step * 31) % 9973) + 1 }
            if step == 40 { history.invalidate(); valid = 0 }
            history.write(block, frames: count); written += block; valid += count
            if written.count > 40000 { written.removeFirst(written.count - 40000) }
            guard step % 7 == 0 || step < 60 else { continue }
            let frames = 1 + random(1024), delay = random(8000)
            var output = [Float](repeating: -5, count: frames * 2)
            history.read(into: &output, frames: frames, delay: delay)
            for frame in 0..<frames {
                let age = frames + delay - frame, expected = age <= min(valid, written.count / 2) ? written[written.count - age * 2] : 0
                precondition(output[frame * 2] == expected, "step \(step): frame \(frame), delay \(delay)")
            }
        }

        // Levels are measured only while somebody looks, and start afresh.
        let metered = try engine(.beforeLimiter)
        func cycle() { metered.feedOffline(.virtualVAIO, input(0, zeros: true, seed: 3)); _ = metered.renderOffline() }
        for _ in 0..<6 { cycle() }
        precondition(metered.getStripMeter(strip: .virtualVAIO).leftRMSDB > -30 && metered.getBusMeter(bus: .A1).leftPeakDB > -30)
        metered.isMetering = false; cycle(); cycle()
        precondition(StripID.allCases.allSatisfy { metered.getStripMeter(strip: $0) == MeterLevel() } && BusID.allCases.allSatisfy { metered.getBusMeter(bus: $0) == MeterLevel() })
        metered.isMetering = true; cycle()
        precondition(metered.getStripMeter(strip: .virtualVAIO).leftRMSDB > -30 && metered.getBusMeter(bus: .A1).leftPeakDB > -30)
        print("Rest paths passed: same sound with and without them for 4 stage orders and 3 rate pairs, delay history, levels on demand")
    }
}
