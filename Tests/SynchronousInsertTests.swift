// Inserts rendered inside the block they belong to (HostedInsert.synchronous), with real workers.
//   synchronous-inserts                          correctness, deadlines, mode changes
//   synchronous-inserts --benchmark [plugin...]  time in the callback, next to the usual transport
import Foundation
import Darwin
import VMNative

enum AudioConfigurationError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }

@main struct SynchronousInsertTests {
    static let root = FileManager.default.currentDirectoryPath + "/.build/plugin-host/"
    static let gain = root + "VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3"
    static let side = root + "VMTestSide_artefacts/Release/VST3/Audiomeeter Test Sidechain.vst3"
    static let stem = root + "VMTestStem_artefacts/Release/VST3/Audiomeeter Test Stem.vst3"
    static var base: mach_timebase_info_data_t = { var info = mach_timebase_info_data_t(); mach_timebase_info(&info); return info }()
    static func ticks(_ seconds: Double) -> UInt64 { UInt64(seconds * 1e9 * Double(base.denom) / Double(base.numer)) }
    static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9 }
    static func within(_ seconds: Double) -> UInt64 { mach_absolute_time() + ticks(seconds) }
    static func pass(_ text: String) { print(text); fflush(stdout) }

    static func load(_ path: String, block: UInt32, synchronous: Bool = true) throws -> HostedInsert {
        let slot = try HostedInsert(config: InsertConfig(path: path, name: "Test", position: .pre), rate: 48000, block: block, synchronous: synchronous)
        let limit = Date().addingTimeInterval(30)
        while !slot.isLoaded && slot.faultCode == 0 && Date() < limit { usleep(20_000); slot.refresh() }
        precondition(slot.isLoaded && slot.status.isEmpty, slot.status)
        return slot
    }
    static let audio = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    static let sidechain = UnsafeMutablePointer<Float>.allocate(capacity: 8192)

    static func main() throws {
        precondition(HostedInsert.synchronousAvailable, "needs macOS 14.4")
        if CommandLine.arguments.dropFirst().first == "--benchmark" { try benchmark(Array(CommandLine.arguments.dropFirst(2))); return }
        try sameBlock()
        try parts()
        try deadlines()
        try modeChange()
    }

    /// Only the plugin's own latency is left, whatever the size of the block.
    static func sameBlock() throws {
        let slot = try load(gain, block: 256), delayed = try load(side, block: 256)
        precondition(slot.latency == 0 && delayed.latency == 37, "\(slot.latency) \(delayed.latency)")
        var position = 0, late: UInt64 = 0
        var expected = [Float](repeating: 0, count: 37)
        for round in 0..<400 {
            let frames = [256, 1, 37, 128, 255, 64, 600, 13][round % 8]
            for i in 0..<frames { audio[i * 2] = Float((position + i) % 101) / 101; audio[i * 2 + 1] = -audio[i * 2] }
            for i in 0..<frames * 2 { sidechain[i] = audio[i] }
            let input = (0..<frames).map { audio[$0 * 2] }
            slot.process(audio, sidechain: nil, upstreamLatency: 0, frames: frames, deadline: within(1))
            for i in 0..<frames { precondition(audio[i * 2] == input[i] * 0.5 && audio[i * 2 + 1] == -input[i] * 0.5, "round \(round) frame \(i)") }
            for i in 0..<frames { audio[i * 2] = input[i]; audio[i * 2 + 1] = input[i] }
            delayed.process(audio, sidechain: sidechain, upstreamLatency: 0, frames: frames, deadline: within(1))
            expected += input.map { $0 * 0.75 }
            for i in 0..<frames { precondition(abs(audio[i * 2] - expected[i]) < 1e-6, "round \(round) frame \(i): \(audio[i * 2]) for \(expected[i])") }
            expected.removeFirst(frames); position += frames
            late += slot.lateBlocks + delayed.lateBlocks
        }
        precondition(late == 0)
        slot.refresh(); precondition(slot.config.savedLatency == 0); delayed.refresh(); precondition(delayed.config.savedLatency == 37)
        // Leaving soft bypass and a full bypass both continue without an old block.
        slot.setBypass(.latency); audio.update(repeating: 0.4, count: 512)
        slot.process(audio, sidechain: nil, upstreamLatency: 0, frames: 256, deadline: within(1)); precondition(audio[511] == 0.4)
        slot.setBypass(nil); slot.markIdle(); audio.update(repeating: 0, count: 512)
        slot.process(audio, sidechain: nil, upstreamLatency: 0, frames: 256, deadline: within(1)); precondition((0..<512).allSatisfy { audio[$0] == 0 })
        slot.shutdown(); delayed.shutdown()
        pass("Same block: exact output for blocks of 1 to 600 frames; only the plugin's 37 samples remain")
    }

    static func parts() throws {
        let slot = try load(stem, block: 128)
        for frames in [128, 40, 128, 300] {
            for i in 0..<frames * 2 { audio[i] = Float(i + 1) / 1000 }
            slot.process(audio, sidechain: nil, upstreamLatency: 0, frames: frames, wantParts: true, deadline: within(1))
            let low = slot.partPointer(0, frames: frames)!, high = slot.partPointer(1, frames: frames)!
            for i in 0..<frames * 2 {
                let input = Float(i + 1) / 1000
                precondition(audio[i] == input && low[i] == input * 0.25 && high[i] == input * 0.5, "frames \(frames) sample \(i)")
            }
        }
        slot.shutdown()
        pass("Para-out parts arrive in the same block, also for short and split blocks")
    }

    /// A worker that hangs costs its share of the block and nothing else.
    static func deadlines() throws {
        let hung = try load(side, block: 128), healthy = try load(gain, block: 128)
        hung.armLatenessGrace(seconds: 0.2)
        kill(hung.workerProcessID!, SIGSTOP)
        var longest = 0.0, waits = 0, dry = [Float](repeating: 0, count: 37)
        for block in 0..<600 {
            for i in 0..<128 { audio[i * 2] = Float((block * 128 + i) % 97) / 97; audio[i * 2 + 1] = audio[i * 2] }
            dry += (0..<128).map { audio[$0 * 2] }
            let begin = mach_absolute_time(), deadline = begin + ticks(0.0016)
            hung.process(audio, sidechain: nil, upstreamLatency: 0, frames: 128, deadline: deadline)
            let waited = seconds(mach_absolute_time() - begin)
            longest = max(longest, waited); if waited > 0.0005 { waits += 1 }
            for i in 0..<128 { precondition(audio[i * 2] == dry[i], "dry, delayed by the plugin's latency: block \(block) frame \(i)") }
            dry.removeFirst(128)
            audio.update(repeating: 0.5, count: 256)
            healthy.process(audio, sidechain: nil, upstreamLatency: 0, frames: 128, deadline: max(deadline, within(waited > 0.0005 ? 0 : 0.5)))
            precondition(audio[0] == 0.25 || waited > 0.0005, "the healthy plugin has its time")
            usleep(1000)
        }
        precondition(hung.faultCode == 3, "the hung worker is quarantined, code \(hung.faultCode)")
        // Once its packets are used up there is nothing left to wait for.
        precondition(waits <= Int(VMW_PACKETS) + 1, "waited for a hung worker in \(waits) blocks")
        precondition(healthy.faultCode == 0 && !healthy.isStarving, "the plugin behind it is not blamed")
        // Others used the time up, for good: reported, but the worker is not at fault.
        kill(healthy.workerProcessID!, SIGSTOP); usleep(20_000)
        for _ in 0..<200 { audio.update(repeating: 0.5, count: 256); healthy.process(audio, sidechain: nil, upstreamLatency: 0, frames: 128, deadline: 1); precondition(audio[0] == 0.5); usleep(1000) }
        precondition(healthy.isStarving && healthy.faultCode == 0)
        kill(healthy.workerProcessID!, SIGCONT); usleep(50_000)
        audio.update(repeating: 0.5, count: 256); healthy.process(audio, sidechain: nil, upstreamLatency: 0, frames: 128, deadline: within(1))
        precondition(audio[0] == 0.25 && !healthy.isStarving)
        precondition(longest < 0.004, "waited \(longest * 1000) ms for a deadline of 1.6 ms")
        healthy.shutdown(); hung.shutdown()
        pass(String(format: "A hung worker: delayed dry signal, longest wait %.2f ms for a deadline of 1.60 ms, in %d blocks, quarantined; the next plugin is not blamed", longest * 1000, waits))

        // One slow answer: the block passes dry, the plugin still gets it, and the next is wet again.
        let slow = try load(side, block: 128); let pid = slow.workerProcessID!
        func run(_ value: Float, _ limit: Double) { audio.update(repeating: value, count: 256); slow.process(audio, sidechain: nil, upstreamLatency: 0, frames: 128, deadline: within(limit)) }
        run(1, 1); run(1, 1); precondition(audio[0] == 0.5)
        kill(pid, SIGSTOP); usleep(20_000); run(1, 0.001); precondition(audio[0] == 1 && slow.lateBlocks == 1); kill(pid, SIGCONT)
        run(0, 1); precondition(audio[0] == 0.5 && audio[36 * 2] == 0.5 && audio[37 * 2] == 0 && slow.faultCode == 0, "the missed block is part of the plugin's history")
        slow.shutdown()
        pass("A single late answer costs one dry block and no history")
    }

    static func modeChange() throws {
        let slot = try load(side, block: 128, synchronous: false); let pid = slot.workerProcessID!
        func impulse() -> Int {
            for block in 0..<8 {
                audio.update(repeating: 0, count: 256); if block == 0 { audio[0] = 1 }
                slot.process(audio, sidechain: nil, upstreamLatency: 0, frames: 128, deadline: within(1))
                if let hit = (0..<128).first(where: { audio[$0 * 2] == 0.5 }) { return block * 128 + hit }
                usleep(5000)
            }
            return -1
        }
        for round in 0..<6 {
            slot.setSynchronous(round % 2 == 1); slot.requestPluginReset()
            let expected = round % 2 == 1 ? 37 : 165, measured = impulse()
            precondition(slot.latency == expected && measured == expected, "round \(round): latency \(slot.latency), impulse after \(measured)")
        }
        precondition(slot.workerProcessID == pid && slot.lateBlocks == 0 && slot.faultCode == 0)
        slot.shutdown()
        pass("Changing the mode keeps the worker; impulse after 165 samples before, 37 in the same block")
    }

    // MARK: Benchmark

    static func makeRealtime(period: Double) {
        var policy = thread_time_constraint_policy_data_t(period: UInt32(ticks(period)), computation: UInt32(ticks(min(0.5 * period, 0.003))), constraint: UInt32(ticks(0.9 * period)), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &policy) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count) } }
    }
    static func benchmark(_ paths: [String]) throws {
        for path in paths.isEmpty ? [gain] : paths {
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            for block in [UInt32(32), 64, 128] {
                for synchronous in [false, true] {
                    let slots = try (0..<4).map { _ in try load(path, block: block, synchronous: synchronous) }
                    let period = Double(block) / 48000
                    for count in paths.isEmpty ? [1, 2, 4] : [1, 4] {
                        for slot in slots { slot.armLatenessGrace(seconds: 3); slot.reset() }
                        var times = [Double](), renders = 0.0; times.reserveCapacity(60000)
                        let thread = Thread {
                            makeRealtime(period: period)
                            var next = mach_absolute_time(), seed: UInt32 = 1
                            let total = Int(2.5 / period), warm = Int(0.5 / period)
                            var late0: UInt64 = 0
                            for cycle in 0..<total {
                                if cycle == warm { late0 = slots[0..<count].reduce(0) { $0 + $1.lateBlocks } }
                                for i in 0..<Int(block) * 2 { seed = seed &* 1664525 &+ 1013904223; audio[i] = 0.02 * (Float(seed >> 8) / Float(1 << 24) * 2 - 1) }
                                let begin = mach_absolute_time()
                                for slot in slots[0..<count] { slot.process(audio, sidechain: nil, upstreamLatency: 0, frames: Int(block), deadline: begin + ticks(period * 0.6)) }
                                if cycle >= warm { times.append(seconds(mach_absolute_time() - begin) * 1e6); renders += slots[0..<count].reduce(0) { $0 + $1.renderMicros } }
                                next += ticks(period); if next > mach_absolute_time() { mach_wait_until(next) } else { next = mach_absolute_time() }
                            }
                            late = slots[0..<count].reduce(0) { $0 + $1.lateBlocks } - late0
                            done.signal()
                        }
                        thread.start(); done.wait()
                        times.sort()
                        let latency = slots[0..<count].reduce(0) { $0 + $1.latency }
                        pass(String(format: "%@ x%d @%d (%.0f us) %@: delay %.2f ms, callback median %.0f us, 99.9%% %.0f, max %.0f, plugin %.0f us, late %llu of %d", name, count, block, period * 1e6,
                                    synchronous ? "same block" : "next block", Double(latency) / 48, times[times.count / 2], times[times.count * 999 / 1000], times.last!, renders / Double(times.count), late, times.count * count))
                    }
                    for slot in slots { slot.shutdown() }
                }
            }
        }
    }
    static var late: UInt64 = 0
    static let done = DispatchSemaphore(value: 0)
}
