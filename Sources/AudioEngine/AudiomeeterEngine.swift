import Foundation
import CoreAudio
import AudioToolbox
import Accelerate
import VMNative

/// Immutable insert-chain snapshot read by the render callback (read-copy-update).
/// The UI thread publishes a new snapshot and releases the old one only after the
/// callback has moved past it, so chains change without stopping device IO.
final class InsertChainSnapshot {
    struct Slot {
        let insert: HostedInsert
        let position: InsertPosition
        let sidechain: StripID?
        let sidechainBus: BusID?
        /// Para-out: destination graph node per part index, -1 where the part is unused.
        let partRoutes: [Int]
        var sendsParts: Bool { partRoutes.contains { $0 >= 0 } }
    }
    let chains: [[Slot]] // Indexed by graph node.
    let byTarget: [InsertTarget: [HostedInsert]]
    init(_ inserts: [InsertTarget: [HostedInsert]]) {
        byTarget = inserts.filter { !$0.value.isEmpty }
        var chains = [[Slot]](repeating: [], count: MixerTopology.nodes)
        for (target, slots) in byTarget {
            chains[SidechainRenderGraph.node(target)] = slots.map {
                Slot(insert: $0, position: $0.config.position, sidechain: $0.config.sidechain,
                     sidechainBus: $0.config.sidechainBus, partRoutes: ($0.config.partRoutes ?? []).map { $0.map(MixerTopology.node) ?? -1 })
            }
        }
        self.chains = chains
    }
}

/// Audiomeeter Master Audio Engine coordinating the routing matrix and DSP
public final class AudiomeeterEngine {
    public static let shared = AudiomeeterEngine()

    public private(set) var engineSampleRate: Double = 48000.0 { didSet { busAnalysisTap.setSampleRate(engineSampleRate) } }
    public private(set) var bufferSize: UInt32 = 256
    public private(set) var isRunning: Bool = false
    public private(set) var deviceErrors: [String] = []

    private let allStrips = StripID.allCases
    private let allBuses = BusID.allCases
    private let allInsertTargets = InsertTarget.all

    // Input Strips State & Workers
    private var inputIOs: [StripID: AudioInputIO] = [:]
    private var inputRingBuffers: [StripID: StereoRingBuffer] = [:]
    private var stripDSPs: [StripID: StripDSP] = [:]
    private var stripMeters: [StripID: MeterLevel] = [:]
    // Audio-thread-owned copies. The callback must never wait for the UI lock.
    private var realtimeStripMeters: [StripID: MeterLevel] = [:]
    private var stripDevices: [StripID: AudioDeviceInfo] = [:]
    private var busDevices: [BusID: AudioDeviceInfo] = [:]
    // Devices identical to the A1 master are served inside the master IOProc:
    // no second IOProc, ring, priming delay or drift resampling. Changed with IO stopped.
    private var directInputs = [Bool](repeating: false, count: MixerTopology.strips)
    /// Strips with any input source assigned. Written only while IO is stopped.
    private var stripSourceAssigned = [Bool](repeating: false, count: MixerTopology.strips)
    /// Strips skipped as idle last cycle; their DSP is reset when they resume.
    private var stripWasIdle = [Bool](repeating: false, count: MixerTopology.strips)
    private var directOutputs = [Bool](repeating: false, count: MixerTopology.buses)
    /// Buses skipped as hidden last cycle; their DSP is reset when they return.
    private var busWasHidden = [Bool](repeating: false, count: MixerTopology.buses)

    // Output Buses State & Workers
    private var dawEndpoints: [StripID: AudioDeviceID] = [:]
    private var dawOutputs: [BusID: AudioOutputIO] = [:]
    private let dawRings: [BusID: StereoRingBuffer] = [
        .B1: StereoRingBuffer(capacityFrames: 16384),
        .B2: StereoRingBuffer(capacityFrames: 16384),
        .B3: StereoRingBuffer(capacityFrames: 16384)
    ]
    private func dawBus(for strip: StripID) -> BusID? { strip.duplexBus }
    private var masterDeviceID: AudioObjectID?
    private var masterIOProcID: AudioDeviceIOProcID?
    private var outputIOs: [BusID: AudioOutputIO] = [:]
    private var outputRingBuffers: [BusID: StereoRingBuffer] = [:]
    private var busDSPs: [BusID: BusDSP] = [:]
    private var busMeters: [BusID: MeterLevel] = [:]
    private var realtimeBusMeters: [BusID: MeterLevel] = [:]
    public weak var recorderPlayer: AudioRecorderPlayer?

    let spectrumCapture = SpectrumCapture()
    /// Each bus at the measuring point for the meters (VU, loudness, stereo image). Costs one
    /// atomic load per bus while nothing looks at it.
    let busAnalysisTap = BusAnalysisTap()

    // Runtime switches are atomics, so changing them never stops device IO.
    private let optionFlags = vm_counter_create()!
    private enum Option: UInt64 { case latencyCompensation = 1, outputBusAlignment = 2, sidechainAlignment = 4, lowLatency = 8, meteringOff = 16 }
    private func option(_ option: Option) -> Bool { vm_counter_load(optionFlags) & option.rawValue != 0 }
    private func setOption(_ option: Option, _ value: Bool) {
        let flags = vm_counter_load(optionFlags)
        vm_counter_store(optionFlags, value ? flags | option.rawValue : flags & ~option.rawValue)
    }
    /// Whether anybody looks at the strip and bus levels. While off they are not measured and read as silence.
    var isMetering: Bool { get { !option(.meteringOff) } set { setOption(.meteringOff, !newValue) } }
    /// Where strip meters, bus meters and the analysis of a bus measure. The recorder's own meter always shows what is recorded.
    var meterPoint: MeterPoint { get { MeterPoint.decode(vm_counter_load(meterPointCode)) } set { vm_counter_store(meterPointCode, newValue.code) } }
    private let meterPointCode = vm_counter_create()!
    var latencyCompensationEnabled: Bool { get { option(.latencyCompensation) } set { setOption(.latencyCompensation, newValue) } }
    var outputBusAlignmentEnabled: Bool { get { option(.outputBusAlignment) } set { setOption(.outputBusAlignment, newValue) } }
    var sidechainAlignmentEnabled: Bool { get { option(.sidechainAlignment) } set { setOption(.sidechainAlignment, newValue) } }

    // MARK: Low latency
    //
    // Three things change: every device in use gets the short buffer (not only A1), the rings
    // between independent clocks keep a short reserve, and delays that exist only to
    // line things up or look ahead are left out (bus alignment, limiter lookahead).

    /// Buffer size for every device while the low-latency mode is on, nil while it is off.
    /// Takes effect with the next `rebuildAndStart`.
    private(set) var lowLatencyFrames: UInt32?
    var isLowLatency: Bool { lowLatencyFrames != nil }
    func setLowLatency(frames: UInt32?) {
        lowLatencyFrames = frames.map { min(4096, max(16, $0)) }
        setOption(.lowLatency, lowLatencyFrames != nil)
    }
    /// Inserts are rendered inside the block they belong to instead of the one after it. The
    /// callback waits for them, so their render time counts against its deadline. Applies to
    /// slots created from now on and, for the others, with the next `rebuildAndStart`.
    var synchronousInserts = false
    /// Share of a block the callback may spend until the last insert has answered. The rest
    /// is for the mixer's own work and for a late start of the callback.
    private static let insertBudget = 0.6
    // Render callback only: when the inserts of this cycle must have answered.
    private var insertDeadline: UInt64 = 0
    /// Buffer sizes found on the devices before the mode shortened them. The size is a
    /// setting of this process only, so nothing is left behind when the app quits.
    private var normalBuffers: [AudioObjectID: UInt32] = [:]
    /// Gives a device the buffer of the current mode. Requires stopped IO.
    private func applyBuffer(_ id: AudioObjectID, normal: UInt32? = nil) {
        let manager = AudioDeviceManager.shared, current = manager.getDeviceBufferSize(id: id)
        let wanted: UInt32
        if let lowLatencyFrames {
            if normalBuffers[id] == nil { normalBuffers[id] = current }
            wanted = lowLatencyFrames
        } else {
            guard let size = normal ?? normalBuffers[id] else { return }
            normalBuffers[id] = nil
            wanted = size
        }
        // A device that refuses keeps its size; the converters read the actual one. One that
        // accepts and then goes back reports a change each time, which would lead here for ever.
        guard current != wanted else { return }
        let tries = bufferAttempts[id].map { $0.frames == wanted ? $0.count : 0 } ?? 0
        guard tries < 3 else { return }
        bufferAttempts[id] = (wanted, tries + 1)
        try? manager.setDeviceBufferSize(id: id, frames: wanted)
    }
    private var bufferAttempts: [AudioObjectID: (frames: UInt32, count: Int)] = [:]
    /// The buffer asked for A1 in the normal mode; also applied to a newly chosen A1, or to
    /// one that was not connected when the size was set.
    private var requestedFrames: UInt32?

    private let packedBusOrder = vm_counter_create()!
    var busProcessingOrder: [BusProcessingStage] {
        get { (0..<5).map { BusProcessingStage.unpacked(vm_counter_load(packedBusOrder), at: $0) } }
        set { if BusProcessingStage.isValid(newValue) { vm_counter_store(packedBusOrder, BusProcessingStage.packed(newValue)) } }
    }

    // Insert chains (RCU). `inserts` is the main-thread view; setting it publishes.
    private let chainPointer = vm_counter_create()!
    private var currentChains = InsertChainSnapshot([:])
    private var retiredChains: [(snapshot: InsertChainSnapshot, beat: UInt64)] = []
    var inserts: [InsertTarget: [HostedInsert]] {
        get { currentChains.byTarget }
        set { publishInserts(newValue) }
    }
    private func publishInserts(_ value: [InsertTarget: [HostedInsert]]) {
        for (target, slots) in value { for slot in slots { slot.chainSoftBypass = softDisabledInsertTargets.contains(target) } }
        let next = InsertChainSnapshot(value), previous = currentChains
        currentChains = next
        vm_counter_store(chainPointer, UInt64(UInt(bitPattern: Unmanaged.passUnretained(next).toOpaque())))
        // The beat must be read after the new pointer is published. A cycle stores its
        // heartbeat and then loads the pointer, so every cycle numbered above this beat
        // sees the new snapshot. Read before the store (as it was), a main thread that
        // was preempted for two cycles between the two lines recorded beat h, cycle
        // h+2 still loaded the old pointer, and reclaim (beat >= h+2) freed the
        // snapshot that cycle was rendering from.
        retiredChains.append((previous, vm_counter_load(heartbeat)))
        reclaimRetiredChains()
    }
    /// Releases chain snapshots the callback can no longer hold. Call from the main thread.
    func reclaimRetiredChains() {
        guard !retiredChains.isEmpty else { return }
        let beat = vm_counter_load(heartbeat)
        // A cycle that loaded an old pointer has finished once a later cycle started.
        retiredChains.removeAll { !isRunning || beat >= $0.beat + 2 }
    }
    /// Swaps one hosted insert for another (worker restart) without stopping audio.
    func replaceInsert(_ old: HostedInsert, with new: HostedInsert) {
        var value = inserts
        for (target, slots) in value {
            if let index = slots.firstIndex(where: { $0 === old }) { value[target]![index] = new }
        }
        inserts = value
    }

    // Whole-chain ON/OFF is an atomic node mask, so toggling it never stops device IO.
    private let disabledInsertMask = vm_counter_create()!
    private var cycleDisabledMask: UInt64 = 0 // Loaded once per render cycle.
    var disabledInsertTargets: Set<InsertTarget> {
        get { Set(allInsertTargets.filter { vm_counter_load(disabledInsertMask) & Self.maskBit($0) != 0 }) }
        set { vm_counter_store(disabledInsertMask, newValue.reduce(0) { $0 | Self.maskBit($1) }) }
    }
    private static func maskBit(_ target: InsertTarget) -> UInt64 { 1 << UInt64(SidechainRenderGraph.node(target)) }
    /// Channels outside the current layout (see ChannelLayout). They render as silence
    /// without running DSP or plugins, no route, send, internal return or tape playback
    /// passes through them, and their Solo and latency do not affect visible channels.
    /// Atomic like the chain mask, so the callback never takes a lock for it.
    private let hiddenNodeMask = vm_counter_create()!
    private var cycleHiddenMask: MixerTopology.Mask = 0 // Loaded once per render cycle.
    var hiddenTargets: Set<InsertTarget> {
        get { Set(allInsertTargets.filter { vm_counter_load(hiddenNodeMask) & Self.maskBit($0) != 0 }) }
        set { vm_counter_store(hiddenNodeMask, newValue.reduce(0) { $0 | Self.maskBit($1) }) }
    }
    @inline(__always) private func isHidden(_ node: Int) -> Bool { cycleHiddenMask & (1 << node) != 0 }
    /// Chains switched off in soft mode: every insert stays in the path with its own
    /// latency-preserving bypass, so delay compensation does not change.
    var softDisabledInsertTargets: Set<InsertTarget> = [] {
        didSet { for (target, slots) in inserts { for slot in slots { slot.chainSoftBypass = softDisabledInsertTargets.contains(target) } } }
    }
    private let heartbeat = vm_counter_create()!
    public var renderHeartbeat: UInt64 { vm_counter_load(heartbeat) }
    private var renderSequence: UInt64 = 0
    // Diagnostics written by the render callback (single writer), read by the UI.
    private let cycleNanos = vm_counter_create()!
    private let cycleMaxNanos = vm_counter_create()!
    private let cycleOverruns = vm_counter_create()!
    private var timebase = mach_timebase_info_data_t()
    private var busTaps: [BusID: UnsafeMutablePointer<Float>] = [:]
    private var busTapFrames = 0
    private var feedbackBusTaps: [BusID: UnsafeMutablePointer<Float>] = [:]
    private var currentPans: [StripID: Float] = [:]
    private func internalBus(_ uid: String?) -> BusID? {
        DedicatedDevice.returnBus(uid)
    }
    private var stripTaps: [StripID: UnsafeMutablePointer<Float>] = [:]
    private var stripHistories: [StripID: StereoSampleHistory] = [:]
    // A strip writes its delay history only while some route reads it with a delay.
    private var stripNeedsHistory = [Bool](repeating: false, count: MixerTopology.strips)
    private var busDelays: [BusID: StereoDelayLine] = [:]
    private var busOutputDelays: [BusID: StereoDelayLine] = [:]
    private var playbackDelays: [BusID: StereoDelayLine] = [:]
    private var partDelays: [BusID: StereoDelayLine] = [:]
    private let routeScratch = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private var graphRouting = [MixerTopology.Mask](repeating: 0, count: MixerTopology.nodes)
    /// Per strip (raw value), the buses it is routed to this cycle (bit = bus raw value).
    private var cycleStripRoutes = [MixerTopology.Mask](repeating: 0, count: MixerTopology.strips)
    /// Routes mixed in the previous cycle, nil before the first: a route that comes or goes
    /// is faded over one block, like a mute.
    private var mixedStripRoutes = [MixerTopology.Mask?](repeating: nil, count: MixerTopology.strips)
    private var graphSidechains = [MixerTopology.Mask](repeating: 0, count: MixerTopology.nodes)
    private var renderGraph = SidechainRenderGraph(routingEdges: [], sidechainEdges: [])
    private var nodeLatencies = [Int](repeating: 0, count: MixerTopology.nodes)
    private var busManualLatencies = [Int](repeating: 0, count: MixerTopology.buses)
    // Indexed by graph node. Element-wise publication keeps both arrays uniquely
    // owned, so the render callback never triggers a copy-on-write allocation.
    private var realtimeCompensation = [Int](repeating: 0, count: MixerTopology.nodes)
    private var publishedCompensation = [Int](repeating: 0, count: MixerTopology.nodes)
    private var publishedNodeLatencies = [Int](repeating: 0, count: MixerTopology.nodes)
    func insertLatency(_ target: InsertTarget) -> Int {
        vm_counter_load(disabledInsertMask) & Self.maskBit(target) != 0 ? 0 : (inserts[target] ?? []).reduce(0) { $0 + ($1.fullyBypassed ? 0 : $1.latency) }
    }
    private func processInserts(_ chains: InsertChainSnapshot, target: InsertTarget, position: InsertPosition, buffer: UnsafeMutablePointer<Float>, upstream: Int, frames: Int, alignSidechains: Bool) -> Int {
        let node = SidechainRenderGraph.node(target)
        guard cycleDisabledMask & Self.maskBit(target) == 0 else {
            for slot in chains.chains[node] where slot.position == position { slot.insert.markIdle() }
            return upstream
        }
        var latency = upstream
        for slot in chains.chains[node] where slot.position == position {
            // A resumed worker must not replay the block it rendered before the pause.
            if slot.insert.fullyBypassed { slot.insert.markIdle(); continue }
            var source: UnsafeMutablePointer<Float>?
            var sourceLatency = 0
            var feedback = false
            if let bus = slot.sidechainBus {
                feedback = renderGraph.usesPreviousBlock(source: bus, target: target)
                // Current bus taps are post-inserts/fader/manual delay, before final output PDC.
                // Output PDC cannot be part of a graph dependency on a later output.
                source = feedback ? feedbackBusTaps[bus] : busMixBuffers[bus]
                if !feedback { sourceLatency = nodeLatencies[MixerTopology.node(bus)] }
            } else if let strip = slot.sidechain { source = stripTaps[strip] }
            let align = alignSidechains && source != nil && !feedback
            let mainDelay = align ? max(0, sourceLatency - latency) : 0
            let sideDelay = !feedback && source != nil ? max(0, latency - sourceLatency) : 0
            let wantsParts = slot.sendsParts
            slot.insert.process(buffer, sidechain: source, upstreamLatency: 0, frames: frames, mainDelaySamples: mainDelay, sideDelaySamples: sideDelay, wantParts: wantsParts, deadline: insertDeadline)
            latency += mainDelay
            latency += slot.insert.latency
            if wantsParts {
                // Parts are pre-fader by the para-out convention, so they are a
                // send: the main output carries on down this node untouched, and
                // each routed part is added to its destination's accumulator. A
                // part is aligned with this insert's output, hence `latency`.
                for (index, destination) in slot.partRoutes.enumerated() where destination >= 0 && partEdgesAllowed[node] & (1 << destination) != 0 {
                    guard let part = slot.insert.partPointer(index, frames: frames) else { continue }
                    let target = partSendBuffers[destination]
                    vDSP_vadd(target, 1, part, 1, target, 1, vDSP_Length(frames * 2))
                    partSendLatency[destination] = max(partSendLatency[destination], latency)
                }
            }
        }
        return latency
    }

    private func updateRenderGraph(_ chains: InsertChainSnapshot) {
        for i in 0..<MixerTopology.nodes { graphRouting[i] = 0; graphSidechains[i] = 0 }
        for strip in allStrips {
            // One settings lookup per strip: each `dictionary[strip]?.routing[bus]` copied
            // the whole StripSettings (retaining its strings), 8x8 times here and twice
            // more per bus below, every cycle.
            var routes: MixerTopology.Mask = 0
            if !isHidden(strip.rawValue), let routing = realtimeStripSettings[strip]?.routing {
                for bus in allBuses where routing[bus] && !isHidden(MixerTopology.node(bus)) { routes |= 1 << bus.rawValue }
            }
            cycleStripRoutes[strip.rawValue] = routes
            // A route being switched off still feeds its bus in this cycle, faded. Without its
            // edge a sidechain could put the bus first, which would then fade out the
            // strip's raw input: no fader, no mute, no inserts.
            if isHidden(strip.rawValue) { mixedStripRoutes[strip.rawValue] = 0 }
            let mixed = routes | (mixedStripRoutes[strip.rawValue] ?? 0)
            for bus in allBuses where mixed & (1 << bus.rawValue) != 0 {
                graphRouting[MixerTopology.node(strip)] |= 1 << MixerTopology.node(bus)
            }
        }
        cycleHasPartSends = false; partReceivers = 0
        for node in 0..<MixerTopology.nodes { partEdgesAllowed[node] = 0 }
        for node in 0..<MixerTopology.nodes where cycleDisabledMask & (1 << UInt64(node)) == 0 {
            for slot in chains.chains[node] where !slot.insert.fullyBypassed {
                if let bus = slot.sidechainBus { graphSidechains[MixerTopology.node(bus)] |= 1 << node }
                // A part send feeds its destination exactly as a strip route does, so
                // it is the same kind of edge: the destination must render after the
                // insert, or it would read the send a block late. Unlike a sidechain
                // it cannot use the previous block, so an edge that would close a
                // cycle is refused (that send stays silent); the UI never offers one.
                for destination in slot.partRoutes where destination >= 0 && !isHidden(destination) && partEdgesAllowed[node] & (1 << destination) == 0 {
                    guard destination != node, MixerTopology.reachable(from: destination, graphRouting) & (1 << node) == 0 else { continue }
                    graphRouting[node] |= 1 << destination
                    partEdgesAllowed[node] |= 1 << destination
                    partReceivers |= 1 << destination
                    cycleHasPartSends = true
                }
            }
        }
        if !renderGraph.matches(routing: graphRouting, sidechains: graphSidechains) {
            renderGraph.rebuild(routing: graphRouting, sidechains: graphSidechains)
        }
    }

    public func compensationSamples(target: InsertTarget) -> Int {
        os_unfair_lock_lock(stateLock); defer { os_unfair_lock_unlock(stateLock) }
        return publishedCompensation[SidechainRenderGraph.node(target)]
    }
    /// Plugin + IPC + alignment latency of a node at the end of its processing (last published cycle).
    public func nodeLatency(_ target: InsertTarget) -> Int {
        os_unfair_lock_lock(stateLock); defer { os_unfair_lock_unlock(stateLock) }
        return publishedNodeLatencies[SidechainRenderGraph.node(target)]
    }

    public func withStoppedAudio(_ work: () -> Void) {
        let resume = isRunning
        stop()
        work()
        if resume { start() }
    }

    /// `frames`: buffer of the normal mode; nil keeps it as it is.
    public func configureClock(rate: Double?, frames: UInt32?) throws {
        guard (16...4096).contains(frames ?? 256), rate == nil || (rate!.isFinite && (8000...384000).contains(rate!)) else { throw AudioConfigurationError.message(L10n.text("バッファサイズは16〜4096サンプルで指定してください。")) }
        let oldRequest = requestedFrames
        if let frames { requestedFrames = frames }
        bufferAttempts.removeAll()
        let resume = isRunning
        stop()
        defer { if resume { start() } }
        if let id = masterDeviceID {
            let oldRate = AudioDeviceManager.shared.getDeviceSampleRate(id: id)
            let oldFrames = AudioDeviceManager.shared.getDeviceBufferSize(id: id)
            defer {
                engineSampleRate = AudioDeviceManager.shared.getDeviceSampleRate(id: id)
                bufferSize = AudioDeviceManager.shared.getDeviceBufferSize(id: id)
                rebuildClockDependentIO()
                resetClockProcessing()
            }
            do {
                if let rate { try AudioDeviceManager.shared.setDeviceSampleRate(id: id, rate: rate) }
                if isLowLatency { applyBuffer(id) } else if let frames { try AudioDeviceManager.shared.setDeviceBufferSize(id: id, frames: frames) }
            } catch {
                requestedFrames = oldRequest
                try? AudioDeviceManager.shared.setDeviceSampleRate(id: id, rate: oldRate)
                try? AudioDeviceManager.shared.setDeviceBufferSize(id: id, frames: oldFrames)
                throw error
            }
        } else {
            engineSampleRate = rate ?? engineSampleRate
            bufferSize = lowLatencyFrames ?? frames ?? bufferSize
            rebuildClockDependentIO()
            resetClockProcessing()
        }
    }

    private func resetClockProcessing() {
        for node in mixedStripRoutes.indices { mixedStripRoutes[node] = nil }
        busAnalysisTap.markDiscontinuity()
        for (_, dsp) in stripDSPs { dsp.reset() }
        for (_, dsp) in busDSPs { dsp.reset() }
        let slots = inserts.values.flatMap { $0 }
        // Relaunching a worker restores its last saved state; capture recent editor edits first.
        let relaunching = slots.filter { $0.needsRelaunch(rate: engineSampleRate, block: bufferSize) }
        for slot in relaunching { slot.requestSnapshot() }
        let deadline = Date().addingTimeInterval(0.5)
        while !relaunching.allSatisfy({ $0.snapshotReady }) && Date() < deadline { usleep(10_000) }
        for slot in slots { slot.prepare(rate: engineSampleRate, block: bufferSize) }
    }

    // Fallback timer when Master A1 is unassigned
    private var fallbackTimer: DispatchSourceTimer?
    private let fallbackQueue = DispatchQueue(label: "com.audiomeeter.fallbackTimer", qos: .userInteractive)

    // Mixing Scratch Memory
    private let maxFrameCapacity: Int = 4096
    private var stripMixBuffers: [StripID: UnsafeMutablePointer<Float>] = [:]
    private var busMixBuffers: [BusID: UnsafeMutablePointer<Float>] = [:]
    /// Accumulator for para-out part sends, one per destination graph node.
    private let partSendBuffers: [UnsafeMutablePointer<Float>]
    /// Latest insert latency among the sends into each node this cycle.
    private var partSendLatency = [Int](repeating: 0, count: MixerTopology.nodes)
    /// Per source node, the destinations whose send edge is in the render graph.
    private var partEdgesAllowed = [MixerTopology.Mask](repeating: 0, count: MixerTopology.nodes)
    /// Nodes that receive at least one send this cycle.
    private var partReceivers: MixerTopology.Mask = 0
    /// Set for the cycle when any insert routes a part, so the clear and the
    /// per-node add cost nothing in the ordinary case.
    private var cycleHasPartSends = false

    // Thread synchronization for configuration updates
    private let stateLock = os_unfair_lock_t.allocate(capacity: 1)

    // Current cached settings (protected by lock or atomic copy)
    private var stripSettings: [StripID: StripSettings] = [:] { didSet { stripReturns = Self.packedReturns(stripSettings) } }
    /// The internal return bus each strip plays, 4 bits per strip (bus + 1, 0 for none).
    /// Kept beside the settings: looking a device name up is too slow for every cycle.
    private var stripReturns: UInt64 = 0
    private var realtimeStripReturns: UInt64 = 0 // Render callback only.
    private static func packedReturns(_ settings: [StripID: StripSettings]) -> UInt64 {
        settings.reduce(0) { $0 | UInt64((DedicatedDevice.returnBus($1.value.deviceUID)?.rawValue).map { $0 + 1 } ?? 0) << UInt64(4 * $1.key.rawValue) }
    }
    @inline(__always) private func cycleReturnBus(_ strip: StripID) -> BusID? {
        let code = Int(realtimeStripReturns >> UInt64(4 * strip.rawValue)) & 15
        return code == 0 ? nil : BusID(rawValue: code - 1)
    }
    private var busSettings: [BusID: BusSettings] = [:]
    // Last complete settings snapshot used when the UI/configuration thread owns
    // stateLock. These dictionaries are only touched by the master callback.
    private var realtimeStripSettings: [StripID: StripSettings] = [:]
    private var realtimeBusSettings: [BusID: BusSettings] = [:]
    // The previous realtime snapshot is parked here and released by a non-realtime
    // thread under stateLock, so dictionary/String/EQ-array storage is never freed
    // on the render callback. The callback adopts a new snapshot only once drained.
    private var retiredStripSettings: [StripID: StripSettings]?
    private var retiredBusSettings: [BusID: BusSettings]?
    private func drainRetiredSettingsLocked() { retiredStripSettings = nil; retiredBusSettings = nil }

    public init() {
        // Para-out sends land here while the sending node renders and are added
        // when the destination renders -- a bus clears its own mix buffer and a
        // strip reloads its input first, so writing straight into them would
        // throw the sends away.
        partSendBuffers = (0..<MixerTopology.nodes).map { _ in
            let send = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
            send.initialize(repeating: 0, count: 4096 * 2)
            return send
        }
        stateLock.initialize(to: os_unfair_lock())
        mach_timebase_info(&timebase)
        vm_counter_store(optionFlags, Option.latencyCompensation.rawValue | Option.outputBusAlignment.rawValue | Option.sidechainAlignment.rawValue)
        vm_counter_store(packedBusOrder, BusProcessingStage.packed(BusProcessingStage.standard))
        vm_counter_store(chainPointer, UInt64(UInt(bitPattern: Unmanaged.passUnretained(currentChains).toOpaque())))

        for strip in allStrips {
            inputRingBuffers[strip] = StereoRingBuffer(capacityFrames: 16384)
            currentPans[strip] = 0
            stripDSPs[strip] = StripDSP()
            stripMeters[strip] = MeterLevel()
            stripSettings[strip] = StripSettings(
                routing: RoutingMatrix(a1: true, b1: strip.isHardware) // sensible defaults
            )
            realtimeStripMeters[strip] = MeterLevel()
            realtimeStripSettings[strip] = stripSettings[strip]

            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameCapacity * 2)
            ptr.initialize(repeating: 0.0, count: maxFrameCapacity * 2)
            stripMixBuffers[strip] = ptr
            let tap = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameCapacity * 2)
            tap.initialize(repeating: 0, count: maxFrameCapacity * 2)
            stripTaps[strip] = tap; stripHistories[strip] = StereoSampleHistory()
        }

        for bus in allBuses {
            if bus != .A1 {
                outputRingBuffers[bus] = StereoRingBuffer(capacityFrames: 16384)
            }
            busDSPs[bus] = BusDSP()
            busMeters[bus] = MeterLevel()
            busSettings[bus] = BusSettings()
            realtimeBusMeters[bus] = MeterLevel()
            realtimeBusSettings[bus] = busSettings[bus]

            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameCapacity * 2)
            ptr.initialize(repeating: 0.0, count: maxFrameCapacity * 2)
            busMixBuffers[bus] = ptr
            let tap = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameCapacity * 2)
            tap.initialize(repeating: 0, count: maxFrameCapacity * 2)
            busTaps[bus] = tap
            let feedbackTap = UnsafeMutablePointer<Float>.allocate(capacity: maxFrameCapacity * 2)
            feedbackTap.initialize(repeating: 0, count: maxFrameCapacity * 2)
            feedbackBusTaps[bus] = feedbackTap
            busDelays[bus] = StereoDelayLine()
            busOutputDelays[bus] = StereoDelayLine(); playbackDelays[bus] = StereoDelayLine(); partDelays[bus] = StereoDelayLine()
        }
        routeScratch.initialize(repeating: 0, count: 8192)
    }

    deinit {
        stop()
        for (_, ptr) in stripMixBuffers { ptr.deallocate() }
        for (_, ptr) in busMixBuffers { ptr.deallocate() }
        for ptr in partSendBuffers { ptr.deallocate() }
        for (_, ptr) in stripTaps { ptr.deallocate() }
        for ptr in busTaps.values { ptr.deallocate() }
        for ptr in feedbackBusTaps.values { ptr.deallocate() }
        routeScratch.deallocate()
        for counter in [heartbeat, disabledInsertMask, hiddenNodeMask, optionFlags, packedBusOrder, chainPointer, cycleNanos, cycleMaxNanos, cycleOverruns] { vm_counter_destroy(counter) }
        stateLock.deallocate()
    }

    #if VM_AUDIO_TESTS
    // Compile-time-only offline harness: exercises the actual mixer without device IO.
    func feedOffline(_ strip: StripID, _ samples: [Float]) {
        stripSourceAssigned[strip.rawValue] = true
        guard let ring = inputRingBuffers[strip] else { return }
        // No clocks here. A reserve of two blocks makes every strip start with the third block fed.
        let reserve = Double(bufferSize) * 2
        if ring.reserveFrames != reserve { ring.configurePlayback(PlaybackReserve(rate: engineSampleRate, reserve: reserve, maximum: reserve)) }
        samples.withUnsafeBufferPointer { _ = ring.write(from: $0.baseAddress!, frameCount: samples.count / 2, at: 0) }
    }
    func renderOffline() -> [BusID: [Float]] {
        precondition(!isRunning)
        processMasterCycle(inputData: nil, outputData: nil)
        return Dictionary(uniqueKeysWithValues: allBuses.map { ($0, Array(UnsafeBufferPointer(start: busMixBuffers[$0]!, count: Int(bufferSize) * 2))) })
    }
    /// Offline render of the master device path, including same-device direct IO.
    func renderOfflineDevice(input: UnsafePointer<AudioBufferList>?, output: UnsafeMutablePointer<AudioBufferList>?) {
        precondition(!isRunning)
        processMasterCycle(inputData: input, outputData: output)
    }
    func setOfflineMaster(_ id: AudioObjectID?) { masterDeviceID = id }
    #endif

    // MARK: - Engine Lifecycle

    public func start() {
        guard !isRunning else { return }
        deviceErrors.removeAll(keepingCapacity: true)
        for (_, ring) in inputRingBuffers { ring.reset() }
        for (_, ring) in outputRingBuffers { ring.reset() }
        for tap in busTaps.values { tap.update(repeating: 0, count: maxFrameCapacity * 2) }; busTapFrames = 0
        for history in stripHistories.values { history.reset() }
        for tap in feedbackBusTaps.values { tap.update(repeating: 0, count: maxFrameCapacity * 2) }
        for delay in busDelays.values { delay.reset() }
        for delay in busOutputDelays.values { delay.reset() }
        for delay in playbackDelays.values { delay.reset() }
        for delay in partDelays.values { delay.reset() }
        for slots in inserts.values { for slot in slots { slot.reset() } }
        reclaimRetiredChains()
        isRunning = true

        // Start all input streams
        for (strip, input) in inputIOs {
            input.start()
            if let status = input.lastError { deviceErrors.append("\(strip.shortName): OSStatus \(status)") }
        }

        // Start all secondary output streams
        for (bus, output) in outputIOs {
            output.start()
            if let status = output.lastError { deviceErrors.append("\(bus.name): OSStatus \(status)") }
        }

        for (bus, output) in dawOutputs {
            dawRings[bus]?.reset(); output.start()
            if let status = output.lastError { deviceErrors.append("DAW \(bus.name): OSStatus \(status)") }
        }
        // Start master output or fallback timer
        if let masterID = masterDeviceID {
            startMasterIO(deviceID: masterID)
        } else {
            startFallbackTimer()
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false

        stopMasterIO()
        stopFallbackTimer()
        for output in dawOutputs.values { output.stop() }

        for (_, input) in inputIOs {
            input.stop()
        }
        for (_, output) in outputIOs {
            output.stop()
        }
        reclaimRetiredChains()
    }

    public func restartEngine() {
        stop()
        // Reset all ring buffers
        for (_, rb) in inputRingBuffers { rb.reset() }
        for (_, rb) in outputRingBuffers { rb.reset() }
        for (_, dsp) in stripDSPs { dsp.reset() }
        for (_, dsp) in busDSPs { dsp.reset() }
        start()
    }

    /// Tears down and recreates every device stream from a fresh device list, then starts.
    ///
    /// `restartEngine()` only stops and starts the existing IOProcs. Each stream captured
    /// its device's AudioObjectID, nominal rate and buffer size when it was built, and
    /// its drift resampler keeps its integrator and phase, so after sleep (USB devices
    /// re-enumerated, the built-in device reset to its default buffer, a rate changed
    /// while no listener fired) a plain restart reuses stale state and stays broken.
    /// This re-resolves every stored UID, re-reads the A1 master clock, re-applies the
    /// preferred clock, rebuilds every converter, and asks the plugins to clear their
    /// internal buffers. Workers are relaunched only when the rate or block changed.
    public func rebuildAndStart(devices: [AudioDeviceInfo], preferredRate: Double?, preferredFrames: UInt32?, resetPlugins: Bool, relaunchPlugins: Bool = false) {
        stop()
        os_unfair_lock_lock(stateLock)
        let stripUIDs = stripSettings.mapValues { $0.deviceUID }
        let busUIDs = busSettings.mapValues { $0.deviceUID }
        os_unfair_lock_unlock(stateLock)
        func resolve(_ uid: String?) -> AudioDeviceInfo? { uid.flatMap { uid in devices.first { $0.uid == uid } } }
        for strip in allStrips {
            stripDevices[strip] = resolve(stripUIDs[strip] ?? nil)
            stripSourceAssigned[strip.rawValue] = stripDevices[strip] != nil
        }
        for bus in allBuses { busDevices[bus] = resolve(busUIDs[bus] ?? nil) }

        let oldRate = engineSampleRate, oldFrames = bufferSize
        masterDeviceID = busDevices[.A1]?.id
        requestedFrames = preferredFrames
        bufferAttempts.removeAll()
        if let id = masterDeviceID {
            let manager = AudioDeviceManager.shared
            if let preferredRate, abs(manager.getDeviceSampleRate(id: id) - preferredRate) >= 1 { try? manager.setDeviceSampleRate(id: id, rate: preferredRate) }
            applyBuffer(id, normal: preferredFrames)
            let rate = manager.getDeviceSampleRate(id: id)
            engineSampleRate = rate > 0 ? rate : 48000
            bufferSize = manager.getDeviceBufferSize(id: id)
        } else {
            // The fallback clock, and the reserves of the other devices, follow the mode too.
            bufferSize = lowLatencyFrames ?? preferredFrames ?? max(bufferSize, 256)
        }
        // New converter objects: fresh resampler state, current device rate and buffer.
        for strip in allStrips { configureInputIO(strip) }
        for bus in allBuses where bus != .A1 { configureOutputIO(bus) }
        for (_, dsp) in stripDSPs { dsp.reset() }
        for (_, dsp) in busDSPs { dsp.reset() }
        for index in stripWasIdle.indices { stripWasIdle[index] = false }
        for (strip, _) in currentPans { currentPans[strip] = 0 }
        if abs(oldRate - engineSampleRate) >= 1 || oldFrames != bufferSize { resetClockProcessing() }
        let slots = inserts.values.flatMap { $0 }
        if relaunchPlugins {
            // Manual restart: fresh worker processes, as after an app relaunch. The IO is
            // stopped, so in-place relaunch is safe; capture recent editor edits first.
            for slot in slots { slot.requestSnapshot() }
            let deadline = Date().addingTimeInterval(0.5)
            while !slots.allSatisfy({ $0.snapshotReady }) && Date() < deadline { usleep(10_000) }
            for slot in slots { slot.retry() }
        }
        for slot in slots {
            slot.setSynchronous(synchronousInserts)
            if resetPlugins && !relaunchPlugins { slot.requestPluginReset() }
            slot.armLatenessGrace(seconds: 5)
        }
        start()
    }

    /// True while an assigned stream could not be started (start error, or A1 running
    /// on the fallback timer although a master device is assigned). The fallback timer
    /// keeps the heartbeat moving, so the stall watchdog alone never notices this.
    public var hasFailedStreams: Bool {
        guard isRunning else { return false }
        if masterDeviceID != nil && masterIOProcID == nil { return true }
        return inputIOs.values.contains { $0.lastError != nil } || outputIOs.values.contains { $0.lastError != nil }
            || dawOutputs.values.contains { $0.lastError != nil }
    }

    // MARK: - Device Configuration

    public func assignInputDevice(strip: StripID, device: AudioDeviceInfo?) {
        let resume = isRunning
        stop()
        defer { if resume { start() } }
        os_unfair_lock_lock(stateLock)
        stripSettings[strip]?.deviceUID = device?.uid
        drainRetiredSettingsLocked()
        os_unfair_lock_unlock(stateLock)
        stripDevices[strip] = device
        stripSourceAssigned[strip.rawValue] = device != nil
        configureInputIO(strip)
    }

    /// Converters read the device's buffer size when they are built, so it is set first.
    private func inputIO(_ id: AudioObjectID, _ ring: StereoRingBuffer, channelOffset: Int, left: Int?, right: Int?) -> AudioInputIO {
        applyBuffer(id)
        return AudioInputIO(deviceID: id, engineRate: engineSampleRate, ringBuffer: ring, channelOffset: channelOffset, leftChannel: left, rightChannel: right, engineFrames: bufferSize, lowLatency: isLowLatency)
    }
    private func outputIO(_ id: AudioObjectID, _ ring: StereoRingBuffer, channelOffset: Int = 0, left: Int? = nil, right: Int? = nil) -> AudioOutputIO {
        applyBuffer(id)
        return AudioOutputIO(deviceID: id, engineRate: engineSampleRate, ringBuffer: ring, channelOffset: channelOffset, leftChannel: left, rightChannel: right, engineFrames: bufferSize, lowLatency: isLowLatency)
    }

    /// Builds the IO for one strip from its stored device. Requires stopped IO.
    private func configureInputIO(_ strip: StripID) {
        let device = stripDevices[strip]
        inputIOs[strip]?.stop()
        inputIOs[strip] = nil
        inputRingBuffers[strip]?.reset()
        directInputs[strip.rawValue] = false

        if let bus = dawBus(for: strip) {
            dawOutputs[bus]?.stop(); dawOutputs[bus] = nil
            dawEndpoints[strip] = device.flatMap { DAWDuplexTransport.endpoint($0.id) }
            dawRings[bus]?.reset()
            if let endpoint = dawEndpoints[strip], let ring = dawRings[bus] {
                dawOutputs[bus] = outputIO(endpoint, ring)
            }
        }
        guard let dev = device, let ring = inputRingBuffers[strip] else { return }
        guard internalBus(dev.uid) == nil else { return }
        let actualID = dawEndpoints[strip] ?? dev.id
        if actualID == masterDeviceID { directInputs[strip.rawValue] = true; return }
        inputIOs[strip] = inputIO(actualID, ring, channelOffset: stripSettings[strip]?.channelOffset ?? 0, left: stripSettings[strip]?.leftChannel, right: stripSettings[strip]?.rightChannel)
    }

    public func assignOutputDevice(bus: BusID, device: AudioDeviceInfo?) {
        let resume = isRunning
        stop()
        defer { if resume { start() } }
        os_unfair_lock_lock(stateLock)
        busSettings[bus]?.deviceUID = device?.uid
        drainRetiredSettingsLocked()
        os_unfair_lock_unlock(stateLock)
        busDevices[bus] = device

        if bus == .A1 {
            // Bus A1 is Master Clock
            stopMasterIO()
            masterDeviceID = device?.id
            let oldRate = engineSampleRate
            let oldFrames = bufferSize
            if let dev = device {
                applyBuffer(dev.id, normal: requestedFrames)
                engineSampleRate = dev.sampleRate > 0 ? dev.sampleRate : 48000.0
                bufferSize = AudioDeviceManager.shared.getDeviceBufferSize(id: dev.id)
            }
            if abs(oldRate - engineSampleRate) >= 1.0 || oldFrames != bufferSize {
                rebuildClockDependentIO()
                resetClockProcessing()
            }
            // A different master changes which strips and buses are served directly.
            for strip in allStrips where stripDevices[strip] != nil { configureInputIO(strip) }
            for other in allBuses where other != .A1 && busDevices[other] != nil { configureOutputIO(other) }
        } else {
            configureOutputIO(bus)
        }
    }

    /// Builds the IO for one secondary bus from its stored device. Requires stopped IO.
    private func configureOutputIO(_ bus: BusID) {
        outputIOs[bus]?.stop()
        outputIOs[bus] = nil
        outputRingBuffers[bus]?.reset()
        directOutputs[bus.rawValue] = false
        guard let dev = busDevices[bus], let ring = outputRingBuffers[bus] else { return }
        if dev.id == masterDeviceID { directOutputs[bus.rawValue] = true; return }
        outputIOs[bus] = outputIO(dev.id, ring, channelOffset: busSettings[bus]?.channelOffset ?? 0, left: busSettings[bus]?.leftChannel, right: busSettings[bus]?.rightChannel)
    }

    /// Input and secondary-output converters are constructed against the A1
    /// master clock. Recreate them whenever that clock rate changes. This also
    /// fixes startup, where virtual devices are commonly assigned before A1.
    private func rebuildClockDependentIO() {
        for (strip, endpoint) in dawEndpoints {
            guard let bus = dawBus(for: strip), let ring = dawRings[bus] else { continue }
            dawOutputs[bus]?.stop(); ring.reset()
            dawOutputs[bus] = outputIO(endpoint, ring)
        }
        let inputs = inputIOs.map { ($0.key, $0.value.deviceID, $0.value.channelOffset, $0.value.leftChannel, $0.value.rightChannel) }
        let outputs = outputIOs.map { ($0.key, $0.value.deviceID, $0.value.channelOffset, $0.value.leftChannel, $0.value.rightChannel) }

        for (_, io) in inputIOs { io.stop() }
        for (_, io) in outputIOs { io.stop() }
        inputIOs.removeAll(keepingCapacity: true)
        outputIOs.removeAll(keepingCapacity: true)

        for (strip, deviceID, channelOffset, leftChannel, rightChannel) in inputs {
            guard let ring = inputRingBuffers[strip] else { continue }
            inputIOs[strip] = inputIO(deviceID, ring, channelOffset: channelOffset, left: leftChannel, right: rightChannel)
        }
        for (bus, deviceID, channelOffset, leftChannel, rightChannel) in outputs {
            guard let ring = outputRingBuffers[bus] else { continue }
            outputIOs[bus] = outputIO(deviceID, ring, channelOffset: channelOffset, left: leftChannel, right: rightChannel)
        }
    }

    public func reconcileDevices(_ devices: [AudioDeviceInfo]) {
        // A device event (headphones in/out) usually changes several endpoints at once.
        // Stop the engine once for all of them instead of restarting it per endpoint:
        // each restart stops and starts every IOProc synchronously on the caller.
        let resume = isRunning
        var stopped = false
        func beginChange() { if !stopped { stop(); stopped = true } }
        defer { if stopped && resume { start() } }
        for strip in allStrips {
            let device = devices.first { $0.uid == stripSettings[strip]?.deviceUID }
            if internalBus(device?.uid) != nil && inputIOs[strip] == nil && !directInputs[strip.rawValue] { continue }
            let actualID = internalBus(device?.uid) != nil ? nil : dawBus(for: strip) != nil ? device.flatMap { DAWDuplexTransport.endpoint($0.id) } ?? device?.id : device?.id
            let wantsDirect = actualID != nil && actualID == masterDeviceID
            var changed: Bool
            if wantsDirect || directInputs[strip.rawValue] {
                changed = wantsDirect != directInputs[strip.rawValue] || stripDevices[strip]?.id != device?.id
            } else {
                changed = inputIOs[strip]?.deviceID != actualID || (device != nil && inputIOs[strip]?.deviceSampleRate != device?.sampleRate || (device != nil && inputIOs[strip]?.deviceBufferSize != AudioDeviceManager.shared.getDeviceBufferSize(id: actualID ?? device!.id)))
            }
            if changed {
                beginChange()
                let saved = stripSettings[strip]?.deviceUID
                assignInputDevice(strip: strip, device: device)
                updateStripSettings(strip: strip) { $0.deviceUID = saved }
            }
        }
        for bus in allBuses {
            let device = devices.first { $0.uid == busSettings[bus]?.deviceUID }
            let direct = bus != .A1 && directOutputs[bus.rawValue]
            let currentID = bus == .A1 || direct ? (bus == .A1 ? masterDeviceID : busDevices[bus]?.id) : outputIOs[bus]?.deviceID
            let changedFrames = !direct && (device.map { AudioDeviceManager.shared.getDeviceBufferSize(id: $0.id) != (bus == .A1 ? bufferSize : outputIOs[bus]?.deviceBufferSize) } ?? false)
            let changedRate = device != nil && !direct && (bus == .A1 ? engineSampleRate : outputIOs[bus]?.deviceSampleRate) != device?.sampleRate
            let changedDirect = bus != .A1 && device != nil && (device?.id == masterDeviceID) != direct
            if changedFrames || currentID != device?.id || changedRate || changedDirect {
                beginChange()
                let saved = busSettings[bus]?.deviceUID
                // Set in the interface's own control panel: follow it instead of undoing it.
                if bus == .A1, !isLowLatency, changedFrames, currentID == device?.id, let device { requestedFrames = AudioDeviceManager.shared.getDeviceBufferSize(id: device.id) }
                assignOutputDevice(bus: bus, device: device)
                updateBusSettings(bus: bus) { $0.deviceUID = saved }
            }
        }
    }

    // MARK: - Settings Updates

    public func updateStripSettings(strip: StripID, update: (inout StripSettings) -> Void) {
        os_unfair_lock_lock(stateLock)
        if var s = stripSettings[strip] {
            update(&s)
            stripSettings[strip] = s
        }
        drainRetiredSettingsLocked()
        os_unfair_lock_unlock(stateLock)
    }

    public func updateBusSettings(bus: BusID, update: (inout BusSettings) -> Void) {
        os_unfair_lock_lock(stateLock)
        if var b = busSettings[bus] {
            update(&b)
            busSettings[bus] = b
        }
        drainRetiredSettingsLocked()
        os_unfair_lock_unlock(stateLock)
    }

    public func getStripMeter(strip: StripID) -> MeterLevel {
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        drainRetiredSettingsLocked() // Meter polling also bounds how long a retired snapshot lives.
        return stripMeters[strip] ?? MeterLevel()
    }

    /// For the time in which nothing polls the meters.
    func reclaimRetiredSettings() {
        os_unfair_lock_lock(stateLock); drainRetiredSettingsLocked(); os_unfair_lock_unlock(stateLock)
    }

    public func getBusMeter(bus: BusID) -> MeterLevel {
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        return busMeters[bus] ?? MeterLevel()
    }

    /// The recorder's source as it is recorded, whatever the measuring point.
    func getRecorderMeter() -> MeterLevel {
        os_unfair_lock_lock(stateLock); defer { os_unfair_lock_unlock(stateLock) }
        return recorderMeter
    }

    // MARK: - Master Audio Callback & Processing

    private func startMasterIO(deviceID: AudioObjectID) {
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, deviceID, nil) { [weak self] inNow, inInputData, inInputTime, outOutputData, outOutputTime in
            guard let self = self else { return }
            self.processMasterCycle(inputData: inInputData, outputData: outOutputData)
        }

        guard status == noErr, let validProc = proc else {
            deviceErrors.append("A1: IOProc creation failed (OSStatus \(status))")
            print("Failed to create master IOProc for device \(deviceID): status \(status)")
            startFallbackTimer()
            return
        }

        self.masterIOProcID = validProc
        let startStatus = AudioDeviceStart(deviceID, validProc)
        if startStatus != noErr {
            AudioDeviceDestroyIOProcID(deviceID, validProc)
            masterIOProcID = nil
            deviceErrors.append("A1: device start failed (OSStatus \(startStatus))")
            print("Failed to start master device \(deviceID): status \(startStatus)")
            startFallbackTimer()
        }
    }

    private func stopMasterIO() {
        if let masterID = masterDeviceID, let proc = masterIOProcID {
            AudioDeviceStop(masterID, proc)
            AudioDeviceDestroyIOProcID(masterID, proc)
            masterIOProcID = nil
        }
    }

    private func startFallbackTimer() {
        guard fallbackTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: fallbackQueue)
        let intervalNS = Int(Double(bufferSize) / engineSampleRate * 1_000_000_000.0)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(intervalNS), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            self?.processMasterCycle(inputData: nil, outputData: nil)
        }
        timer.resume()
        self.fallbackTimer = timer
    }

    private func stopFallbackTimer() {
        fallbackTimer?.cancel()
        fallbackTimer = nil
        fallbackQueue.sync {}
    }

    @inline(__always) private func processStage(_ stage: BusProcessingStage, bus: BusID, buffer bBuf: UnsafeMutablePointer<Float>, dsp: BusDSP, setting: BusSettings, chains: InsertChainSnapshot, latency processedLatency: inout Int, frames clampedFrames: Int, alignSidechains: Bool) {
        switch stage {
        case .preInserts, .postInserts:
            processedLatency = processInserts(chains, target: .bus(bus), position: stage == .preInserts ? .pre : .post,
                                              buffer: bBuf, upstream: processedLatency, frames: clampedFrames, alignSidechains: alignSidechains)
        case .eq:
            dsp.processEQ(buffer: bBuf, frames: clampedFrames, sampleRate: Float(engineSampleRate), config: setting.eqConfig, enabled: setting.isEQEnabled)
            spectrumCapture.write(bus: bus, buffer: bBuf, frames: clampedFrames, sampleRate: Float(engineSampleRate))
        case .fader:
            dsp.process(buffer: bBuf, frames: clampedFrames, sampleRate: Float(engineSampleRate), gainDB: setting.gainDB,
                        isMuted: setting.isMuted, mode: setting.mode, limiterEnabled: false)
        case .limiter:
            let lookahead = option(.lowLatency) ? 0 : setting.limiterLookaheadMS ?? 0
            dsp.processLimiter(buffer: bBuf, frames: clampedFrames, sampleRate: Float(engineSampleRate),
                               enabled: setting.isLimiterEnabled ?? true, thresholdDB: setting.limiterThresholdDB ?? -0.91515,
                               ceilingDB: setting.limiterCeilingDB ?? 0, lookaheadMS: lookahead)
            processedLatency += BusDSP.limiterLatency(sampleRate: Float(engineSampleRate), milliseconds: lookahead, enabled: setting.isLimiterEnabled ?? true)
        }
    }

    @inline(__always) private func measure(_ buffer: UnsafePointer<Float>, _ frames: Int, after previous: MeterLevel?) -> MeterLevel {
        MeterCalculator.compute(buffer: buffer, frames: frames, previousPeakL: previous?.leftPeakDB ?? -100, previousPeakR: previous?.rightPeakDB ?? -100, sampleRate: Float(engineSampleRate))
    }
    /// The bus as it is at the measuring point.
    @inline(__always) private func meterBus(_ bus: BusID, _ buffer: UnsafePointer<Float>, frames: Int, metering: Bool) {
        if metering { realtimeBusMeters[bus] = measure(buffer, frames, after: realtimeBusMeters[bus]) }
        busAnalysisTap.write(bus: bus, buffer, frames: frames)
    }
    // Render callback only.
    private var wasMetering = true, metersUnpublished = false
    private var realtimeRecorderMeter = MeterLevel()
    private var recorderMeter = MeterLevel() // Guarded by stateLock.

    /// Mute gain last applied per graph node (render callback only).
    /// Negative until a node has rendered once: its first block takes the state as it is.
    private var muteGains = [Float](repeating: -1, count: MixerTopology.nodes)
    /// Mute stays authoritative over post-fader plugin tails, but the block in which
    /// it changes is faded. Zeroing that block outright threw away the fader's own
    /// ramp and cut the signal from full level to silence in one sample (a click).
    @inline(__always) private func applyMute(_ muted: Bool, node: Int, buffer: UnsafeMutablePointer<Float>, frames: Int) {
        let target: Float = muted ? 0 : 1
        if muteGains[node] < 0 { muteGains[node] = target }
        let current = muteGains[node]
        if current == target {
            if muted { memset(buffer, 0, frames * 8) }
            return
        }
        let step = (target - current) / Float(frames)
        for frame in 0..<frames {
            let gain = current + step * Float(frame + 1)
            buffer[frame * 2] *= gain; buffer[frame * 2 + 1] *= gain
        }
        muteGains[node] = target
    }

    /// Core mixing and processing loop
    private func processMasterCycle(inputData: UnsafePointer<AudioBufferList>?, outputData: UnsafeMutablePointer<AudioBufferList>?) {
        let cycleStart = mach_absolute_time()
        var frameCount = Int(bufferSize)
        if let outData = outputData {
            frameCount = StereoAudioBufferIO.frameCount(outData)
        }
        let clampedFrames = min(frameCount, maxFrameCapacity)
        guard clampedFrames > 0 else {
            if let outputData { StereoAudioBufferIO.clear(outputData) }
            return
        }
        insertDeadline = cycleStart + UInt64(Self.insertBudget * Double(clampedFrames) / max(1, engineSampleRate) * 1e9 * Double(timebase.denom) / Double(max(1, timebase.numer)))

        renderSequence &+= 1; vm_counter_store(heartbeat, renderSequence)
        // Load the chain snapshot after publishing the heartbeat (see reclaimRetiredChains).
        let chains = Unmanaged<InsertChainSnapshot>.fromOpaque(UnsafeRawPointer(bitPattern: UInt(vm_counter_load(chainPointer)))!).takeUnretainedValue()
        // Previous completed bus block is immutable during this render cycle.
        if clampedFrames > busTapFrames {
            for tap in busTaps.values { tap.advanced(by: busTapFrames * 2).update(repeating: 0, count: (clampedFrames - busTapFrames) * 2) }
            for tap in feedbackBusTaps.values { tap.advanced(by: busTapFrames * 2).update(repeating: 0, count: (clampedFrames - busTapFrames) * 2) }
        }
        // Never block the real-time callback behind UI work. If a control update
        // is in progress, use the previous complete snapshot for one cycle.
        if os_unfair_lock_trylock(stateLock) {
            if retiredStripSettings == nil && retiredBusSettings == nil {
                retiredStripSettings = realtimeStripSettings; realtimeStripSettings = stripSettings; realtimeStripReturns = stripReturns
                retiredBusSettings = realtimeBusSettings; realtimeBusSettings = busSettings
            }
            os_unfair_lock_unlock(stateLock)
        }
        let hidden = vm_counter_load(hiddenNodeMask)
        cycleHiddenMask = MixerTopology.Mask(truncatingIfNeeded: hidden)
        cycleDisabledMask = vm_counter_load(disabledInsertMask) | hidden
        let flags = vm_counter_load(optionFlags)
        let latencyCompensation = flags & Option.latencyCompensation.rawValue != 0
        let outputAlignment = flags & Option.outputBusAlignment.rawValue != 0 && flags & Option.lowLatency.rawValue == 0
        let metering = flags & Option.meteringOff.rawValue == 0
        let meterPoint = MeterPoint.decode(vm_counter_load(meterPointCode))
        let sidechainAlignment = flags & Option.sidechainAlignment.rawValue != 0
        let busOrder = vm_counter_load(packedBusOrder)
        let localStripSettings = realtimeStripSettings
        let localBusSettings = realtimeBusSettings

        // Check if any strip is Solo
        let anySolo = localStripSettings.contains { $0.value.isSolo && !isHidden($0.key.rawValue) }

        updateRenderGraph(chains)
        // After updateRenderGraph, which decides whether anything is routed this
        // cycle: clearing on the previous cycle's answer would let the first
        // cycle after a route is enabled add on top of a stale block.
        if cycleHasPartSends {
            for node in 0..<MixerTopology.nodes where partReceivers & (1 << node) != 0 {
                partSendBuffers[node].update(repeating: 0, count: clampedFrames * 2); partSendLatency[node] = 0
            }
        }
        for i in 0..<MixerTopology.nodes { nodeLatencies[i] = 0; realtimeCompensation[i] = 0 }
        if wasMetering && !metering {
            // The next look must not start with levels from the last one.
            for strip in allStrips { realtimeStripMeters[strip] = MeterLevel() }
            for bus in allBuses { realtimeBusMeters[bus] = MeterLevel() }
            realtimeRecorderMeter = MeterLevel()
        }
        if metering || wasMetering { metersUnpublished = true }
        wasMetering = metering
        // Snapshot every raw input before processing, so sidechains never depend on strip order.
        for strip in allStrips {
            if let buffer = stripMixBuffers[strip], let tap = stripTaps[strip] {
                if isHidden(strip.rawValue) {
                    memset(buffer, 0, clampedFrames * 8)
                } else if let bus = cycleReturnBus(strip), let busTap = busTaps[bus] {
                    buffer.update(from: busTap, count: clampedFrames * 2)
                } else if directInputs[strip.rawValue] {
                    let setting = localStripSettings[strip]
                    let read = inputData.map { StereoAudioBufferIO.read($0, into: buffer, capacity: clampedFrames, channelOffset: setting?.channelOffset ?? 0, leftChannel: setting?.leftChannel, rightChannel: setting?.rightChannel) } ?? 0
                    if read < clampedFrames { buffer.advanced(by: read * 2).update(repeating: 0, count: (clampedFrames - read) * 2) }
                } else { inputRingBuffers[strip]?.readForPlayback(into: buffer, frameCount: clampedFrames) }
                // One NaN or Inf from a driver would otherwise stay in every recursive
                // filter after it (0 * NaN is NaN) and turn each bus the strip feeds
                // into NaN, which the bus fader then silences for good. The sum is a
                // cheap vectorised test; the scrub only runs on a bad block.
                var sum: Float = 0
                vDSP_sve(buffer, 1, &sum, vDSP_Length(clampedFrames * 2))
                if !sum.isFinite { for index in 0..<(clampedFrames * 2) where !buffer[index].isFinite { buffer[index] = 0 } }
                tap.update(from: buffer, count: clampedFrames * 2)
            }
        }
        recorderPlayer?.renderPlayback(frames: clampedFrames, engineRate: engineSampleRate)
        // Render each dependency before its consumer. Only feedback edges read history.
        for node in renderGraph.order {
            if node < MixerTopology.strips {
                let strip = StripID(rawValue: node)!
                guard let mixBuf = stripMixBuffers[strip],
                      let dsp = stripDSPs[strip] else { continue }

                // A strip with no input, no inserts and no incoming sends can only
                // produce silence. Skip its PAD/EQ/dynamics on zeros (hidden strips,
                // unplugged devices); it renders as silence with a silent meter.
                if isHidden(node) || !stripSourceAssigned[node] && cycleReturnBus(strip) == nil && chains.chains[node].isEmpty && !(cycleHasPartSends && partReceivers & (1 << node) != 0) {
                    stripWasIdle[node] = true
                    for slot in chains.chains[node] { slot.insert.markIdle() }
                    memset(mixBuf, 0, clampedFrames * 8)
                    stripHistories[strip]?.invalidate()
                    realtimeStripMeters[strip] = MeterLevel()
                    continue
                }
                if stripWasIdle[node] { stripWasIdle[node] = false; dsp.reset() }
                let setting = localStripSettings[strip] ?? StripSettings()
                let effectivelyMuted = setting.isMuted || (anySolo && !setting.isSolo)

                // Para-out sends into this strip join its input before any processing,
                // carrying the latency of the inserts that produced them.
                var sendLatency = 0
                if cycleHasPartSends && partReceivers & (1 << node) != 0 {
                    vDSP_vadd(mixBuf, 1, partSendBuffers[node], 1, mixBuf, 1, vDSP_Length(clampedFrames * 2))
                    sendLatency = partSendLatency[node]
                }
                @inline(__always) func meterStrip(_ buffer: UnsafePointer<Float>) {
                    if metering { realtimeStripMeters[strip] = measure(buffer, clampedFrames, after: realtimeStripMeters[strip]) }
                }
                if meterPoint == .input { meterStrip(mixBuf) }
                let preLatency = processInserts(chains, target: .strip(strip), position: .pre, buffer: mixBuf, upstream: sendLatency, frames: clampedFrames, alignSidechains: sidechainAlignment)
                if meterPoint == .preInserts { meterStrip(mixBuf) }
                dsp.process(
                    buffer: mixBuf,
                    frames: clampedFrames,
                    sampleRate: Float(engineSampleRate),
                    gainDB: setting.gainDB,
                    isMuted: effectivelyMuted,
                    dynamicsConfig: setting.dynamics,
                    colorPad: setting.colorPad,
                    eq: setting.eq,
                    isVirtual: strip.isVirtual,
                    isKaraoke: setting.isKaraoke,
                    padMode: setting.padMode ?? .colorPan,
                    padState: setting.padMode == .pitch ? (setting.padPitch ?? PadState()) : setting.padMode == .formant ? (setting.padFormant ?? PadState()) : (setting.padModulation ?? PadState()),
                    pitchSmooth: setting.pitchSmooth ?? false,
                    beforeFader: metering && meterPoint == .eq ? routeScratch : nil
                )
                if meterPoint == .eq { meterStrip(routeScratch) }

                let pan = min(1, max(-1, (strip.isVirtual || setting.padMode == .pan) ? (setting.pan ?? 0) : 0))
                var smoothedPan = currentPans[strip] ?? 0
                let panStep = (pan - smoothedPan) / Float(clampedFrames)
                if pan != 0 || smoothedPan != 0 { for frame in 0..<clampedFrames {
                    smoothedPan += panStep
                    mixBuf[frame * 2] *= smoothedPan > 0 ? 1 - smoothedPan : 1
                    mixBuf[frame * 2 + 1] *= smoothedPan < 0 ? 1 + smoothedPan : 1
                } }
                currentPans[strip] = pan
                if meterPoint == .fader || meterPoint == .limiter { meterStrip(mixBuf) } // A strip has no limiter.
                nodeLatencies[node] = processInserts(chains, target: .strip(strip), position: .post, buffer: mixBuf, upstream: preLatency + (strip.isVirtual ? 0 : InputPadDSP.latencyFrames(mode: setting.padMode ?? .colorPan, smooth: setting.pitchSmooth ?? false, rate: Float(engineSampleRate))), frames: clampedFrames, alignSidechains: sidechainAlignment)
                if meterPoint == .postInserts { meterStrip(mixBuf) }
                applyMute(effectivelyMuted, node: node, buffer: mixBuf, frames: clampedFrames)
                // Unrouted (e.g. hidden) strips skip the history so its memory is never committed.
                let routed = cycleStripRoutes[node] | (mixedStripRoutes[node] ?? 0) != 0
                if stripNeedsHistory[node] || (routed && (latencyCompensation || sidechainAlignment)) { stripHistories[strip]?.write(mixBuf, frames: clampedFrames) }
                else { stripHistories[strip]?.invalidate() }
                if meterPoint == .output { meterStrip(mixBuf) }
            } else {
                let bus = BusID(rawValue: node - MixerTopology.strips)!
                guard let bBuf = busMixBuffers[bus], let dsp = busDSPs[bus] else { continue }
                if isHidden(node) {
                    busWasHidden[bus.rawValue] = true
                    for slot in chains.chains[node] { slot.insert.markIdle() }
                    memset(bBuf, 0, clampedFrames * 8)
                    busManualLatencies[bus.rawValue] = 0
                    busDelays[bus]?.reset(); busOutputDelays[bus]?.reset(); playbackDelays[bus]?.reset()
                    realtimeBusMeters[bus] = MeterLevel()
                    continue
                }
                if busWasHidden[bus.rawValue] { busWasHidden[bus.rawValue] = false; dsp.reset() }
                let setting = localBusSettings[bus] ?? BusSettings()
                let alignRoutes = latencyCompensation || sidechainAlignment
                var incomingLatency = 0
                if alignRoutes {
                    for strip in allStrips where (cycleStripRoutes[strip.rawValue] | (mixedStripRoutes[strip.rawValue] ?? 0)) & (1 << bus.rawValue) != 0 {
                        incomingLatency = max(incomingLatency, nodeLatencies[MixerTopology.node(strip)])
                    }
                }
                // A para-out send arrives with the latency of the insert that produced it.
                // It counts like a routed strip: without this, a strip routed straight to
                // the bus ran ahead of a part sent to the same bus by the insert's latency.
                let receivesParts = cycleHasPartSends && partReceivers & (1 << node) != 0
                if alignRoutes && receivesParts { incomingLatency = max(incomingLatency, partSendLatency[node]) }
                memset(bBuf, 0, clampedFrames * 8)
                for strip in allStrips where (cycleStripRoutes[strip.rawValue] | (mixedStripRoutes[strip.rawValue] ?? 0)) & (1 << bus.rawValue) != 0 {
                    let delay = alignRoutes ? incomingLatency - nodeLatencies[MixerTopology.node(strip)] : 0
                    let isOn = cycleStripRoutes[strip.rawValue] & (1 << bus.rawValue) != 0
                    let wasOn = mixedStripRoutes[strip.rawValue].map { $0 & (1 << bus.rawValue) != 0 } ?? isOn
                    if isOn != wasOn {
                        if delay == 0, let source = stripMixBuffers[strip] { routeScratch.update(from: source, count: clampedFrames * 2) }
                        else { stripHistories[strip]?.read(into: routeScratch, frames: clampedFrames, delay: delay) }
                        let step: Float = (isOn ? 1 : -1) / Float(clampedFrames)
                        var gain: Float = isOn ? 0 : 1
                        for frame in 0..<clampedFrames {
                            gain += step
                            bBuf[frame * 2] += routeScratch[frame * 2] * gain; bBuf[frame * 2 + 1] += routeScratch[frame * 2 + 1] * gain
                        }
                    } else if delay == 0, let source = stripMixBuffers[strip] {
                        vDSP_vadd(bBuf, 1, source, 1, bBuf, 1, vDSP_Length(clampedFrames * 2))
                    } else {
                        stripHistories[strip]?.read(into: routeScratch, frames: clampedFrames, delay: delay)
                        vDSP_vadd(bBuf, 1, routeScratch, 1, bBuf, 1, vDSP_Length(clampedFrames * 2))
                    }
                    realtimeCompensation[strip.rawValue] = max(realtimeCompensation[strip.rawValue], delay)
                }
                // Para-out sends from inserts that already ran this cycle.
                if receivesParts {
                    // And the sends wait for a later strip. They share one accumulator, so
                    // sends of different latency into one bus are aligned to the latest.
                    if alignRoutes { partDelays[bus]?.process(partSendBuffers[node], frames: clampedFrames, delay: incomingLatency - partSendLatency[node]) }
                    vDSP_vadd(bBuf, 1, partSendBuffers[node], 1, bBuf, 1, vDSP_Length(clampedFrames * 2))
                }
                // Tape playback is another zero-latency input to the bus summing point.
                routeScratch.update(repeating: 0, count: clampedFrames * 2)
                recorderPlayer?.mixRenderedPlayback(bus: bus, buffer: routeScratch, frames: clampedFrames)
                playbackDelays[bus]?.process(routeScratch, frames: clampedFrames, delay: incomingLatency)
                vDSP_vadd(bBuf, 1, routeScratch, 1, bBuf, 1, vDSP_Length(clampedFrames * 2))

                var processedLatency = incomingLatency
                if meterPoint == .input { meterBus(bus, bBuf, frames: clampedFrames, metering: metering) }
                for index in 0..<5 {
                    let stage = BusProcessingStage.unpacked(busOrder, at: index)
                    processStage(stage, bus: bus, buffer: bBuf, dsp: dsp, setting: setting, chains: chains,
                                 latency: &processedLatency, frames: clampedFrames, alignSidechains: sidechainAlignment)
                    if meterPoint.stage == stage { meterBus(bus, bBuf, frames: clampedFrames, metering: metering) }
                }
                let manualDelay = Int(min(500, max(0, setting.delayMilliseconds ?? 0)) * engineSampleRate / 1000)
                busManualLatencies[bus.rawValue] = manualDelay
                busDelays[bus]?.process(bBuf, frames: clampedFrames, delay: manualDelay)
                nodeLatencies[node] = processedLatency + manualDelay
                // Mute remains authoritative even when a post-fader plugin emits tails.
                applyMute(setting.isMuted, node: node, buffer: bBuf, frames: clampedFrames)
            }
        }
        // Next cycle: keep delay history only for strips some route actually delays.
        for strip in allStrips { stripNeedsHistory[strip.rawValue] = realtimeCompensation[strip.rawValue] > 0 }

        // Freeze feedback sidechain taps before output-only PDC. Cyclic alignment is
        // deliberately excluded: L(a) >= L(b)+block and L(b) >= L(a)+block has no solution.
        for bus in allBuses {
            if let source = busMixBuffers[bus], let tap = feedbackBusTaps[bus] {
                tap.update(from: source, count: clampedFrames * 2)
            }
        }
        var maximumOutputLatency = 0
        for bus in allBuses { maximumOutputLatency = max(maximumOutputLatency, nodeLatencies[MixerTopology.node(bus)] - busManualLatencies[bus.rawValue]) }
        for bus in allBuses where !isHidden(MixerTopology.node(bus)) {
            guard let bBuf = busMixBuffers[bus] else { continue }
            let setting = localBusSettings[bus] ?? BusSettings()
            let delay = outputAlignment ? maximumOutputLatency - (nodeLatencies[MixerTopology.node(bus)] - busManualLatencies[bus.rawValue]) : 0
            realtimeCompensation[MixerTopology.node(bus)] = delay
            busOutputDelays[bus]?.process(bBuf, frames: clampedFrames, delay: delay)
            if meterPoint == .output { meterBus(bus, bBuf, frames: clampedFrames, metering: metering) }
            if metering { realtimeBusMeters[bus]?.limiterReductionDB = setting.isMuted ? 0 : (busDSPs[bus]?.limiterReductionDB ?? 0) }

            if dawOutputs[bus] != nil { dawRings[bus]?.write(from: bBuf, frameCount: clampedFrames, at: HostClock.now) }
            // Route Bus samples to destination
            if bus == .A1 {
                // Directly write to Master Hardware Output buffer if present
                if let outData = outputData {
                    StereoAudioBufferIO.write(bBuf, frames: clampedFrames, to: outData, channelOffset: setting.channelOffset ?? 0, leftChannel: setting.leftChannel, rightChannel: setting.rightChannel)
                }
            } else if directOutputs[bus.rawValue] {
                // Same device as A1: other channels of the master buffer. A1 (first in order) cleared it.
                if let outData = outputData {
                    StereoAudioBufferIO.write(bBuf, frames: clampedFrames, to: outData, channelOffset: setting.channelOffset ?? 0, leftChannel: setting.leftChannel, rightChannel: setting.rightChannel, clearFirst: false)
                }
            } else {
                // Secondary buses write to their ring buffers
                outputRingBuffers[bus]?.write(from: bBuf, frameCount: clampedFrames, at: HostClock.now)
            }
        }

        // Tap Audio for Recorder
        for bus in allBuses {
            if let source = busMixBuffers[bus], let tap = busTaps[bus] { tap.update(from: source, count: clampedFrames * 2) }
        }
        busTapFrames = clampedFrames

        if let recorder = recorderPlayer, recorder.recordingActive {
            let recBuffer: UnsafePointer<Float>?
            switch recorder.realtimeRecordingSource.target {
            case .bus(let bus): recBuffer = busMixBuffers[bus].map { UnsafePointer($0) }
            case .strip(let strip): recBuffer = stripMixBuffers[strip].map { UnsafePointer($0) }
            }
            if let buf = recBuffer {
                recorder.pushRecordingFrames(buffer: buf, frames: clampedFrames)
            }
        }

        if metering, let target = recorderPlayer?.realtimeRecordingSource.target {
            // What the file gets, wherever the other meters measure.
            switch target {
            case .bus(let bus):
                if meterPoint == .output { realtimeRecorderMeter = realtimeBusMeters[bus] ?? MeterLevel() }
                else if let source = busMixBuffers[bus] { realtimeRecorderMeter = measure(source, clampedFrames, after: realtimeRecorderMeter) }
            case .strip(let strip):
                if meterPoint == .output { realtimeRecorderMeter = realtimeStripMeters[strip] ?? MeterLevel() }
                else if let source = stripMixBuffers[strip] { realtimeRecorderMeter = measure(source, clampedFrames, after: realtimeRecorderMeter) }
            }
        }

        // Meter publication is best-effort; dropping one visual frame is always
        // preferable to missing an audio deadline.
        if os_unfair_lock_trylock(stateLock) {
            for i in 0..<MixerTopology.nodes { publishedCompensation[i] = realtimeCompensation[i]; publishedNodeLatencies[i] = nodeLatencies[i] }
            if metersUnpublished {
                metersUnpublished = false
                for strip in allStrips { stripMeters[strip] = realtimeStripMeters[strip] }
                for bus in allBuses { busMeters[bus] = realtimeBusMeters[bus] }
                recorderMeter = realtimeRecorderMeter
            }
            os_unfair_lock_unlock(stateLock)
        }
        for node in 0..<MixerTopology.strips { mixedStripRoutes[node] = cycleStripRoutes[node] }
        let elapsed = (mach_absolute_time() - cycleStart) * UInt64(timebase.numer) / UInt64(max(1, timebase.denom))
        vm_counter_store(cycleNanos, elapsed)
        if elapsed > vm_counter_load(cycleMaxNanos) { vm_counter_store(cycleMaxNanos, elapsed) }
        if Double(elapsed) > Double(clampedFrames) / engineSampleRate * 1e9 { vm_counter_store(cycleOverruns, vm_counter_load(cycleOverruns) + 1) }
    }

    // MARK: - Diagnostics (main thread)

    /// One log line: clock, failed streams, and per-path ring health (wake/rebuild logging).
    func diagnosticsSummary() -> String {
        let report = diagnostics(resetPeak: false)
        var parts = ["running=\(report.running)", "rate=\(Int(report.sampleRate))", "frames=\(report.bufferFrames)",
                     "fallback=\(report.usingFallbackClock)", "overruns=\(report.cycleOverruns)"]
        for path in report.inputs + report.outputs where path.mode != .none && path.mode != .internalReturn {
            parts.append("\(path.name):\(path.mode.rawValue) u=\(path.underruns) o=\(path.overflows) ppm=\(Int(path.correctionPPM))")
        }
        let late = inserts.values.flatMap { $0 }.filter { $0.faultCode != 0 }.map { "\($0.config.name):fault\($0.faultCode)" }
        if !late.isEmpty { parts.append("plugins=" + late.joined(separator: ",")) }
        if !deviceErrors.isEmpty { parts.append("errors=" + deviceErrors.joined(separator: ";")) }
        return parts.joined(separator: " ")
    }

    /// Estimate from the sizes in use and what the drivers report (main thread). A frame
    /// waits for its device block to fill, then for the reserve and the engine's own block.
    func inputLatency(_ strip: StripID) -> EngineDiagnostics.PathLatency? {
        let manager = AudioDeviceManager.shared
        if directInputs[strip.rawValue], let master = masterDeviceID {
            return .init(device: Double(manager.hardwareLatency(id: master, output: false)) + Double(bufferSize))
        }
        guard let io = inputIOs[strip] else { return nil }
        let scale = engineSampleRate / io.deviceSampleRate
        return .init(device: (Double(manager.hardwareLatency(id: io.deviceID, output: false)) + Double(io.deviceBufferSize)) * scale,
                     link: io.linkFrames + Double(bufferSize), raised: io.reserveWasRaised)
    }
    func outputLatency(_ bus: BusID) -> EngineDiagnostics.PathLatency? {
        let manager = AudioDeviceManager.shared
        if bus == .A1 || directOutputs[bus.rawValue] {
            return masterDeviceID.map { .init(device: Double(manager.hardwareLatency(id: $0, output: true)) + Double(bufferSize)) }
        }
        guard let io = outputIOs[bus] else { return nil }
        let scale = engineSampleRate / io.deviceSampleRate
        return .init(device: (Double(manager.hardwareLatency(id: io.deviceID, output: true)) + Double(io.deviceBufferSize)) * scale,
                     link: io.linkFrames + Double(io.deviceBufferSize) * scale, raised: io.reserveWasRaised)
    }

    func diagnostics(resetPeak: Bool) -> EngineDiagnostics {
        var report = EngineDiagnostics()
        report.running = isRunning
        report.sampleRate = engineSampleRate
        report.bufferFrames = Int(bufferSize)
        report.cycles = vm_counter_load(heartbeat)
        report.cycleMicros = Double(vm_counter_load(cycleNanos)) / 1000
        report.cycleMaxMicros = Double(vm_counter_load(cycleMaxNanos)) / 1000
        report.cycleOverruns = vm_counter_load(cycleOverruns)
        if resetPeak { vm_counter_store(cycleMaxNanos, 0) }
        report.usingFallbackClock = isRunning && masterIOProcID == nil
        if let master = masterDeviceID { report.masterLatency = AudioDeviceManager.shared.deviceLatency(id: master) }
        for strip in allStrips {
            var item = EngineDiagnostics.Path(name: strip.shortName)
            if directInputs[strip.rawValue] { item.mode = .direct }
            else if internalBus(stripSettings[strip]?.deviceUID) != nil { item.mode = .internalReturn }
            else if let io = inputIOs[strip] {
                item.mode = .ring
                item.correctionPPM = io.correctionPPM
            }
            if let ring = inputRingBuffers[strip] {
                item.fill = ring.fillRatio(); item.underruns = ring.underruns; item.overflows = ring.overflows
            }
            item.latency = nodeLatency(.strip(strip)); item.outside = inputLatency(strip)
            report.inputs.append(item)
        }
        for bus in allBuses {
            var item = EngineDiagnostics.Path(name: bus.name)
            if bus == .A1 { item.mode = masterDeviceID == nil ? .none : .master }
            else if directOutputs[bus.rawValue] { item.mode = .direct }
            else if let io = outputIOs[bus] {
                item.mode = .ring
                item.correctionPPM = io.correctionPPM
                if let ring = outputRingBuffers[bus] { item.fill = ring.fillRatio(); item.underruns = ring.underruns; item.overflows = ring.overflows }
            }
            item.latency = nodeLatency(.bus(bus)) + compensationSamples(target: .bus(bus)); item.outside = outputLatency(bus)
            report.outputs.append(item)
        }
        return report
    }
}
