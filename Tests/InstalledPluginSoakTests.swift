import Foundation
import Darwin
import VMNative

// Opt-in soak of real VST3 plugins through the production path (HostedInsert -> worker).
// Usage: installed-plugin-soak <plugin.vst3> [...]   (run from the repository root)
// Feeds a low-level signal (about -40 dBFS) in real time at two block sizes and reports
// load time, latency, lateness, render time, worker threads and CPU (signal vs silence),
// reset/soft-bypass behaviour, snapshot size and unload time. Exits non-zero on a fault.
enum AudioConfigurationError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }

func taskInfo(_ pid: Int32) -> proc_taskinfo? {
    var info = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? info : nil
}
func cpuSeconds(_ info: proc_taskinfo) -> Double {
    var base = mach_timebase_info_data_t(); mach_timebase_info(&base)
    return Double(info.pti_total_user + info.pti_total_system) * Double(base.numer) / Double(base.denom) / 1e9
}

/// Schedules the calling thread like a CoreAudio IO thread, so lateness measured here is
/// the worker's and not this test thread being descheduled on a busy machine.
func makeRealtime(period seconds: Double) {
    var base = mach_timebase_info_data_t(); mach_timebase_info(&base)
    let ticks = Double(base.denom) / Double(base.numer) * 1e9
    var policy = thread_time_constraint_policy_data_t(period: UInt32(seconds * ticks), computation: UInt32(min(0.5 * seconds, 0.003) * ticks),
                                                      constraint: UInt32(0.9 * seconds * ticks), preemptible: 1)
    let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &policy) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count) }
    }
}

@main struct InstalledPluginSoak {
    static func main() throws {
        var failed = false
        for path in CommandLine.arguments.dropFirst() {
            for block in [UInt32(128), UInt32(512)] {
                if !soak(path: path, block: block) { failed = true }
            }
        }
        exit(failed ? 1 : 0)
    }

    static func soak(path: String, block: UInt32) -> Bool {
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        func log(_ text: String) { print("[\(name) @\(block)] \(text)"); fflush(stdout) }
        // The insert lives only inside session(): its deinit (dispose) is the unload.
        guard let (pid, fault, nonFinite) = session(path: path, name: name, block: block, log: log) else { return false }
        return finish(pid: pid, fault: fault, nonFinite: nonFinite, unloadBegin: Date(), log: log)
    }

    static func session(path: String, name: String, block: UInt32, log: (String) -> Void) -> (Int32, Int, Int)? {
        let rate = 48000.0
        let frames = Int(block)
        let begin = Date()
        guard let insert = try? HostedInsert(config: InsertConfig(path: path, name: name, position: .pre), rate: rate, block: block) else {
            log("FAIL: could not launch"); return nil
        }
        while insert.status == L10n.text("読込中…") && Date().timeIntervalSince(begin) < 20 { usleep(20000); insert.refresh() }
        let loadSeconds = Date().timeIntervalSince(begin)
        guard insert.status.isEmpty, let pid = insert.workerProcessID else { log("FAIL: load status '\(insert.status)' after \(loadSeconds) s"); return nil }
        log(String(format: "loaded in %.2f s (app timeout 15 s); latency %d (cap %d), parts %d, side ch %d, bypass param %@",
                   loadSeconds, insert.latency - frames, Int(VMW_MAX_LATENCY), insert.partCount, insert.sidechainChannels, insert.hasBypassParameter ? "yes" : "no"))

        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 8192); defer { buffer.deallocate() }
        let side = UnsafeMutablePointer<Float>.allocate(capacity: 8192); defer { side.deallocate() }
        var seed: UInt32 = 1
        var callbackMax = 0.0, renderMax = 0.0, peak: Float = 0, nonFinite = 0
        let period = Double(frames) / rate
        makeRealtime(period: period)
        var base = mach_timebase_info_data_t(); mach_timebase_info(&base)
        let periodTicks = UInt64(period * 1e9 * Double(base.denom) / Double(base.numer))
        // Paced like an IO callback: absolute deadlines, one block per period.
        func run(seconds: Double, level: Float, parts: Bool = false) {
            let count = Int(seconds / period)
            var deadline = mach_absolute_time()
            for _ in 0..<count {
                for i in 0..<(frames * 2) {
                    seed = seed &* 1664525 &+ 1013904223
                    buffer[i] = level * (Float(seed >> 8) / Float(1 << 24) * 2 - 1)
                    side[i] = buffer[i]
                }
                let start = Date()
                insert.process(buffer, sidechain: insert.sidechainChannels > 0 ? side : nil, upstreamLatency: 0, frames: frames, wantParts: parts)
                callbackMax = max(callbackMax, Date().timeIntervalSince(start))
                renderMax = max(renderMax, insert.renderMicros)
                for i in 0..<(frames * 2) { if !buffer[i].isFinite { nonFinite += 1 } else { peak = max(peak, abs(buffer[i])) } }
                deadline += periodTicks
                if deadline > mach_absolute_time() { mach_wait_until(deadline) } else { deadline = mach_absolute_time() }
            }
        }
        run(seconds: 1, level: 0.01)           // warm-up
        let late0 = insert.lateBlocks
        let cpu0 = taskInfo(pid).map(cpuSeconds) ?? 0
        renderMax = 0; callbackMax = 0
        run(seconds: 5, level: 0.01, parts: insert.partCount > 0)
        let cpu1 = taskInfo(pid).map(cpuSeconds) ?? 0
        let late1 = insert.lateBlocks
        run(seconds: 3, level: 0)
        let cpu2 = taskInfo(pid).map(cpuSeconds) ?? 0
        let threads = taskInfo(pid)?.pti_threadnum ?? -1
        log(String(format: "signal 5 s: late %llu, render max %.0f us (block %.0f us), host callback max %.3f ms, worker CPU %.1f%%; silence 3 s: CPU %.1f%%; threads %d",
                   late1 - late0, renderMax, period * 1e6, callbackMax * 1000, (cpu1 - cpu0) / 5 * 100, (cpu2 - cpu1) / 3 * 100, threads))
        // Stream restart path: VST3 setActive(false/true) runs on the worker's RT thread.
        let late2 = insert.lateBlocks
        renderMax = 0
        insert.requestPluginReset()
        run(seconds: 1, level: 0.01)
        log(String(format: "plugin reset: late %llu, render max %.0f us, fault %d", insert.lateBlocks - late2, renderMax, insert.faultCode))
        insert.setBypass(.latency); run(seconds: 0.5, level: 0.01)
        insert.setBypass(nil); run(seconds: 0.5, level: 0.01)
        insert.requestSnapshot()
        let snapshotBegin = Date()
        while !insert.snapshotReady && Date().timeIntervalSince(snapshotBegin) < 5 { usleep(10000) }
        let state = insert.snapshot().state
        log(String(format: "soft bypass round trip fault %d; snapshot %@ in %.2f s, state %d bytes (base64); output peak %.4f, non-finite %d",
                   insert.faultCode, insert.snapshotReady ? "acked" : "NOT ACKED", Date().timeIntervalSince(snapshotBegin), state.utf8.count, peak, nonFinite))
        // Unload follows on return: dispose() sends SIGTERM, then SIGKILL after 0.2 s.
        return (pid, insert.faultCode, nonFinite)
    }

    static func finish(pid: Int32, fault: Int, nonFinite: Int, unloadBegin: Date, log: (String) -> Void) -> Bool {
        while kill(pid, 0) == 0 && Date().timeIntervalSince(unloadBegin) < 3 { usleep(5000) }
        let gone = kill(pid, 0) != 0
        if !gone { kill(pid, SIGKILL) }
        log(String(format: "unloaded: worker %@ after %.0f ms", gone ? "exited" : "STILL RUNNING (killed)", Date().timeIntervalSince(unloadBegin) * 1000))
        return fault == 0 && nonFinite == 0
    }
}
