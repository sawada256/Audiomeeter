import Foundation
@main struct MixerLatencyTests {
    /// PDC across all 16 nodes without plugins: every strip feeds every bus, each bus has a
    /// different processing latency, and all eight buses must leave at the same sample.
    static func allNodesStayAligned() throws {
        precondition(MixerTopology.nodes == StripID.allCases.count + BusID.allCases.count && MixerTopology.nodes == 16)
        precondition(Set(InsertTarget.all.map(SidechainRenderGraph.node)) == Set(0..<16))
        for node in 0..<16 { precondition(SidechainRenderGraph.node(SidechainRenderGraph.target(node)) == node) }
        let engine = AudiomeeterEngine(), frames = 512
        try engine.configureClock(rate: 48000, frames: UInt32(frames))
        for strip in StripID.allCases {
            engine.updateStripSettings(strip: strip) { settings in
                settings.routing = RoutingMatrix(); settings.dynamics = DynamicsConfig()
                for bus in BusID.allCases { settings.routing[bus] = true }
            }
        }
        // Pitch PAD latency on one input; the seven others must wait for it.
        engine.updateStripSettings(strip: .hardware5) { $0.padMode = .pitch }
        for bus in BusID.allCases { engine.updateBusSettings(bus: bus) { $0.limiterLookaheadMS = Double(bus.rawValue + 1) } }
        var output = Dictionary(uniqueKeysWithValues: BusID.allCases.map { ($0, [Float]()) })
        for block in 0..<12 {
            for strip in StripID.allCases {
                var samples = [Float](repeating: 0, count: frames * 2)
                if block == 4 && strip != .hardware5 { samples[0] = 0.02; samples[1] = 0.02 }
                engine.feedOffline(strip, samples)
            }
            for (bus, samples) in engine.renderOffline() { output[bus]! += stride(from: 0, to: samples.count, by: 2).map { samples[$0] } }
        }
        let peaks = output.mapValues { samples in samples.indices.max { abs(samples[$0]) < abs(samples[$1]) }! }
        precondition(Set(peaks.values).count == 1, "All eight buses must align: \(peaks)")
        for (bus, samples) in output {
            precondition(abs(samples[peaks[bus]!] - 0.14) < 0.0001, "\(bus.name) must sum seven aligned strips: \(samples[peaks[bus]!])")
        }
        precondition(engine.compensationSamples(target: .strip(.virtualAUX2)) == engine.nodeLatency(.strip(.hardware5)))
        precondition(engine.compensationSamples(target: .bus(.B3)) == 0, "B3 has the longest lookahead here")
        precondition(engine.compensationSamples(target: .bus(.A1)) == BusDSP.limiterLatency(sampleRate: 48000, milliseconds: 8) - BusDSP.limiterLatency(sampleRate: 48000, milliseconds: 1))
        print("PDC aligns all 16 nodes: 8 strips into 8 buses, sample-exact")
    }
    static func main() throws {
        try allNodesStayAligned()
        let aux2 = CommandLine.arguments.contains("--aux2"), virtual = aux2 || CommandLine.arguments.contains("--virtual")
        let first: StripID = aux2 ? .virtualAUX2 : virtual ? .virtualVAIO : .hardware1
        let second: StripID = virtual ? .virtualAUX : .hardware2
        let engine=AudiomeeterEngine()
        try engine.configureClock(rate:48000,frames:512)
        for strip in StripID.allCases {
            engine.updateStripSettings(strip:strip) { $0.routing=RoutingMatrix(a1: strip == first || strip == second,b1:strip == first || strip == second) }
        }
        let root=FileManager.default.currentDirectoryPath+"/.build/plugin-host/"
        let input=try HostedInsert(config:InsertConfig(path:root+"VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3",name:"Gain",position:.pre),rate:48000,block:512)
        var config=InsertConfig(path:root+"VMTestSide_artefacts/Release/VST3/Audiomeeter Test Sidechain.vst3",name:"Side",position:.post)
        config.sidechain = second
        let output=try HostedInsert(config:config,rate:48000,block:512)
        engine.inserts[.strip(first)]=[input];engine.inserts[.bus(.A1)]=[output]
        for slot in [input,output] {
            for _ in 0..<500 { slot.refresh();if slot.status.isEmpty {break};usleep(20000) }
            precondition(slot.status.isEmpty,slot.status)
        }
        var a1=[Float](),b1=[Float]()
        for block in 0..<14 {
            var source=[Float](repeating:0,count:1024)
            if block==0 { source[0]=0.1 }
            engine.feedOffline(first,source)
            if block==0 { source[0]=0.05 }
            engine.feedOffline(second,source)
            let buses=engine.renderOffline();a1 += buses[.A1]!;b1 += buses[.B1]!
            usleep(11000)
        }
        let ai=a1.indices.max { abs(a1[$0])<abs(a1[$1]) }!,bi=b1.indices.max { abs(b1[$0])<abs(b1[$1]) }!
        print("Mixer impulse A1 @\(ai/2)=\(a1[ai]); B1 @\(bi/2)=\(b1[bi])");fflush(stdout)
        precondition(ai==bi && ai/2==2085)
        precondition(abs(a1[ai]-0.0625)<0.0001 && abs(b1[bi]-0.1)<0.0001,"Input PDC must align the two strips; sidechain must align with the mixed input")
        print("Actual mixer (\(first.shortName) + \(second.shortName)): input PRE, bus POST, input + bus PDC, and upstream sidechain delay passed")
    }
}
