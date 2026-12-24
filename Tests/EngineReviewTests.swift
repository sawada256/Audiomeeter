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
        enum Change { case stripMute, solo, busMute, route, delayedRoute }
        for change in [Change.stripMute, .solo, .busMute, .route, .delayedRoute] {
            let engine = try engine(), strip = StripID.hardware1
            engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(a1: true) }
            // A slower strip on the same bus: the route is then read from the delay history.
            if change == .delayedRoute { engine.updateStripSettings(strip: .hardware3) { $0.routing = RoutingMatrix(a1: true); $0.padMode = .pitch } }
            func set(_ on: Bool) {
                switch change {
                case .stripMute: engine.updateStripSettings(strip: strip) { $0.isMuted = on }
                case .solo: engine.updateStripSettings(strip: .hardware2) { $0.isSolo = on }
                case .busMute: engine.updateBusSettings(bus: .A1) { $0.isMuted = on }
                case .route, .delayedRoute: engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(a1: !on, b1: true) }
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

    /// A para-out part sent to a bus carries its insert's latency. Strips routed to
    /// that bus directly must be delayed to meet it, as they are for any other route.
    static func partSendsAreDelayCompensated() throws {
        let plugin = FileManager.default.currentDirectoryPath + "/.build/plugin-host/VMTestStem_artefacts/Release/VST3/Audiomeeter Test Stem.vst3"
        guard FileManager.default.fileExists(atPath: plugin) else { print("EngineReviewTests: test plugins not built, para-out PDC skipped"); return }
        for frames: UInt32 in [128, 512] {
            for viaStrip in [false, true] {
                let engine = try engine(frames: frames)
                var config = InsertConfig(path: plugin, name: "Stem", position: .post)
                // Part 1 (a quarter of the input) goes to B1, directly or through another strip.
                config.partRoutes = [viaStrip ? .strip(.hardware3) : .bus(.B1)]
                let insert = try HostedInsert(config: config, rate: 48000, block: frames)
                for _ in 0..<500 { insert.refresh(); if insert.status.isEmpty { break }; usleep(20000) }
                precondition(insert.status.isEmpty, insert.status)
                engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
                engine.updateStripSettings(strip: .virtualAUX) { $0.routing = RoutingMatrix(b1: true) }
                // A third source with its own latency (the PITCH pad at 0: 482 frames),
                // which is longer than the insert's at 128 frames and shorter at 512.
                engine.updateStripSettings(strip: .hardware1) { $0.routing = RoutingMatrix(b1: true); $0.padMode = .pitch; $0.padPitch = PadState() }
                if viaStrip { engine.updateStripSettings(strip: .hardware3) { $0.routing = RoutingMatrix(b1: true); $0.padMode = .pan } }
                engine.inserts[.strip(.virtualVAIO)] = [insert]
                let count = Int(frames), zeros = [Float](repeating: 0, count: count * 2)
                for _ in 0..<12 { for strip in [StripID.virtualVAIO, .virtualAUX, .hardware1] { engine.feedOffline(strip, zeros) }; _ = engine.renderOffline(); usleep(12000) }
                var b1 = [Float]()
                for block in 0..<12 {
                    var main = zeros, direct = zeros
                    if block == 3 { main[0] = 0.4; main[1] = 0.4; direct[0] = 0.5; direct[1] = 0.5 }
                    engine.feedOffline(.virtualVAIO, main); engine.feedOffline(.virtualAUX, direct)
                    engine.feedOffline(.hardware1, direct.map { $0 * 0.5 })
                    b1 += left(engine.renderOffline()[.B1]!); usleep(12000)
                }
                // Skip the ring priming blocks; both impulses entered the mixer in the same block.
                let peaks = b1.indices.filter { abs(b1[$0]) > 0.01 }
                precondition(peaks.count == 1 && abs(b1[peaks[0]] - 0.85) < 0.001,
                             "\(frames) frames, via strip \(viaStrip): the part (0.1), the direct strip (0.5) and the pitch strip (0.25) must land on B1 together, found \(peaks.map { ($0, b1[$0]) })")
            }
        }
    }

    /// A node that is muted before it ever renders must not leak a faded first block.
    static func mutedFromTheStartIsSilent() throws {
        for busMute in [false, true] {
            let engine = try engine(), strip = StripID.virtualVAIO
            engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(a1: true); $0.isMuted = !busMute }
            engine.updateBusSettings(bus: .A1) { $0.isMuted = busMute }
            var output = [Float]()
            // Fill the input ring first, so that the very first cycle already has signal.
            for _ in 0..<4 { engine.feedOffline(strip, constant(0.5)) }
            for _ in 0..<8 { engine.feedOffline(strip, constant(0.5)); output += left(engine.renderOffline()[.A1]!) }
            precondition(output.allSatisfy { $0 == 0 }, "muted from the start (bus \(busMute)) leaked \(output.map { abs($0) }.max()!)")
        }
    }

    /// The low-latency mode leaves out lookahead and bus alignment without touching the settings.
    static func lowLatencyLeavesOutOptionalDelay() throws {
        let engine = try engine()
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true, b1: true) }
        engine.updateBusSettings(bus: .A1) { $0.limiterLookaheadMS = 5 }
        func delays() -> (own: Int, aligned: Int, first: Int) {
            for _ in 0..<4 { engine.feedOffline(.virtualVAIO, constant(0)); _ = engine.renderOffline() }
            var impulse = constant(0); impulse[0] = 0.5; impulse[1] = 0.5
            var output = [Float]()
            for block in 0..<4 { engine.feedOffline(.virtualVAIO, block == 0 ? impulse : constant(0)); output += left(engine.renderOffline()[.A1]!) }
            return (engine.nodeLatency(.bus(.A1)), engine.compensationSamples(target: .bus(.B1)), output.firstIndex { abs($0) > 0.1 } ?? -1)
        }
        let normal = delays()
        precondition(normal.own == 240 && normal.aligned == 240, "normal: \(normal)")
        engine.setLowLatency(frames: 64)
        let low = delays()
        precondition(low.own == 0 && low.aligned == 0 && normal.first - low.first == 240, "low latency: \(low), normal \(normal)")
        engine.setLowLatency(frames: nil)
        let back = delays()
        precondition(back == normal, "switching back restores the settings: \(back)")
    }

    /// Switching a route off fades what the bus heard, even if a sidechain turns the order round.
    static func routeFadeNeverPassesRawInput() throws {
        for muted in [false, true] {
            let engine = try engine(), strip = StripID.virtualVAIO
            engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(b1: true); $0.gainDB = muted ? 0 : -60; $0.isMuted = muted }
            // Ducking: the strip's insert listens to the bus. No plugin needed for the edge.
            var duck = InsertConfig(path: "/nonexistent.vst3", name: "duck", position: .post); duck.sidechainBus = .B1
            engine.inserts[.strip(strip)] = [try HostedInsert(config: duck, rate: 48000, block: 256)]
            var peak: Float = 0
            for block in 0..<12 {
                if block == 8 { engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix() } }
                engine.feedOffline(strip, constant(0.5))
                let output = engine.renderOffline()[.B1]!.map(abs).max()!
                if block >= 7 { peak = max(peak, output) }
            }
            precondition(peak < 0.01, "raw input at \(peak) on the bus while its route was switched off (muted: \(muted))")
        }
    }
    /// Without A1 the fallback clock and the reserves follow the mode and the chosen buffer.
    static func bufferFollowsTheModeWithoutMaster() throws {
        let engine = AudiomeeterEngine()
        func rebuild(_ low: UInt32?, _ preferred: UInt32?) -> UInt32 { engine.setLowLatency(frames: low); engine.rebuildAndStart(devices: [], preferredRate: nil, preferredFrames: preferred, resetPlugins: false); engine.stop(); return engine.bufferSize }
        precondition(rebuild(64, 512) == 64 && rebuild(nil, 512) == 512 && rebuild(32, nil) == 32 && rebuild(nil, nil) >= 256)
        try engine.configureClock(rate: 96000, frames: nil)
        precondition(engine.engineSampleRate == 96000 && engine.bufferSize >= 256, "the rate alone can be set")
    }

    static func main() throws {
        try routeFadeNeverPassesRawInput()
        try bufferFollowsTheModeWithoutMaster()
        try lowLatencyLeavesOutOptionalDelay()
        try mutedFromTheStartIsSilent()
        try nonFiniteInputDoesNotStick()
        try muteDoesNotClick()
        try partSendsAreDelayCompensated()
        print("Engine review tests passed: non-finite input recovery, click-free mute and routing, para-out delay compensation, low-latency mode, route fade under a sidechain, buffer without A1")
    }
}
