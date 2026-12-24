// Run: ./Tests/run_audio_tests.sh
// Regression tests for the 2026-12 engine review, on the real mixer through the offline harness.
import Foundation

@main struct EngineReviewTests {
    static func engine(frames: UInt32 = 256) throws -> AudiomeeterEngine {
        let engine = AudiomeeterEngine()
        try engine.configureClock(rate: 48000, frames: frames)
        for strip in StripID.allCases { engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(); $0.dynamics = DynamicsConfig() } }
        return engine
    }
    static func constant(_ value: Float, frames: Int = 256) -> [Float] { [Float](repeating: value, count: frames * 2) }
    static func left(_ samples: [Float]) -> [Float] { stride(from: 0, to: samples.count, by: 2).map { samples[$0] } }

    /// A non-finite input sample must cost at most that sample, not the bus.
    static func nonFiniteInputDoesNotStick() throws {
        for strip in [StripID.hardware1, .virtualVAIO] {
            for poison in [Float.nan, .infinity, -.infinity] {
                let engine = try engine(), other = StripID.hardware2
                engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(a1: true) }
                engine.updateStripSettings(strip: other) { $0.routing = RoutingMatrix(a1: true) }
                var output = [Float]()
                for block in 0..<24 {
                    var input = constant(0.25)
                    if block == 8 { input[10] = poison; input[11] = poison }
                    engine.feedOffline(strip, input); engine.feedOffline(other, constant(0.25))
                    output = left(engine.renderOffline()[.A1]!)
                }
                precondition(output.allSatisfy { abs($0 - 0.5) < 0.001 },
                             "\(strip) must recover after one \(poison) input sample; A1 is \(output[0]) instead of 0.5")
            }
        }
    }

    static func main() throws {
        try nonFiniteInputDoesNotStick()
        print("Engine review tests passed: non-finite input recovery")
    }
}
