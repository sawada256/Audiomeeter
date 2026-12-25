import Foundation

/// Node layout shared by the render graph, latency arrays and node masks:
/// eight input strips (raw values 0...7) followed by eight output buses.
enum MixerTopology {
    /// One bit per node. 32 bits leave headroom: with 16 nodes in a UInt16,
    /// `(1 << nodes) - 1` would shift the bit out and trap on the subtraction.
    typealias Mask = UInt32
    static let strips = 8, buses = 8, nodes = 16
    static func node(_ strip: StripID) -> Int { strip.rawValue }
    static func node(_ bus: BusID) -> Int { strips + bus.rawValue }
    static func node(_ destination: PartDestination) -> Int {
        switch destination { case .bus(let bus): return node(bus); case .strip(let strip): return node(strip) }
    }
    /// Nodes reachable from `start` over `edges` (bitmask per node). Fixed-size and
    /// allocation-free, so the render callback can use it.
    static func reachable(from start: Int, _ edges: [Mask]) -> Mask {
        var reach = edges[start], previous: Mask = 0
        while reach != previous {
            previous = reach
            for node in 0..<nodes where reach & (1 << node) != 0 { reach |= edges[node] }
        }
        return reach
    }
    /// Strip routes plus para-out sends, the edges that must stay acyclic: a send
    /// is an ordinary mixer edge, and the render order has no way to cut one.
    static func routingEdges(strips: [StripID: StripSettings], inserts: [InsertTarget: [InsertConfig]]) -> [Mask] {
        var edges = [Mask](repeating: 0, count: nodes)
        for strip in StripID.allCases {
            for bus in BusID.allCases where strips[strip]?.routing[bus] == true { edges[node(strip)] |= 1 << node(bus) }
        }
        for (target, slots) in inserts {
            for slot in slots where !slot.isFullyBypassed {
                for destination in slot.partRoutes ?? [] { if let destination { edges[SidechainRenderGraph.node(target)] |= 1 << node(destination) } }
            }
        }
        return edges
    }
    static func isAcyclic(_ edges: [Mask]) -> Bool {
        (0..<nodes).allSatisfy { reachable(from: $0, edges) & (1 << $0) == 0 }
    }
}

/// Only sidechain edges inside a cycle use history; ordinary mixer edges stay current.
/// `rebuild` works in place on preallocated arrays, so the render callback can
/// update the graph after a routing change without allocating.
struct SidechainRenderGraph {
    private(set) var routingEdges: [MixerTopology.Mask]
    private(set) var sidechainEdges: [MixerTopology.Mask]
    private(set) var order: [Int]
    private var feedbackEdges: [MixerTopology.Mask]
    private var reachable: [MixerTopology.Mask]
    private var forward: [MixerTopology.Mask]
    private var incoming: [MixerTopology.Mask]

    static func node(_ target: InsertTarget) -> Int {
        switch target { case .strip(let strip): return MixerTopology.node(strip); case .bus(let bus): return MixerTopology.node(bus) }
    }
    static func target(_ node: Int) -> InsertTarget {
        node < MixerTopology.strips ? .strip(StripID(rawValue: node)!) : .bus(BusID(rawValue: node - MixerTopology.strips)!)
    }
    init(routingEdges: [MixerTopology.Mask], sidechainEdges: [MixerTopology.Mask]) {
        let empty = [MixerTopology.Mask](repeating: 0, count: MixerTopology.nodes)
        self.routingEdges = empty; self.sidechainEdges = empty; feedbackEdges = empty
        reachable = empty; forward = empty; incoming = empty
        order = []; order.reserveCapacity(MixerTopology.nodes)
        rebuild(routing: routingEdges, sidechains: sidechainEdges)
    }
    func matches(routing: [MixerTopology.Mask], sidechains: [MixerTopology.Mask]) -> Bool { routing == routingEdges && sidechains == sidechainEdges }
    mutating func rebuild(routing: [MixerTopology.Mask], sidechains: [MixerTopology.Mask]) {
        let count = MixerTopology.nodes
        for i in 0..<count {
            routingEdges[i] = i < routing.count ? routing[i] : 0
            sidechainEdges[i] = i < sidechains.count ? sidechains[i] : 0
            reachable[i] = routingEdges[i] | sidechainEdges[i]
            feedbackEdges[i] = 0; forward[i] = routingEdges[i]; incoming[i] = 0
        }
        for intermediate in 0..<count {
            for source in 0..<count where reachable[source] & (1 << intermediate) != 0 {
                reachable[source] |= reachable[intermediate]
            }
        }
        for source in 0..<count {
            for destination in 0..<count where sidechainEdges[source] & (1 << destination) != 0 {
                if source == destination || reachable[destination] & (1 << source) != 0 {
                    feedbackEdges[source] |= 1 << destination
                } else { forward[source] |= 1 << destination }
            }
        }
        for source in 0..<count {
            for destination in 0..<count where forward[source] & (1 << destination) != 0 {
                incoming[destination] |= 1 << source
            }
        }
        var remaining: MixerTopology.Mask = (1 << count) - 1
        order.removeAll(keepingCapacity: true)
        while remaining != 0 {
            var next = -1
            for candidate in 0..<count where remaining & (1 << candidate) != 0 && incoming[candidate] & remaining == 0 { next = candidate; break }
            precondition(next >= 0, "Mixer graph must be acyclic after cutting feedback sidechains")
            order.append(next); remaining &= ~(1 << next)
        }
    }
    init(strips: [StripID: StripSettings], inserts: [InsertTarget: [InsertConfig]]) {
        var routing = [MixerTopology.Mask](repeating: 0, count: MixerTopology.nodes), sidechains = routing
        for strip in StripID.allCases {
            for bus in BusID.allCases where strips[strip]?.routing[bus] == true {
                routing[MixerTopology.node(strip)] |= 1 << MixerTopology.node(bus)
            }
        }
        for (target, slots) in inserts {
            for slot in slots where !slot.isFullyBypassed {
                if let bus = slot.sidechainBus { sidechains[MixerTopology.node(bus)] |= 1 << Self.node(target) }
            }
        }
        self.init(routingEdges: routing, sidechainEdges: sidechains)
    }
    func usesPreviousBlock(source: BusID, target: InsertTarget) -> Bool {
        feedbackEdges[MixerTopology.node(source)] & (1 << Self.node(target)) != 0
    }
}

/// Stores each processed input once, with independent reads for bus-specific PDC.
/// Sharing history avoids allocating a delay line for all mixer connections.
/// calloc-backed: pages are committed only for strips that actually write history.
final class StereoSampleHistory {
    private let capacity = StereoDelayLine.maximum + 4097
    private let samples: UnsafeMutablePointer<Float>
    private var position = 0
    private var valid = 0 // Frames of real history ending at position.
    init() {
        samples = calloc(capacity * 2, MemoryLayout<Float>.size)!.assumingMemoryBound(to: Float.self)
    }
    deinit { free(samples) }
    func reset() { position = 0; valid = 0 }
    /// Drops history without touching memory; later delayed reads return silence.
    func invalidate() { valid = 0 }
    func write(_ buffer: UnsafePointer<Float>, frames: Int) {
        let first = min(frames, capacity - position)
        (samples + position * 2).update(from: buffer, count: first * 2)
        if first < frames { samples.update(from: buffer + first * 2, count: (frames - first) * 2) }
        position = (position + frames) % capacity
        valid = min(capacity, valid + frames)
    }
    func read(into buffer: UnsafeMutablePointer<Float>, frames: Int, delay: Int) {
        let delay = min(StereoDelayLine.maximum, max(0, delay))
        // Frame age (from the newest written frame) must lie within valid history.
        let missing = min(frames, max(0, frames + delay - valid)), count = frames - missing
        buffer.update(repeating: 0, count: missing * 2)
        let read = (position + capacity - delay - count) % capacity, first = min(count, capacity - read)
        (buffer + missing * 2).update(from: samples + read * 2, count: first * 2)
        if first < count { (buffer + (missing + first) * 2).update(from: samples, count: (count - first) * 2) }
    }
}
