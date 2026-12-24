// Review experiment, not part of run_audio_tests.sh. Standalone:
//   mkdir -p .build/exp && swiftc -O Tests/experiments/ClockEstimatorPrototype/main.swift -o .build/exp/clock-estimator && .build/exp/clock-estimator
//
// Prototype of the proposed clock control for ring paths (see the 2026-12 review):
// the fill level is made continuous by extrapolating the other side's position to
// "now" from the time of its last ring operation, the target is one producer block
// plus a guard instead of three blocks, and the PI loop is defined in seconds, so it
// behaves the same at every buffer size. Models: an elastic ring with priming and the
// frame-count rounding of AdaptiveResampler; two free-running callbacks with jitter.
import Foundation

/// Stand-ins for StereoRingBuffer and AdaptiveResampler (counts only, no audio).
final class StereoRingBuffer {
    var fill = 0, primed = false, primingFrames = 0
    init(capacityFrames: Int) {}
    func availableRead() -> Int { fill }
    func write(from: UnsafePointer<Float>, frameCount: Int) { fill += frameCount }
    func readForPlayback(into: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        if !primed { primed = fill >= max(primingFrames, frameCount) }
        if !primed || fill < frameCount { primed = false; return 0 }
        fill -= frameCount; return frameCount
    }
}
final class AdaptiveResampler {
    let nominal: Double; var ratio: Double, outRemainder = 0.0, inRemainder = 0.0, correctionPPM = 0.0
    init(sourceRate: Double, targetRate: Double, targetFill: Float) { nominal = targetRate / sourceRate; ratio = nominal }
    func setCorrection(_ correction: Double) { let c = max(-0.005, min(0.005, correction)); ratio = nominal * (1 - c); correctionPPM = -c * 1e6 }
    func outputFrameCount(forSourceFrames n: Int) -> Int { let e = Double(n) * ratio + outRemainder; let f = max(1, Int(e.rounded(.down))); outRemainder = e - Double(f); return f }
    func inputFrameCount(forTargetFrames n: Int) -> Int { let e = Double(n) / ratio + inRemainder; let f = max(1, Int(e.rounded(.down))); inRemainder = e - Double(f); return f }
    func resample(source: UnsafePointer<Float>, sourceFrames: Int, destination: UnsafeMutablePointer<Float>, targetFrames: Int) {}
}
struct RNG { var s: UInt64 = 0x9E3779B97F4A7C15
    mutating func next() -> Double { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Double(s >> 11) / Double(1 << 53) } }
/// Prototype: continuous (time-extrapolated) fill + PI loop in seconds.
final class ContinuousClock {
    let targetFrames: Double, rate: Double
    var smoothed: Double, integral = 0.0, lastTime = -1.0
    let wn: Double
    init(targetFrames: Double, rate: Double, bandwidthHz: Double = 0.05) { self.targetFrames = targetFrames; self.rate = rate; smoothed = targetFrames; wn = 2 * Double.pi * bandwidthHz }
    /// `continuousFill`: frames, extrapolated to `now` on both sides. Returns fractional correction (positive = ring too full).
    func update(continuousFill: Double, now: Double) -> Double {
        let dt = lastTime < 0 ? 0 : min(0.1, now - lastTime); lastTime = now
        let a = 1 - exp(-dt / 0.1)                       // 100 ms observation smoothing
        smoothed += (continuousFill - smoothed) * a
        let e = (smoothed - targetFrames) / rate          // seconds
        integral = max(-0.005, min(0.005, integral + wn * wn * e * dt))
        return 2 * wn * e + integral
    }
}
func simulate(output: Bool, engineFrames: Int, deviceFrames: Int, deviceRate: Double, ppm: Double, jitter: Double, hiccupMS: Double, guardFrames: Double, seconds: Double, timestamps: Bool) -> String {
    let engineRate = 48000.0
    let ring = StereoRingBuffer(capacityFrames: 16384)
    let deviceEq = Double(deviceFrames) * engineRate / deviceRate, be = Double(engineFrames)
    let producerBlock = output ? be : deviceEq
    let target = producerBlock + guardFrames
    ring.primingFrames = Int((output ? target + deviceEq * 0.5 : target + be * 0.5).rounded(.up))  // rough: the loop trims the rest
    let clock = ContinuousClock(targetFrames: target, rate: engineRate)
    let rs = output ? AdaptiveResampler(sourceRate: engineRate, targetRate: deviceRate, targetFill: 0.1)
                    : AdaptiveResampler(sourceRate: deviceRate, targetRate: engineRate, targetFill: 0.1)
    let a = UnsafeMutablePointer<Float>.allocate(capacity: 20000); a.initialize(repeating: 0.1, count: 20000)
    let b = UnsafeMutablePointer<Float>.allocate(capacity: 20000); b.initialize(repeating: 0, count: 20000)
    let devPeriod = Double(deviceFrames) / (deviceRate * (1 + ppm * 1e-6)), engPeriod = be / engineRate
    var tDev = 0.0013, tEng = 0.0, nDev = 0, nEng = 0, rng = RNG()
    var engLast = -1.0, engLastIdeal = -1.0   // time of the engine's last ring operation (wake time / device time stamp)
    var peak = 0.0, minC = 1e9, maxC = -1e9, firstAudio = -1.0, gaps = 0, fillSum = 0.0, fillN = 0.0
    var devIdeal = 0.0013, engIdeal = 0.0
    while min(tDev, tEng) < seconds {
        let now = min(tDev, tEng)
        if tDev <= tEng {
            // With time stamps the callback uses the device's own stamp (ideal grid) instead of its wake-up time.
            let stamp = timestamps ? devIdeal : now, other = timestamps ? engLastIdeal : engLast
            let progress = other < 0 ? 0 : min(be, max(0, (stamp - other) * engineRate))
            let fill = Double(ring.availableRead())
            if output {
                let need = min(rs.inputFrameCount(forTargetFrames: deviceFrames), 8192)
                // after this read, plus what the engine has virtually produced since its last write
                rs.setCorrection(clock.update(continuousFill: fill + progress - Double(need), now: now))
                let read = ring.readForPlayback(into: a, frameCount: need)
                if read > 0 { if firstAudio < 0 { firstAudio = now } } else if firstAudio >= 0 { gaps += 1 }
                rs.resample(source: a, sourceFrames: need, destination: b, targetFrames: deviceFrames)
            } else {
                let frames = min(rs.outputFrameCount(forSourceFrames: deviceFrames), 8192)
                rs.setCorrection(clock.update(continuousFill: fill + Double(frames) - progress, now: now))
                rs.resample(source: a, sourceFrames: deviceFrames, destination: b, targetFrames: frames)
                ring.write(from: b, frameCount: frames)
            }
            nDev += 1; devIdeal = 0.0013 + Double(nDev) * devPeriod
            tDev = devIdeal + (rng.next() - 0.5) * 2 * jitter + (rng.next() < 0.0005 ? hiccupMS / 1000 : 0)
            let c = rs.correctionPPM; peak = max(peak, abs(c))
            if now > seconds / 2 { minC = min(minC, c); maxC = max(maxC, c); fillSum += clock.smoothed; fillN += 1 }
        } else {
            if output { ring.write(from: a, frameCount: engineFrames) }
            else { let read = ring.readForPlayback(into: b, frameCount: engineFrames)
                if read > 0 { if firstAudio < 0 { firstAudio = now } } else if firstAudio >= 0 { gaps += 1 } }
            engLast = now; engLastIdeal = engIdeal
            nEng += 1; engIdeal = Double(nEng) * engPeriod
            tEng = engIdeal + (rng.next() - 0.5) * 2 * jitter + (rng.next() < 0.0005 ? hiccupMS / 1000 : 0)
        }
    }
    return String(format: "target %4.0f fr (%.1f ms): startup peak %4.0f ppm; 2nd half corr [%+5.0f, %+5.0f] ppm (need %+.0f); mean latency %.2f ms; gaps %d", target, target / 48, peak, minC, maxC, output ? ppm : -ppm, fillSum / max(1, fillN) / 48, gaps)
}
for ts in [false, true] {
    print(ts ? "--- using device time stamps (no wake-up jitter in the estimate)" : "--- using callback wake-up times")
    for out in [false, true] {
        for (e, d, r) in [(256, 256, 48000.0), (256, 512, 48000.0), (128, 1024, 48000.0), (512, 128, 48000.0), (64, 64, 48000.0), (32, 32, 48000.0), (64, 128, 44100.0), (256, 512, 44100.0)] {
            let guardFrames = max(24.0, 0.25 * Double(max(e, d)))
            print("\(out ? "OUT" : "IN ") eng=\(e) dev=\(d)@\(Int(r)): " + simulate(output: out, engineFrames: e, deviceFrames: d, deviceRate: r, ppm: 30, jitter: 50e-6, hiccupMS: 0, guardFrames: guardFrames, seconds: 300, timestamps: ts))
        }
    }
}
print("--- with a 1 ms late wake-up once per 2000 callbacks, guard = 1 ms + quarter block")
for out in [false, true] { for (e, d) in [(64, 64), (256, 256)] {
    print("\(out ? "OUT" : "IN ") eng=\(e) dev=\(d): " + simulate(output: out, engineFrames: e, deviceFrames: d, deviceRate: 48000, ppm: 30, jitter: 50e-6, hiccupMS: 1, guardFrames: 48 + 0.25 * Double(e), seconds: 300, timestamps: true))
} }
