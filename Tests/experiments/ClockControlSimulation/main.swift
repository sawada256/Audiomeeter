// Review experiment, not part of run_audio_tests.sh. Uses the real ring and resampler:
//   MM=$PWD/.build/arm64-apple-macosx/debug/VMNative.build/module.modulemap
//   mkdir -p .build/exp && clang -c Native/Realtime/VMNative.c -I Native/Realtime/include -o .build/exp/native.o
//   swiftc -O .build/exp/native.o -Xcc -fmodule-map-file=$MM Sources/AudioEngine/RingBuffer.swift Sources/AudioEngine/Resampler.swift \
//     Tests/experiments/ClockControlSimulation/main.swift -o .build/exp/clock && .build/exp/clock
//
// Two free-running callbacks (device and engine) with jitter drive the present drift
// control. Shows (2026-12 review): the fill level is only seen in whole blocks, so the
// correction sits at 0 while the two callbacks slide past each other and then jumps by
// 1000-4400 ppm for a few seconds; and start-up slews at the 5000 ppm clamp when the
// device and engine buffers differ (12 s for 128 against 1024 frames).
import Foundation
struct RNG { var s: UInt64 = 0x9E3779B97F4A7C15
    mutating func next() -> Double { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Double(s >> 11) / Double(1 << 53) } }
/// Input path: device (producer, resamples into ring) -> engine (consumer, readForPlayback).
/// Output path: engine (producer, writes block) -> device (consumer, resamples out of ring).
func simulate(output: Bool, engineFrames: Int, deviceFrames: Int, deviceRate: Double, ppm: Double, jitter: Double, seconds: Double, label: String) {
    let engineRate = 48000.0
    let ring = StereoRingBuffer(capacityFrames: 16384)
    let cap: Float = output ? 0.65 : 0.45
    let target = min(cap, Float(max(Double(engineFrames), Double(deviceFrames) * engineRate / deviceRate) * 3 / 16384))
    let rs = output ? AdaptiveResampler(sourceRate: engineRate, targetRate: deviceRate, targetFill: target)
                    : AdaptiveResampler(sourceRate: deviceRate, targetRate: engineRate, targetFill: target)
    let a = UnsafeMutablePointer<Float>.allocate(capacity: 20000); a.initialize(repeating: 0.1, count: 20000)
    let b = UnsafeMutablePointer<Float>.allocate(capacity: 20000); b.initialize(repeating: 0, count: 20000)
    let devPeriod = Double(deviceFrames) / (deviceRate * (1 + ppm * 1e-6)), engPeriod = Double(engineFrames) / engineRate
    var tDev = 0.0013, tEng = 0.0, nDev = 0, nEng = 0
    var rng = RNG()
    var settle = -1.0, lastBad = 0.0
    var minPPM = 1e9, maxPPM = -1e9, fillSum = 0.0, fillN = 0.0
    var primedOnce = false, gaps = 0
    var worstRate = 0.0 // max |d ppm| over 1 s
    var ppmHistory = [Double]()
    while min(tDev, tEng) < seconds {
        let devNext = tDev <= tEng
        let now = min(tDev, tEng)
        if devNext {
            if output {
                rs.updateDrift(currentFillRatio: ring.fillRatio())
                let need = min(rs.inputFrameCount(forTargetFrames: deviceFrames), 8192)
                let read = ring.readForPlayback(into: a, frameCount: need)
                if read > 0 { primedOnce = true } else if primedOnce { gaps += 1 }
                rs.resample(source: a, sourceFrames: need, destination: b, targetFrames: deviceFrames)
            } else {
                rs.updateDrift(currentFillRatio: ring.fillRatio())
                let frames = min(rs.outputFrameCount(forSourceFrames: deviceFrames), 8192)
                rs.resample(source: a, sourceFrames: deviceFrames, destination: b, targetFrames: frames)
                ring.write(from: b, frameCount: frames)
            }
            nDev += 1; tDev = 0.0013 + Double(nDev) * devPeriod + (rng.next() - 0.5) * 2 * jitter
            // sign convention: correctionPPM is the ratio correction; true need = -ppm (input) / +ppm (output)
            let c = rs.correctionPPM
            let need = output ? ppm : -ppm
            if abs(c - need) > 150 { lastBad = now }
            if now > seconds * 0.5 { minPPM = min(minPPM, c); maxPPM = max(maxPPM, c); fillSum += Double(ring.availableRead()); fillN += 1 }
            if nDev % max(1, Int(0.25 / devPeriod)) == 0 { ppmHistory.append(c) }
        } else {
            if output { ring.write(from: a, frameCount: engineFrames) }
            else {
                let read = ring.readForPlayback(into: b, frameCount: engineFrames)
                if read > 0 { primedOnce = true } else if primedOnce { gaps += 1 }
            }
            nEng += 1; tEng = Double(nEng) * engPeriod + (rng.next() - 0.5) * 2 * jitter
        }
    }
    settle = lastBad
    for i in 4..<ppmHistory.count { worstRate = max(worstRate, abs(ppmHistory[i] - ppmHistory[i-4])) }
    print(String(format: "%@ %@ eng=%d dev=%d@%.0f drift=%+.0fppm jitter=%.0fus: last time |corr-need|>150ppm = %.1fs; 2nd half corr range [%.0f, %.0f] ppm (need %+.0f); mean fill at device callback %.0f frames (target %.0f); silent reads after priming %d; underruns %llu overflows %llu",
                 label, output ? "OUT" : "IN ", engineFrames, deviceFrames, deviceRate, ppm, jitter * 1e6, settle, minPPM, maxPPM, output ? ppm : -ppm, fillSum / max(1, fillN), Double(target) * 16384, gaps, ring.underruns, ring.overflows))
}
let secs = 600.0
for out in [false, true] {
    simulate(output: out, engineFrames: 256, deviceFrames: 256, deviceRate: 48000, ppm: 20, jitter: 50e-6, seconds: secs, label: "A")
    simulate(output: out, engineFrames: 256, deviceFrames: 256, deviceRate: 48000, ppm: -200, jitter: 50e-6, seconds: secs, label: "B")
    simulate(output: out, engineFrames: 256, deviceFrames: 512, deviceRate: 48000, ppm: 20, jitter: 50e-6, seconds: secs, label: "C")
    simulate(output: out, engineFrames: 128, deviceFrames: 1024, deviceRate: 48000, ppm: 20, jitter: 50e-6, seconds: secs, label: "D")
    simulate(output: out, engineFrames: 512, deviceFrames: 128, deviceRate: 48000, ppm: 20, jitter: 50e-6, seconds: secs, label: "E")
    simulate(output: out, engineFrames: 64, deviceFrames: 64, deviceRate: 48000, ppm: 20, jitter: 50e-6, seconds: secs, label: "F")
    simulate(output: out, engineFrames: 256, deviceFrames: 512, deviceRate: 44100, ppm: 20, jitter: 50e-6, seconds: secs, label: "G")
    simulate(output: out, engineFrames: 256, deviceFrames: 256, deviceRate: 48000, ppm: 20, jitter: 1e-3, seconds: secs, label: "H")
    simulate(output: out, engineFrames: 256, deviceFrames: 256, deviceRate: 48000, ppm: 0.5, jitter: 20e-6, seconds: 3600, label: "I(slow phase slide)")
}
