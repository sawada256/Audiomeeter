import Foundation
import Accelerate
import VMNative

/// Hands bus audio from the render callback to the analysis queue (see BusAnalyzer).
///
/// Cost contract: while a bus is not enabled, `write` is one atomic load and a return.
/// While it is, `write` is wait-free: a bounded copy into a ring, no locks, no allocation.
/// Rings are allocated when a bus is first enabled and live until the tap itself goes away,
/// so the audio thread can never hold a dangling one. Release the tap only after IO stopped.
///
/// Each enable / sample-rate change asks the producer for a new "segment". The producer
/// marks where it begins before writing into it, and the consumer reads nothing until that
/// mark appeared. That is what guarantees that audio from before the bus was enabled, or
/// recorded at another rate, is never analysed.
final class BusAnalysisTap: @unchecked Sendable {
    /// BusID raw values must stay below this.
    static let slotCount = 16

    private struct Slot {
        let ring: Unmanaged<StereoRingBuffer>
        let requested = vm_counter_create()!    // Written by the control side: epoch << 32 | rate.
        let segment = vm_counter_create()!      // Written by the producer: the request it adopted ...
        let segmentStart = vm_counter_create()! // ... and the ring position where that began.
        let dropped = vm_counter_create()!      // Written by the producer, in frames.
        var acknowledged: UInt64 = 0 // Producer only.
        var consumed: UInt64 = 0     // Consumer only.
    }

    struct Chunk {
        var frames = 0
        var sampleRate = 0.0
        /// These are the first frames of a new segment: filter and window state must restart.
        var startsSegment = false
    }

    /// Frames each ring holds: 2.7 s at 48 kHz, 0.68 s at 192 kHz.
    let capacityFrames: Int
    private let mask = vm_counter_create()!
    // Entries are written once, before the enable bit that makes the audio thread look at them.
    private let slots: UnsafeMutablePointer<UnsafeMutablePointer<Slot>?>
    private let lock = NSLock() // Control side only, never taken by write/read.
    private var epoch: UInt64 = 0
    private var rate: UInt64 = 48000

    init(capacityFrames: Int = 1 << 17) {
        var capacity = 1
        while capacity < max(1024, capacityFrames) { capacity <<= 1 }
        self.capacityFrames = capacity
        slots = .allocate(capacity: Self.slotCount)
        slots.initialize(repeating: nil, count: Self.slotCount)
    }

    deinit {
        for index in 0..<Self.slotCount {
            guard let slot = slots[index] else { continue }
            slot.pointee.ring.release()
            vm_counter_destroy(slot.pointee.requested)
            vm_counter_destroy(slot.pointee.segment)
            vm_counter_destroy(slot.pointee.segmentStart)
            vm_counter_destroy(slot.pointee.dropped)
            slot.deinitialize(count: 1)
            slot.deallocate()
        }
        slots.deallocate()
        vm_counter_destroy(mask)
    }

    // MARK: Audio thread

    /// One atomic load for the whole tap. `write` performs the same check itself, so testing
    /// this first only pays off when it saves the caller preparing the buffer.
    @inline(__always) var isActive: Bool { vm_counter_load(mask) != 0 }

    /// Audio thread, one producer per bus at a time.
    @inline(__always)
    func write(bus: BusID, _ interleaved: UnsafePointer<Float>, frames: Int) {
        guard vm_counter_load(mask) & (UInt64(1) << UInt64(bus.rawValue)) != 0 else { return }
        capture(bus.rawValue, interleaved, frames)
    }

    @inline(never)
    private func capture(_ index: Int, _ interleaved: UnsafePointer<Float>, _ frames: Int) {
        guard frames > 0, let slot = slots[index] else { return }
        let written = slot.pointee.ring._withUnsafeGuaranteedRef { ring -> Int in
            let request = vm_counter_load(slot.pointee.requested)
            if request != slot.pointee.acknowledged {
                vm_counter_store(slot.pointee.segmentStart, ring.writePosition)
                vm_counter_store(slot.pointee.segment, request)
                slot.pointee.acknowledged = request
            }
            return ring.write(from: interleaved, frameCount: frames)
        }
        if written < frames {
            vm_counter_store(slot.pointee.dropped, vm_counter_load(slot.pointee.dropped) + UInt64(frames - written))
        }
    }

    // MARK: Control side (any thread except the audio thread)

    func setEnabled(_ enabled: Bool, bus: BusID) {
        let index = bus.rawValue
        guard index >= 0 && index < Self.slotCount else { return }
        lock.lock(); defer { lock.unlock() }
        let bit = UInt64(1) << UInt64(index), current = vm_counter_load(mask)
        guard (current & bit != 0) != enabled else { return }
        guard enabled else { vm_counter_store(mask, current & ~bit); return }
        if slots[index] == nil {
            let slot = UnsafeMutablePointer<Slot>.allocate(capacity: 1)
            slot.initialize(to: Slot(ring: .passRetained(StereoRingBuffer(capacityFrames: capacityFrames))))
            slots[index] = slot
        }
        vm_counter_store(slots[index]!.pointee.requested, nextRequestLocked())
        vm_counter_store(mask, current | bit)
    }

    func isEnabled(_ bus: BusID) -> Bool { vm_counter_load(mask) & (UInt64(1) << UInt64(bus.rawValue)) != 0 }

    /// Call when the engine clock changes. Implausible rates are ignored.
    func setSampleRate(_ newRate: Double) {
        guard newRate.isFinite, newRate >= 8000, newRate <= 1_536_000 else { return }
        lock.lock(); defer { lock.unlock() }
        let value = UInt64(newRate.rounded())
        guard value != rate else { return }
        rate = value
        requestSegmentsLocked()
    }

    /// Call after a gap in the audio (engine rebuild, device change) to restart filters and windows.
    func markDiscontinuity() {
        lock.lock(); defer { lock.unlock() }
        requestSegmentsLocked()
    }

    var sampleRate: Double { lock.lock(); defer { lock.unlock() }; return Double(rate) }

    private func nextRequestLocked() -> UInt64 { epoch += 1; return epoch << 32 | rate }
    private func requestSegmentsLocked() {
        let request = nextRequestLocked()
        for index in 0..<Self.slotCount { if let slot = slots[index] { vm_counter_store(slot.pointee.requested, request) } }
    }

    // MARK: Consumer (one thread per bus, after the bus was enabled)

    func read(bus: BusID, into destination: UnsafeMutablePointer<Float>, maxFrames: Int) -> Chunk {
        guard let slot = slots[bus.rawValue] else { return Chunk() }
        return slot.pointee.ring._withUnsafeGuaranteedRef { ring in
            var chunk = Chunk()
            while true {
                // The position is read before the segment: everything up to it belongs to
                // that segment or to an older one, never to a newer one.
                let available = ring.availableRead()
                let segment = vm_counter_load(slot.pointee.segment)
                guard segment != 0, segment == vm_counter_load(slot.pointee.requested) else { return chunk }
                chunk.sampleRate = Double(segment & 0xffff_ffff)
                if segment != slot.pointee.consumed {
                    slot.pointee.consumed = segment
                    ring.skip(to: vm_counter_load(slot.pointee.segmentStart))
                    chunk.startsSegment = true
                    continue
                }
                let count = min(available, maxFrames)
                if count > 0 { chunk.frames = ring.read(into: destination, frameCount: count) }
                return chunk
            }
        }
    }

    /// Frames lost because the consumer fell more than a whole ring behind.
    func droppedFrames(_ bus: BusID) -> UInt64 { slots[bus.rawValue].map { vm_counter_load($0.pointee.dropped) } ?? 0 }
    /// Frames ever written for this bus (0 when it was never enabled).
    func framesWritten(_ bus: BusID) -> UInt64 { slots[bus.rawValue].map { $0.pointee.ring.takeUnretainedValue().writePosition } ?? 0 }
}

/// One drained block, cleaned and split into channels. Every analysis module reads from
/// here, so a NaN or Inf from a broken plugin is removed once and can never reach a
/// recursive filter. Finite values are limited to +60 dBFS, which keeps squares finite.
final class AnalysisBlock {
    let capacity: Int
    let interleaved: UnsafeMutablePointer<Float>
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    private(set) var frames = 0

    init(capacity: Int = 2048) {
        self.capacity = capacity
        interleaved = .allocate(capacity: capacity * 2); interleaved.initialize(repeating: 0, count: capacity * 2)
        left = .allocate(capacity: capacity); left.initialize(repeating: 0, count: capacity)
        right = .allocate(capacity: capacity); right.initialize(repeating: 0, count: capacity)
    }
    deinit { interleaved.deallocate(); left.deallocate(); right.deallocate() }

    /// Call after filling `interleaved`.
    func prepare(frames count: Int) {
        frames = min(max(0, count), capacity)
        guard frames > 0 else { return }
        var sum: Float = 0
        vDSP_svemg(interleaved, 1, &sum, vDSP_Length(frames * 2))
        if !(sum < 1000) { // Also true for NaN. Rare: individual samples decide.
            for i in 0..<frames * 2 {
                let value = interleaved[i]
                interleaved[i] = value.isFinite ? min(1000, max(-1000, value)) : 0
            }
        }
        interleaved.withMemoryRebound(to: DSPComplex.self, capacity: frames) {
            var split = DSPSplitComplex(realp: left, imagp: right)
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(frames))
        }
    }
    func fillSilence(frames count: Int) {
        frames = min(max(0, count), capacity)
        interleaved.update(repeating: 0, count: frames * 2)
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
    }
}
