// Cost of the render callback and of a clock-corrected device stream, in microseconds per
// block of 384 frames (8000 us at 48 kHz). Not a test: the numbers depend on the machine.
//   E=Sources/AudioEngine; see run.sh
import Foundation

let frames = 384
func time(_ rounds: Int, _ body: () -> Void) -> Double {
    // The best of several runs is the one that other programs disturbed least.
    (0..<7).map { _ in
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<rounds { body() }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(rounds) / 1000
    }.min()!
}
let noise = (0..<frames * 2).map { _ in Float.random(in: -0.3...0.3) }, silence = [Float](repeating: 0, count: frames * 2)

for metering in [true, false] {
    for (name, input) in [("signal", noise), ("silence", silence)] {
        let engine = AudiomeeterEngine()
        try engine.configureClock(rate: 48000, frames: UInt32(frames))
        engine.isMetering = metering
        engine.hiddenTargets = [.strip(.hardware4), .strip(.hardware5), .strip(.virtualAUX2), .bus(.A4), .bus(.A5), .bus(.B3)]
        for strip in StripID.allCases { engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(a1: true, b1: true); $0.dynamics = DynamicsConfig() } }
        var eq = MasterEQConfig(isEnabled: true)
        eq.bands[0].gainDB = 3; eq.bands[1].gainDB = -4; eq.bands[2].gainDB = 2; eq.bands[4].gainDB = 5
        engine.updateBusSettings(bus: .A1) { $0.isEQEnabled = true; $0.eqConfig = eq }
        let active: [StripID] = [.hardware1, .virtualVAIO, .virtualAUX]
        func cycle() { for strip in active { engine.feedOffline(strip, input) }; engine.renderOfflineDevice(input: nil, output: nil) }
        for _ in 0..<400 { cycle() }
        // "--hold silence" keeps one case running for a profiler (sample engine-load 3).
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--hold", CommandLine.arguments[2] == name, !metering { while true { cycle() } }
        if CommandLine.arguments.count == 3 { continue }
        print(String(format: "render cycle  %@  meters %@  %6.1f us", name.padding(toLength: 8, withPad: " ", startingAt: 0), metering ? "on " : "off", time(500, cycle)))
    }
}
for (name, input) in [("signal", noise), ("silence", silence)] {
    let converter = AdaptiveResampler(sourceRate: 48000, targetRate: 48000)
    var output = [Float](repeating: 0, count: frames * 4)
    func block() {
        converter.updateDrift(error: 3, ringRate: 48000, seconds: 0.008)
        let count = converter.outputFrameCount(forSourceFrames: frames)
        input.withUnsafeBufferPointer { source in output.withUnsafeMutableBufferPointer { _ = converter.resample(source: source.baseAddress!, sourceFrames: frames, destination: $0.baseAddress!, targetFrames: count) } }
    }
    for _ in 0..<50 { block() }
    print(String(format: "device stream %@             %6.1f us", name.padding(toLength: 8, withPad: " ", startingAt: 0), time(1000, block)))
}
