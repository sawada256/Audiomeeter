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

    /// Mute, solo and bus mute must fade the block in which they change.
    static func muteDoesNotClick() throws {
        enum Change { case stripMute, solo, busMute }
        for change in [Change.stripMute, .solo, .busMute] {
            let engine = try engine(), strip = StripID.hardware1
            engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(a1: true) }
            func set(_ on: Bool) {
                switch change {
                case .stripMute: engine.updateStripSettings(strip: strip) { $0.isMuted = on }
                case .solo: engine.updateStripSettings(strip: .hardware2) { $0.isSolo = on }
                case .busMute: engine.updateBusSettings(bus: .A1) { $0.isMuted = on }
                }
            }
            var output = [Float]()
            for block in 0..<16 {
                if block == 8 { set(true) }
                if block == 12 { set(false) }
                engine.feedOffline(strip, constant(0.5)); output += left(engine.renderOffline()[.A1]!)
            }
            let settled = Array(output[(6 * 256)...])
            var largest: Float = 0
            for index in 1..<settled.count { largest = max(largest, abs(settled[index] - settled[index - 1])) }
            precondition(abs(output[8 * 256 - 1] - 0.5) < 0.001, "\(change): full level before the change")
            precondition(output[(9 * 256)..<(12 * 256)].allSatisfy { $0 == 0 }, "\(change): silent from the second muted block on")
            precondition(abs(output[14 * 256] - 0.5) < 0.001, "\(change): back to full level")
            // A linear fade of 0.5 over 256 frames moves 0.002 per sample.
            precondition(largest < 0.01, "\(change) steps by \(largest) in one sample (a click)")
        }
    }

    static func main() throws {
        try nonFiniteInputDoesNotStick()
        try muteDoesNotClick()
        print("Engine review tests passed: non-finite input recovery, click-free mute")
    }
}
