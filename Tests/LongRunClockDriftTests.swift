// Run: ./Tests/run_audio_tests.sh drift
import Foundation

/// Two free-running callbacks, a device and the engine, on the real ring and the real clock
/// control. Checks what the listener gets: no gaps, no pitch bends, and a short, constant delay.
@main
struct LongRunClockDriftTests {
    struct Generator { // Deterministic jitter.
        var state: UInt64 = 0x9E3779B97F4A7C15
        mutating func next() -> Double { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return Double(state >> 11) / Double(1 << 53) }
    }
    struct Result { var underruns: UInt64, overflows: UInt64, swing: Double, delay: Double, spread: Double, reserve: Double, peak: Double }

    /// `stall`: one late device callback at half time, in seconds.
    /// `gap`: the engine starts this much later than the device. `engineStall`: it stands still at half time.
    static func run(output: Bool, engine: Int, device: Int, deviceRate: Double = 48000, ppm: Double, jitter: Double = 50e-6, seconds: Double = 600, lowLatency: Bool, stall: Double = 0, gap: Double = 0, engineStall: Double = 0) -> Result {
        let rate = 48000.0
        let deviceInRing = Double(device) * rate / deviceRate
        let ring = StereoRingBuffer(capacityFrames: 16384)
        ring.configurePlayback(.between(Double(engine), deviceInRing, rate: rate, lowLatency: lowLatency))
        let resampler = output ? AdaptiveResampler(sourceRate: rate, targetRate: deviceRate) : AdaptiveResampler(sourceRate: deviceRate, targetRate: rate)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 20000); samples.initialize(repeating: 0, count: 20000)
        defer { samples.deallocate() }
        let devicePeriod = Double(device) / (deviceRate * (1 + ppm * 1e-6)), enginePeriod = Double(engine) / rate
        var random = Generator()
        var deviceTime = 0.0013, engineStart = gap, engineTime = gap, deviceCount = 0.0, engineCount = 0.0, stalled = false, peak = 0.0
        var lowest = Double.infinity, highest = -Double.infinity
        var delaySum = 0.0, delayCount = 0.0, delayLow = Double.infinity, delayHigh = -Double.infinity
        while min(deviceTime, engineTime) < seconds {
            let deviceTurn = deviceTime <= engineTime, now = min(deviceTime, engineTime)
            if deviceTurn {
                resampler.updateDrift(error: ring.playbackError(at: now), ringRate: rate, seconds: Double(device) / deviceRate)
                if output { ring.readForPlayback(into: samples, frameCount: resampler.inputFrameCount(forTargetFrames: device), at: now) }
                else { ring.write(from: samples, frameCount: resampler.outputFrameCount(forSourceFrames: device), at: now) }
                deviceCount += 1
                deviceTime = 0.0013 + deviceCount * devicePeriod + random.next() * jitter
                if stall > 0, !stalled, now > seconds / 2 { stalled = true; deviceTime += stall }
                peak = max(peak, abs(resampler.correctionPPM))
                if now > 60 { lowest = min(lowest, resampler.correctionPPM); highest = max(highest, resampler.correctionPPM) }
            } else {
                if output { ring.write(from: samples, frameCount: engine, at: now) }
                else { ring.readForPlayback(into: samples, frameCount: engine, at: now) }
                engineCount += 1
                if engineStall > 0, !stalled, now > seconds / 2 { stalled = true; engineStart += engineStall }
                engineTime = engineStart + engineCount * enginePeriod + random.next() * jitter
            }
            if now > 60 {
                let delay = ring.playbackError(at: now) + ring.reserveFrames
                delaySum += delay; delayCount += 1; delayLow = min(delayLow, delay); delayHigh = max(delayHigh, delay)
            }
        }
        return Result(underruns: ring.underruns, overflows: ring.overflows, swing: highest - lowest, delay: delaySum / max(1, delayCount), spread: delayHigh - delayLow, reserve: ring.reserveFrames, peak: peak)
    }

    static func main() {
        for lowLatency in [false, true] {
            for output in [false, true] {
                for (engine, device, deviceRate) in [(32, 32, 48000.0), (64, 64, 48000), (64, 512, 48000), (512, 64, 48000), (256, 256, 48000), (128, 1024, 48000), (256, 512, 44100), (128, 128, 96000), (4096, 4096, 48000)] {
                    for ppm in [-100.0, 1, 100] {
                        let result = run(output: output, engine: engine, device: device, deviceRate: deviceRate, ppm: ppm, seconds: ppm == 1 ? 1200 : 400, lowLatency: lowLatency)
                        let label = "\(lowLatency ? "low" : "standard") \(output ? "output" : "input") engine \(engine) device \(device)@\(Int(deviceRate)) \(ppm) ppm"
                        if ppm == 1 { print("\(label): reserve \(Int(result.reserve)), swing \(String(format: "%.1f", result.swing)) ppm") }
                        precondition(result.underruns == 0 && result.overflows == 0, "\(label): \(result.underruns) underruns, \(result.overflows) overflows")
                        // The block-quantised control bent the pitch by 1000 to 4400 ppm.
                        precondition(result.swing < 40, "\(label): correction moves by \(result.swing) ppm")
                        precondition(abs(result.delay - result.reserve) < 3, "\(label): held back \(result.delay) frames instead of \(result.reserve)")
                    }
                }
            }
        }
        // More jitter than the short reserve covers: it grows until the gaps stop, within its limit.
        for output in [false, true] {
            let rough = run(output: output, engine: 64, device: 64, ppm: 30, jitter: 3e-3, seconds: 1200, lowLatency: true)
            print("3 ms of jitter, low latency \(output ? "output" : "input"): \(rough.underruns) underruns, reserve 48 -> \(Int(rough.reserve)) frames")
            precondition(rough.underruns > 0 && rough.underruns < 8 && rough.reserve > 48 && rough.reserve <= 480, "adaptive reserve: \(rough)")
        }
        // A device that stood still for 200 ms must not leave 200 ms of delay behind.
        for output in [false, true] {
            let result = run(output: output, engine: 256, device: 256, ppm: 20, seconds: 400, lowLatency: true, stall: 0.2)
            print("after a 200 ms stall, \(output ? "output" : "input"): delay \(Int(result.delay)) of \(Int(result.reserve)) frames, \(result.underruns) underruns")
            precondition(result.underruns <= 2 && abs(result.delay - result.reserve) < 100, "stall: \(result)")
        }
        // Devices start one after the other. The clock control must not take the wait for a
        // clock difference: that bent the pitch for half a minute and drained the short reserve.
        for lowLatency in [false, true] {
            for output in [false, true] {
                for (engine, device, gap) in [(64, 64, 0.1), (64, 64, 1.0), (512, 512, 0.3), (256, 256, 2.0), (4096, 4096, 1.0)] {
                    let result = run(output: output, engine: engine, device: device, ppm: 0, seconds: 90, lowLatency: lowLatency, gap: gap)
                    precondition(result.underruns == 0 && result.peak < 60, "\(engine)/\(device), engine \(gap) s later, \(output ? "output" : "input"): \(result)")
                }
                let stalled = run(output: output, engine: 64, device: 64, ppm: 0, seconds: 200, lowLatency: lowLatency, engineStall: 1)
                print("engine stalled for 1 s, \(lowLatency ? "low" : "standard") \(output ? "output" : "input"): \(stalled.underruns) underruns, reserve \(Int(stalled.reserve)), at most \(Int(stalled.peak)) ppm")
                precondition(stalled.underruns <= 1 && stalled.peak < 600, "engine stall: \(stalled)")
            }
        }
        print("Clock drift tests passed (standard and low-latency reserves, 32 to 4096 frames, pitch swing, jitter, stall)")
    }
}
