import Foundation

/// Para-out: a plugin's part buses are sends to other mixer buses.
///
/// What this pins down is the thing that is easy to get wrong and impossible to
/// hear clearly: a part has to arrive on its destination bus in the same block
/// it was produced, at the same delay as the main output, and the main path has
/// to carry on unchanged. A send that is a block late, or that lands after the
/// bus has cleared its own mix buffer, still sounds roughly right.
@main struct PartRoutingTests {
    static let root = FileManager.default.currentDirectoryPath + "/.build/plugin-host/"
    static let stemPlugin = root + "VMTestStem_artefacts/Release/VST3/Audiomeeter Test Stem.vst3"

    static func stemInsert(routes: [PartDestination?], frames: UInt32 = 512) throws -> HostedInsert {
        var config = InsertConfig(path: stemPlugin, name: "Stem", position: .post)
        config.partRoutes = routes
        let insert = try HostedInsert(config: config, rate: 48000, block: frames)
        for _ in 0..<500 { insert.refresh(); if insert.status.isEmpty { return insert }; usleep(20000) }
        preconditionFailure(insert.status)
    }

    static func engine(frames: UInt32 = 512) throws -> AudiomeeterEngine {
        let engine = AudiomeeterEngine()
        try engine.configureClock(rate: 48000, frames: frames)
        engine.latencyCompensationEnabled = false
        engine.outputBusAlignmentEnabled = false
        for strip in StripID.allCases { engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix(); $0.dynamics = DynamicsConfig() } }
        return engine
    }

    static func impulses(_ engine: AudiomeeterEngine, main: StripID = .virtualVAIO) -> [BusID: [Float]] {
        let frames = Int(engine.bufferSize), zeros = [Float](repeating: 0, count: frames * 2)
        for _ in 0..<12 { engine.feedOffline(main, zeros); _ = engine.renderOffline(); usleep(12000) }
        var result = Dictionary(uniqueKeysWithValues: BusID.allCases.map { ($0, [Float]()) })
        for block in 0..<32 {
            var a = zeros
            if block == 0 { a[0] = 0.4; a[1] = 0.4 }
            engine.feedOffline(main, a)
            for (bus, samples) in engine.renderOffline() { result[bus]! += stride(from: 0, to: samples.count, by: 2).map { samples[$0] } }
            usleep(12000)
        }
        return result.mapValues { Array($0.dropFirst(frames * 2)) }
    }

    static func assertImpulses(_ samples: [Float], _ expected: [(Int, Float)], message: String) {
        let expectedValues = Dictionary(uniqueKeysWithValues: expected)
        for i in samples.indices {
            precondition(abs(samples[i] - (expectedValues[i] ?? 0)) < 0.00001,
                         "\(message): frame \(i) = \(samples[i]), expected \(expectedValues[i] ?? 0)")
        }
    }

    /// The use this was built for: the separated parts go to two different
    /// buses while the plugin's own output keeps going where it already went.
    static func partsReachTheirBuses(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        engine.inserts[.strip(.virtualVAIO)] = [try stemInsert(routes: [.bus(.B1), .bus(.B2)], frames: frames)]
        let result = impulses(engine)
        let delay = Int(frames)   // one block of IPC; the test plugin itself has none
        assertImpulses(result[.A1]!, [(delay, 0.4)], message: "main output is unchanged by para-out")
        assertImpulses(result[.B1]!, [(delay, 0.1)], message: "part 1 lands on B1 at the main delay")
        assertImpulses(result[.B2]!, [(delay, 0.2)], message: "part 2 lands on B2 at the main delay")
    }

    /// Nothing routed must behave exactly as before the feature existed.
    static func unroutedPartsStaySilent(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        engine.inserts[.strip(.virtualVAIO)] = [try stemInsert(routes: [], frames: frames)]
        let result = impulses(engine)
        assertImpulses(result[.A1]!, [(Int(frames), 0.4)], message: "main output with no part routes")
        assertImpulses(result[.B1]!, [], message: "B1 stays silent when nothing is routed to it")
        assertImpulses(result[.B2]!, [], message: "B2 stays silent when nothing is routed to it")
    }

    /// Two parts to the SAME bus sum there, rather than one replacing the other.
    static func partsSumOnOneBus(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        engine.inserts[.strip(.virtualVAIO)] = [try stemInsert(routes: [.bus(.B1), .bus(.B1)], frames: frames)]
        let result = impulses(engine)
        assertImpulses(result[.B1]!, [(Int(frames), 0.3)], message: "both parts sum on B1")
    }

    /// Turning a route off must stop the send, and must not leave the last
    /// block of it repeating out of a stale accumulator.
    static func routeCanBeTurnedOff(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        let insert = try stemInsert(routes: [.bus(.B1), nil], frames: frames)
        engine.inserts[.strip(.virtualVAIO)] = [insert]
        _ = impulses(engine)
        insert.config.partRoutes = [nil, nil]
        engine.inserts = engine.inserts
        let result = impulses(engine)
        assertImpulses(result[.B1]!, [], message: "B1 is silent once the route is removed")
        assertImpulses(result[.A1]!, [(Int(frames), 0.4)], message: "main output survives the change")
    }

    /// A part sent to an input strip joins that strip's input and follows its
    /// routing, in the same block.
    static func partReachesAStrip(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        engine.updateStripSettings(strip: .virtualAUX) { $0.routing = RoutingMatrix(b1: true) }
        engine.inserts[.strip(.virtualVAIO)] = [try stemInsert(routes: [.strip(.virtualAUX), nil], frames: frames)]
        let result = impulses(engine)
        assertImpulses(result[.A1]!, [(Int(frames), 0.4)], message: "main output is unchanged by a strip send")
        assertImpulses(result[.B1]!, [(Int(frames), 0.1)], message: "part 1 reaches B1 through the AUX strip in the same block")
    }

    /// The third virtual pair without any device of its own: a part reaches B3 through
    /// AUX2, and a hidden AUX2/B3 drops the sends without touching the main output.
    static func partsThroughAUX2AndB3(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        engine.updateStripSettings(strip: .virtualAUX2) { $0.routing = RoutingMatrix(b1: true, b3: true) }
        engine.inserts[.strip(.virtualVAIO)] = [try stemInsert(routes: [.strip(.virtualAUX2), .bus(.B3)], frames: frames)]
        var result = impulses(engine)
        assertImpulses(result[.A1]!, [(Int(frames), 0.4)], message: "main output is unchanged by sends to AUX2/B3")
        assertImpulses(result[.B1]!, [(Int(frames), 0.1)], message: "part 1 passes AUX2")
        assertImpulses(result[.B3]!, [(Int(frames), 0.3)], message: "part 1 through AUX2 plus part 2 direct")
        engine.hiddenTargets = [.strip(.virtualAUX2), .bus(.B3)]
        result = impulses(engine)
        assertImpulses(result[.A1]!, [(Int(frames), 0.4)], message: "main output while AUX2/B3 are hidden")
        assertImpulses(result[.B1]!, [], message: "a hidden strip passes no send on")
        assertImpulses(result[.B3]!, [], message: "a hidden bus stays silent")
    }

    /// Two inserts sending to each other's strips would be a loop the render
    /// order cannot cut. One edge is refused; nothing crashes and the main paths
    /// keep working.
    static func loopingSendsAreRefused(frames: UInt32) throws {
        let engine = try engine(frames: frames)
        engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true) }
        engine.inserts[.strip(.virtualVAIO)] = [try stemInsert(routes: [.strip(.virtualAUX)], frames: frames)]
        engine.inserts[.strip(.virtualAUX)] = [try stemInsert(routes: [.strip(.virtualVAIO)], frames: frames)]
        let result = impulses(engine)
        assertImpulses(result[.A1]!, [(Int(frames), 0.4)], message: "main output survives a refused looping send")
        var edges = [MixerTopology.Mask](repeating: 0, count: MixerTopology.nodes)
        edges[MixerTopology.node(.virtualVAIO)] = 1 << MixerTopology.node(.virtualAUX)
        precondition(MixerTopology.isAcyclic(edges))
        edges[MixerTopology.node(.virtualAUX)] = 1 << MixerTopology.node(.virtualVAIO)
        precondition(!MixerTopology.isAcyclic(edges), "the UI check must see the loop")
    }

    static func main() throws {
        guard FileManager.default.fileExists(atPath: stemPlugin) else {
            print("PartRoutingTests: build with -DVM_BUILD_TEST_PLUGIN=ON first"); exit(2)
        }
        for frames: UInt32 in [128, 512] {
            try partsReachTheirBuses(frames: frames)
            try unroutedPartsStaySilent(frames: frames)
            try partsSumOnOneBus(frames: frames)
            try routeCanBeTurnedOff(frames: frames)
            try partReachesAStrip(frames: frames)
            try partsThroughAUX2AndB3(frames: frames)
            try loopingSendsAreRefused(frames: frames)
            print("PartRoutingTests: \(frames) frames OK")
        }
        // Routes saved by the first para-out builds were bare bus numbers.
        let legacy = try JSONDecoder().decode([PartDestination?].self, from: Data("[3, null]".utf8))
        precondition(legacy == [.bus(.B1), nil], "\(legacy)")
        let roundTrip = try JSONDecoder().decode([PartDestination?].self, from: JSONEncoder().encode([PartDestination.strip(.virtualAUX), .bus(.B2), nil]))
        precondition(roundTrip == [.strip(.virtualAUX), .bus(.B2), nil])
        let expansion: [PartDestination?] = [.strip(.virtualAUX2), .bus(.B3)]
        let expansionTrip = try JSONDecoder().decode([PartDestination?].self, from: JSONEncoder().encode(expansion))
        precondition(expansionTrip == expansion)
        print("PartRoutingTests: all passed")
    }
}
