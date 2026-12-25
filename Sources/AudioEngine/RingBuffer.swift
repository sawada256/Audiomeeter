import Foundation
import Darwin
import VMNative
import Accelerate

/// Digital silence. Virtual devices deliver exact zeros while no app plays, so this is the
/// normal state of most channels, and what a stage at rest makes of it is known beforehand.
@inline(__always) func isDigitalSilence(_ samples: UnsafePointer<Float>, count: Int) -> Bool {
    var peak: Float = 0
    vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
    return peak == 0
}

/// Host clock in seconds, readable from an IO callback.
public enum HostClock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) * 1e-9
    }()
    /// Resolves the lazy constant outside the callbacks.
    static func prepare() { _ = secondsPerTick }
    @inline(__always) public static var now: Double { Double(mach_absolute_time()) * secondsPerTick }
}

/// How much audio a ring between two independent device clocks holds back.
///
/// The least a ring needs is one producer block, because the consumer may ask just before
/// the next block arrives. `reserve` comes on top of it and is what absorbs late callbacks.
/// An underrun raises it, up to `maximum`, so a link that starts too tight for the
/// machine settles at the shortest delay that works instead of clicking for ever.
public struct PlaybackReserve: Equatable {
    /// Frames per second on the ring's side.
    public var rate: Double
    public var reserve: Double
    public var maximum: Double

    /// `blocks`: the frames per callback of both sides, in ring frames.
    public static func between(_ first: Double, _ second: Double, rate: Double, lowLatency: Bool, capacity: Int = 16384) -> PlaybackReserve {
        let block = max(first, second)
        // The ring peaks at one block of each side plus the reserve; keep a tenth free.
        let room = max(0, Double(capacity) * 0.9 - first - second)
        let wanted = lowLatency ? max(rate * 0.001, block * 0.25) : max(rate * 0.004, block * 2)
        return PlaybackReserve(rate: rate, reserve: min(room, wanted), maximum: min(room, max(rate * 0.01, block * 4)))
    }
}

/// High-performance Lock-Free SPSC (Single Producer Single Consumer) Stereo Audio Ring Buffer
public final class StereoRingBuffer {
    private let capacityFrames: Int
    private let mask: Int
    private let channels: Int = 2

    private let buffer: UnsafeMutablePointer<Float>
    private let readCounter = vm_counter_create()!
    private var readIndex: UInt64 {
        get { vm_counter_load(readCounter) }
        set { vm_counter_store(readCounter, newValue) }
    }
    private let writeCounter = vm_counter_create()!
    private var writeIndex: UInt64 {
        get { vm_counter_load(writeCounter) }
        set { vm_counter_store(writeCounter, newValue) }
    }
    // Accessed only by the consumer; reset requires stopped IO.
    private var playbackPrimed = false
    // Set while IO is stopped, read by both sides.
    private var playback = PlaybackReserve(rate: 48000, reserve: 96, maximum: 96)
    /// Time and size of the last operation of each side. A reader can catch a new index with
    /// an old stamp; that is one block off for one reading, which the clock control filters.
    private let writeStamp = vm_counter_create()!, writeSize = vm_counter_create()!
    private let readStamp = vm_counter_create()!, readSize = vm_counter_create()!
    private let reserveBits = vm_counter_create()! // Double, written by the consumer.
    /// Frames currently held back on top of one producer block.
    public var reserveFrames: Double { Double(bitPattern: vm_counter_load(reserveBits)) }
    /// True once underruns have raised the reserve above its configured value.
    public var reserveWasRaised: Bool { reserveFrames > playback.reserve + 0.5 }
    // Diagnostics: each counter has a single writer (producer or consumer side).
    private let underrunCounter = vm_counter_create()!
    private let overflowCounter = vm_counter_create()!
    /// Times a primed playback read found too few frames (consumer starved).
    public var underruns: UInt64 { vm_counter_load(underrunCounter) }
    /// Writes that dropped frames because the ring was full (producer too fast).
    public var overflows: UInt64 { vm_counter_load(overflowCounter) }

    public init(capacityFrames: Int = 16384) {
        // Ensure capacity is a power of 2 for fast bitwise masking
        var cap = 1
        while cap < capacityFrames {
            cap <<= 1
        }
        self.capacityFrames = cap
        self.mask = cap - 1
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: cap * 2)
        self.buffer.initialize(repeating: 0.0, count: cap * 2)
        HostClock.prepare()
        vm_counter_store(reserveBits, playback.reserve.bitPattern)
    }

    deinit {
        buffer.deallocate()
        for counter in [writeStamp, writeSize, readStamp, readSize, reserveBits] { vm_counter_destroy(counter) }
        vm_counter_destroy(readCounter)
        vm_counter_destroy(writeCounter)
        vm_counter_destroy(underrunCounter)
        vm_counter_destroy(overflowCounter)
    }

    public func reset() {
        playbackPrimed = false
        readIndex = writeIndex
        for counter in [writeStamp, writeSize, readStamp, readSize] { vm_counter_store(counter, 0) }
        vm_counter_store(reserveBits, playback.reserve.bitPattern)
        buffer.initialize(repeating: 0.0, count: capacityFrames * 2)
    }

    /// Requires stopped IO on both sides.
    public func configurePlayback(_ value: PlaybackReserve) { playback = value; reset() }

    /// Frames another side has moved since its last operation, had it moved them evenly.
    @inline(__always)
    private func progress(_ stamp: UnsafeMutableRawPointer, _ size: UnsafeMutableRawPointer, _ now: Double) -> Double {
        let elapsed = (now - Double(bitPattern: vm_counter_load(stamp))) * playback.rate
        return max(0, min(Double(vm_counter_load(size)), elapsed))
    }

    /// Fill level relative to the wanted one, in frames, as if both sides moved their
    /// frames evenly instead of a block at a time. The plain fill level jumps by a whole
    /// block whenever the two callbacks slide past each other; a clock control fed with
    /// it answers every slide with an audible pitch bend.
    ///
    /// 0 while one side stands still (devices start one after the other; a device can stall):
    /// the ring then fills or empties because of that, not because the clocks differ,
    /// and a clock control that learned it would be off pitch for the next half minute.
    public func playbackError(at now: Double = HostClock.now) -> Double {
        guard isMoving(writeStamp, writeSize, now), isMoving(readStamp, readSize, now) else { return 0 }
        return level(now) - Double(vm_counter_load(writeSize)) - reserveFrames
    }
    @inline(__always)
    private func isMoving(_ stamp: UnsafeMutableRawPointer, _ size: UnsafeMutableRawPointer, _ now: Double) -> Bool {
        let last = vm_counter_load(stamp) // 0: nothing moved since the reset.
        return last != 0 && now - Double(bitPattern: last) < max(0.05, 2.5 * Double(vm_counter_load(size)) / playback.rate)
    }
    @inline(__always)
    private func level(_ now: Double) -> Double {
        Double(availableRead()) + progress(writeStamp, writeSize, now) - progress(readStamp, readSize, now)
    }

    /// Producer-side position, for marking where a new stream segment begins.
    public var writePosition: UInt64 { writeIndex }
    /// Consumer only: drop everything written before `position` (a producer-published index).
    public func skip(to position: UInt64) {
        let write = writeIndex
        readIndex = min(max(position, readIndex), write)
    }

    @inline(__always)
    public func availableRead() -> Int {
        let w = writeIndex
        let r = readIndex
        if w >= r {
            return Int(w - r)
        } else {
            return 0
        }
    }

    @inline(__always)
    public func availableWrite() -> Int {
        return capacityFrames - availableRead()
    }

    @inline(__always)
    public func fillRatio() -> Float {
        return Float(availableRead()) / Float(capacityFrames)
    }

    /// Write stereo interleaved frames into the ring buffer
    @discardableResult
    public func write(from source: UnsafePointer<Float>, frameCount: Int, at now: Double) -> Int {
        let written = write(from: source, frameCount: frameCount)
        vm_counter_store(writeSize, UInt64(max(0, frameCount))); vm_counter_store(writeStamp, now.bitPattern)
        return written
    }

    /// Write stereo interleaved frames into the ring buffer
    @discardableResult
    public func write(from source: UnsafePointer<Float>, frameCount: Int) -> Int {
        let avail = availableWrite()
        let toWrite = min(frameCount, avail)
        if toWrite < frameCount { vm_counter_store(overflowCounter, vm_counter_load(overflowCounter) + 1) }
        if toWrite <= 0 { return 0 }

        let currentWrite = Int(writeIndex & UInt64(mask))
        let firstPart = min(toWrite, capacityFrames - currentWrite)
        let secondPart = toWrite - firstPart

        // Copy first chunk
        memcpy(buffer.advanced(by: currentWrite * 2), source, firstPart * 2 * MemoryLayout<Float>.size)

        // Wrap-around copy if needed
        if secondPart > 0 {
            memcpy(buffer, source.advanced(by: firstPart * 2), secondPart * 2 * MemoryLayout<Float>.size)
        }

        writeIndex &+= UInt64(toWrite)
        return toWrite
    }

    /// Read for a consumer with its own clock. Playback starts once one producer block and the
    /// reserve are buffered, and drops what is there beyond that, so the delay is the
    /// same after every start. Waiting must not consume a partial block, otherwise the
    /// reserve can never accumulate. The producer must use `write(from:frameCount:at:)`.
    /// Recording uses read() directly and does not incur this playback delay.
    @discardableResult
    public func readForPlayback(into destination: UnsafeMutablePointer<Float>, frameCount: Int, at now: Double = HostClock.now) -> Int {
        guard frameCount > 0 else { return 0 }
        let available = availableRead(), block = Double(vm_counter_load(writeSize))
        // Level just before this read: the previous block has been played out.
        let error = Double(available) + progress(writeStamp, writeSize, now) - Double(frameCount) - block - reserveFrames
        let starving = available < frameCount
        if playbackPrimed && starving {
            vm_counter_store(underrunCounter, vm_counter_load(underrunCounter) + 1)
            playbackPrimed = false
            let raised = min(playback.maximum, reserveFrames * 1.5 + playback.rate * 0.0005)
            if raised > reserveFrames { vm_counter_store(reserveBits, raised.bitPattern) }
        } else if !playbackPrimed && !starving && block > 0 && error >= 0 {
            playbackPrimed = true
            skip(frames: min(Int(error), available - frameCount))
        } else if playbackPrimed && error > 2 * max(block, Double(frameCount)) + reserveFrames {
            // The consumer stood still for a while. There has been a gap already; do not
            // turn it into a permanent delay that the clock control needs a minute to drain.
            skip(frames: min(Int(error), available - frameCount))
        }
        guard playbackPrimed else {
            memset(destination, 0, frameCount * 2 * MemoryLayout<Float>.size)
            return 0
        }
        vm_counter_store(readSize, UInt64(frameCount)); vm_counter_store(readStamp, now.bitPattern)
        return read(into: destination, frameCount: frameCount)
    }
    @inline(__always)
    private func skip(frames: Int) { if frames > 0 { readIndex &+= UInt64(frames) } }

    /// Read stereo interleaved frames from the ring buffer. If fewer frames available, pad with silence.
    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        let avail = availableRead()
        let toRead = min(frameCount, avail)

        if toRead > 0 {
            let currentRead = Int(readIndex & UInt64(mask))
            let firstPart = min(toRead, capacityFrames - currentRead)
            let secondPart = toRead - firstPart

            memcpy(destination, buffer.advanced(by: currentRead * 2), firstPart * 2 * MemoryLayout<Float>.size)

            if secondPart > 0 {
                memcpy(destination.advanced(by: firstPart * 2), buffer, secondPart * 2 * MemoryLayout<Float>.size)
            }

            readIndex &+= UInt64(toRead)
        }

        // If buffer was short, pad remainder with silence
        if toRead < frameCount {
            let missing = frameCount - toRead
            memset(destination.advanced(by: toRead * 2), 0, missing * 2 * MemoryLayout<Float>.size)
        }

        return toRead
    }
}
