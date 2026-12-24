// Run: ./Tests/run_audio_tests.sh
import Foundation

@main
struct PlaybackBufferTests {
    static func main() {
        let rate = 48000.0, block = 128, period = Double(block) / rate
        let ring = StereoRingBuffer(capacityFrames: 4096)
        ring.configurePlayback(PlaybackReserve(rate: rate, reserve: 64, maximum: 256))
        let source = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
        let output = UnsafeMutablePointer<Float>.allocate(capacity: block * 2)
        defer { source.deallocate(); output.deallocate() }
        source.initialize(repeating: 0.25, count: 4096 * 2)
        output.initialize(repeating: 1, count: block * 2)

        // Waits for one block of each side plus the reserve, without consuming anything.
        ring.write(from: source, frameCount: block, at: 0)
        precondition(ring.readForPlayback(into: output, frameCount: block, at: 0.0001) == 0 && output[0] == 0)
        precondition(ring.availableRead() == block)
        ring.write(from: source, frameCount: block, at: period)
        precondition(ring.readForPlayback(into: output, frameCount: block, at: period + 0.0001) == 0, "started without the reserve")
        ring.write(from: source, frameCount: block, at: period * 2)
        precondition(ring.readForPlayback(into: output, frameCount: block, at: period * 2 + 0.0001) == block && output[0] == 0.25)
        precondition(abs(ring.playbackError(at: period * 2 + 0.0001)) < 2, "the start leaves the wanted level, not a surplus: \(ring.playbackError(at: period * 2 + 0.0001))")

        // The level does not depend on where in the block it is read.
        var time = period * 2
        for _ in 0..<1000 {
            for step in 1...7 { let error = ring.playbackError(at: time + period * Double(step) / 8); precondition(abs(error) < 6, "level moves by \(error) within a block") }
            time += period
            ring.write(from: source, frameCount: block, at: time)
            precondition(ring.readForPlayback(into: output, frameCount: block, at: time + 0.0001) == block)
        }

        // A block that is late by less than the reserve is covered.
        precondition(ring.underruns == 0)
        // An interruption is one underrun: silence, nothing partial consumed, a larger reserve.
        while ring.readForPlayback(into: output, frameCount: block, at: time + period) == block { time += period }
        let left = ring.availableRead()
        precondition(ring.underruns == 1 && left < block && output[0] == 0)
        precondition(ring.reserveFrames > 64 && ring.reserveWasRaised)
        for _ in 0..<20 { _ = ring.readForPlayback(into: output, frameCount: block, at: time) }
        precondition(ring.underruns == 1 && ring.availableRead() == left, "waiting is not another underrun")
        // It never exceeds its maximum.
        for _ in 0..<20 {
            for _ in 0..<8 { ring.write(from: source, frameCount: block, at: time) }
            while ring.readForPlayback(into: output, frameCount: block, at: time) == block { }
        }
        precondition(ring.reserveFrames == 256)

        // After a reset the configured reserve applies again.
        ring.reset()
        precondition(ring.reserveFrames == 64 && !ring.reserveWasRaised)
        ring.write(from: source, frameCount: block, at: 0)
        precondition(ring.readForPlayback(into: output, frameCount: block, at: 0) == 0)
        // A consumer that comes late finds a full ring and starts at the wanted level all the same.
        for _ in 0..<20 { ring.write(from: source, frameCount: block, at: 1) }
        precondition(ring.readForPlayback(into: output, frameCount: block, at: 1) == block)
        precondition(abs(ring.playbackError(at: 1)) < 2, "surplus kept: \(ring.playbackError(at: 1))")

        // Ordinary reads (recorder) retain their immediate behavior.
        ring.reset()
        ring.write(from: source, frameCount: block)
        precondition(ring.read(into: output, frameCount: block) == block)

        // The largest supported blocks still fit, reserve included.
        for lowLatency in [false, true] {
            let reserve = PlaybackReserve.between(4096, 4096, rate: rate, lowLatency: lowLatency)
            precondition(4096 * 2 + reserve.maximum < 16384 && reserve.reserve >= 1024)
        }
        print("Playback buffer tests passed")
    }
}
