import Foundation
import Darwin
import VMNative

enum AudioConfigurationError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }
@main struct PluginWorkerTests {
    static func main() throws {
        let root = FileManager.default.currentDirectoryPath + "/.build/plugin-host/"
        let gain = try HostedInsert(config: InsertConfig(path: root+"VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3", name: "Gain", position: .pre), rate: 48000, block: 512)
        let side = try HostedInsert(config: InsertConfig(path: root+"VMTestSide_artefacts/Release/VST3/Audiomeeter Test Sidechain.vst3", name: "Side", position: .post), rate: 48000, block: 512)
        for slot in [gain,side] {
            let deadline = Date().addingTimeInterval(15)
            while slot.status == "読込中…" && Date() < deadline { usleep(20000); slot.refresh() }
            precondition(slot.status.isEmpty, slot.status)
        }
        precondition(side.sidechainChannels == 2 && side.latency == 549 && gain.latency == 512)
        let a = UnsafeMutablePointer<Float>.allocate(capacity: 1024), b = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
        let sc = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
        defer { a.deallocate();b.deallocate();sc.deallocate() }
        let compensate = StereoDelayLine()
        var gainImpulse = -1, sideImpulse = -1
        for block in 0..<12 {
            a.update(repeating: 0, count: 1024);b.update(repeating: 0, count: 1024);sc.update(repeating: 0,count:1024)
            if block == 0 { a[0] = 1; b[0] = 1; sc[0] = 1 }
            gain.process(a, sidechain: nil, upstreamLatency: 0, frames: 512)
            side.process(b, sidechain: sc, upstreamLatency: 0, frames: 512)
            compensate.process(a, frames: 512, delay: side.latency-gain.latency)
            for i in 0..<512 {
                if abs(a[i*2] - 0.5) < 0.0001 { gainImpulse = block*512+i }
                if abs(b[i*2] - 0.75) < 0.0001 { sideImpulse = block*512+i }
            }
            usleep(11000)
        }
        precondition(gainImpulse == 549 && sideImpulse == gainImpulse,"PDC impulses \(gainImpulse), \(sideImpulse)")
        fflush(stdout); print("Required sidechain, assigned audio, 37-sample latency + 512 IPC, and PDC impulse alignment passed")
        // Bypass while running: the mixer stops calling process (markIdle). On resume the
        // worker's last completed block (rendered before the pause) must not be replayed.
        for _ in 0..<4 { a.update(repeating: 1, count: 1024); gain.process(a, sidechain: nil, upstreamLatency: 0, frames: 512); usleep(11000) }
        precondition(abs(a[0] - 0.5) < 0.0001)
        gain.markIdle(); usleep(30000)
        a.update(repeating: 0, count: 1024); gain.process(a, sidechain: nil, upstreamLatency: 0, frames: 512)
        precondition(UnsafeBufferPointer(start: a, count: 1024).allSatisfy { $0 == 0 }, "Resumed insert replayed a stale pre-bypass block")
        for _ in 0..<4 { usleep(11000); a.update(repeating: 1, count: 1024); gain.process(a, sidechain: nil, upstreamLatency: 0, frames: 512) }
        precondition(abs(a[0] - 0.5) < 0.0001 && gain.status.isEmpty, "Worker must resume processing after resync")
        fflush(stdout); print("Bypass resume drops the stale wet block and resynchronizes the worker")
        // Soft (latency-preserving) bypass: the worker keeps running, PDC is unchanged and the
        // output is the dry signal (the plugin's own bypass, or latency-matched dry).
        func settle(_ value: Float, blocks: Int = 4) -> Float {
            for _ in 0..<blocks { usleep(11000); a.update(repeating: value, count: 1024); gain.process(a, sidechain: nil, upstreamLatency: 0, frames: 512) }
            return a[0]
        }
        let activeLatency = gain.latency
        gain.setBypass(.latency)
        precondition(!gain.fullyBypassed && gain.latency == activeLatency, "Soft bypass keeps the slot in the path and its latency")
        precondition(abs(settle(1) - 1) < 0.0001, "Soft bypass passes the dry signal")
        gain.setBypass(nil)
        precondition(abs(settle(1) - 0.5) < 0.0001, "Leaving soft bypass restores processing")
        gain.setBypass(.full)
        precondition(gain.fullyBypassed && gain.config.isFullyBypassed)
        gain.setBypass(nil)
        // Parameters: listed from the worker and set from the host (MIDI learn path).
        gain.refresh()
        precondition(gain.parameters.contains { $0.name == "Gain" }, "Worker must publish its parameter list: \(gain.parameters)")
        let gainIndex = gain.parameters.first { $0.name == "Gain" }!.index
        gain.setParameter(gainIndex, 1)
        precondition(abs(settle(0.4) - 0.4) < 0.0001 && gain.parameterValue(gainIndex) == 1, "Host parameter changes reach the plugin")
        gain.setParameter(gainIndex, 0.5)
        precondition(abs(settle(0.4) - 0.2) < 0.0001)
        // MIDI input ring: pushes are drained by the render thread.
        gain.setMIDIInput(0)
        var accepted = 0
        for round in 0..<3 {
            for note in 0..<300 { MIDIPluginRouter.shared.forward(status: 0x90, data1: UInt8(note % 128), data2: 100); accepted += 1 }
            _ = settle(0.4, blocks: 2 + round)
        }
        precondition(!MIDIPluginRouter.shared.isEmpty && accepted == 900 && gain.status.isEmpty, "MIDI forwarding must not disturb the worker")
        gain.setMIDIInput(nil)
        precondition(MIDIPluginRouter.shared.isEmpty)
        fflush(stdout); print("Soft bypass keeps latency, parameters list/set, MIDI input ring")
        // Stream restart (wake / engine rebuild): the plugin is reset in place, keeps its
        // parameters, and the worker carries on without a fault or a relaunch.
        let pid = gain.workerProcessID
        gain.requestPluginReset()
        precondition(abs(settle(0.4, blocks: 6) - 0.2) < 0.0001 && gain.status.isEmpty && gain.workerProcessID == pid, "Plugin reset must keep the worker and its parameters")
        // After a rebuild the worker may stall longer than missLimit (24 blocks here) while it
        // warms up. With the grace armed it must come back wet, unfaulted, with the same pid.
        gain.armLatenessGrace(seconds: 5); gain.reset()
        _ = settle(0.4, blocks: 3)
        kill(pid!, SIGSTOP)
        _ = settle(0.4, blocks: 40)
        precondition(gain.faultCode == 0, "A stall inside the grace must not fault")
        kill(pid!, SIGCONT)
        precondition(abs(settle(0.4, blocks: 8) - 0.2) < 0.0001, "Worker must return to wet after the stall")
        gain.refresh()
        precondition(gain.faultCode == 0 && gain.status.isEmpty && gain.workerProcessID == pid, "Grace must keep the worker alive")
        fflush(stdout); print("Plugin reset in place and post-rebuild lateness grace")
        // Manual restart: snapshot, then a fresh worker process that keeps the parameters.
        gain.requestSnapshot()
        for _ in 0..<50 { if gain.snapshotReady { break }; usleep(10000) }
        precondition(gain.snapshotReady)
        gain.retry()
        for _ in 0..<750 { gain.refresh(); if gain.status.isEmpty { break }; usleep(20000) }
        precondition(gain.status.isEmpty && gain.workerProcessID != pid, "Restart must start a new worker")
        precondition(abs(settle(0.4, blocks: 8) - 0.2) < 0.0001, "Relaunched worker must keep its parameters")
        fflush(stdout); print("Manual restart relaunches the worker with its saved state")
        side.reset()
        for i in 0..<6 {
            b.update(repeating: i == 0 ? 1 : 0,count:1024)
            side.process(b,sidechain:nil,upstreamLatency:0,frames:512);usleep(11000)
            if i >= 2 { precondition(b[0] == (i == 2 ? 0.5 : 0)) }
        }
        fflush(stdout); print("Unassigned required sidechain receives silence and still loads")
        side.requestSnapshot()
        for _ in 0..<20 { if side.snapshotReady { break };usleep(10000) }
        precondition(side.snapshotReady)
        // The test plugin deliberately aborts in its processBlock.
        b.update(repeating: 2000,count:1024);side.process(b,sidechain:nil,upstreamLatency:0,frames:512);usleep(30000);side.refresh()
        for _ in 0..<100 {
            b.update(repeating: 0.2, count: 1024); side.process(b, sidechain: nil, upstreamLatency: 0, frames: 512)
            usleep(11000); side.refresh(); if !side.status.isEmpty { break }
        }
        precondition(!side.status.isEmpty,"Crash must be reported independently")
        var longest: Double = 0
        for _ in 0..<60 {
            b.update(repeating:0.2,count:1024);a.update(repeating:0.2,count:1024)
            let begin=Date();side.process(b,sidechain:nil,upstreamLatency:0,frames:512);longest=max(longest,Date().timeIntervalSince(begin))
            gain.process(a,sidechain:nil,upstreamLatency:0,frames:512);usleep(11000)
        }
        precondition(abs(b[0] - 0.2)<0.0001 && abs(a[0] - 0.1)<0.0001 && gain.status.isEmpty && longest < 0.02)
        fflush(stdout); print("Plugin abort leaves sibling alive; latency-matched dry fallback; callback max \(longest*1000) ms")
        side.retry()
        for _ in 0..<100 { side.refresh();if side.status.isEmpty {break};usleep(20000) }
        precondition(side.status.isEmpty)
        b.update(repeating:-2000,count:1024);side.process(b,sidechain:nil,upstreamLatency:0,frames:512)
        for _ in 0..<35 { b.update(repeating:0.3,count:1024);side.process(b,sidechain:nil,upstreamLatency:0,frames:512);usleep(11000) }
        side.refresh();precondition(!side.status.isEmpty)
        precondition(abs(b[0] - 0.3)<0.0001)
        fflush(stdout); print("Hung process automatically quarantined with dry fallback; parent never waits")
        // A launch that fails (here: a block the IPC cannot carry) must throw without
        // freeing the slot's buffers twice (deinit also runs for a throwing init).
        let workers = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?.filter { $0.hasPrefix("audiomeeter-worker-") }.count ?? 0
        for _ in 0..<8 {
            do { _ = try HostedInsert(config: InsertConfig(path: root+"VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3", name: "Gain", position: .pre), rate: 48000, block: 8192); preconditionFailure("8192-frame block must be refused") }
            catch {}
        }
        let after = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?.filter { $0.hasPrefix("audiomeeter-worker-") }.count ?? 0
        precondition(after <= workers, "A failed launch must remove its worker directory")
        fflush(stdout); print("Failed launch throws cleanly and leaves no worker directory")
        // An editor that never acknowledges (blocked message thread) earns one recovery per
        // open request; a replacement that already spent it must not ask for another.
        let gainPath = root+"VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3"
        let fresh = try HostedInsert(config: InsertConfig(path: gainPath, name: "Gain", position: .pre), rate: 48000, block: 512)
        let recovered = try HostedInsert(config: InsertConfig(path: gainPath, name: "Gain", position: .pre), rate: 48000, block: 512)
        for slot in [fresh, recovered] {
            for _ in 0..<750 { slot.refresh(); if slot.isLoaded { break }; usleep(20000) }
            precondition(slot.isLoaded); kill(slot.workerProcessID!, SIGSTOP)
        }
        fresh.showEditor(); recovered.showEditor(recoveries: 1)
        usleep(5_300_000)
        precondition(fresh.needsEditorRecovery && !recovered.needsEditorRecovery, "Editor recovery must happen once per open request")
        // A replacement that failed to launch still spends the old slot's recovery.
        fresh.spendEditorRecovery(fresh.editorRecoveryCount + 1)
        precondition(!fresh.needsEditorRecovery, "A failed recovery must not be retried every refresh")
        for slot in [fresh, recovered] { kill(slot.workerProcessID!, SIGCONT); slot.shutdown() }
        fflush(stdout); print("Unacknowledged editor is recovered once per request, not in a loop")
        // Quit releases each worker's IPC; leftovers of a dead Audiomeeter are swept at launch.
        func workerDirectories() -> Set<String> { Set(((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("audiomeeter-worker-") }) }
        let beforeQuit = workerDirectories()
        let quitPID = gain.workerProcessID!
        gain.shutdown(); side.shutdown()
        precondition(workerDirectories().count == beforeQuit.count - 2, "Quit must remove both worker directories")
        for _ in 0..<50 { if kill(quitPID, 0) != 0 { break }; usleep(10000) }
        precondition(kill(quitPID, 0) != 0, "Quit must stop the worker process")
        let dead = Process(); dead.executableURL = URL(fileURLWithPath: "/usr/bin/true"); try dead.run(); dead.waitUntilExit()
        let stale = FileManager.default.temporaryDirectory.appendingPathComponent("audiomeeter-worker-STALETEST\(getpid())")
        let live = FileManager.default.temporaryDirectory.appendingPathComponent("audiomeeter-worker-LIVETEST\(getpid())")
        let staleSemaphore = "/vmw-stale\(getpid())"
        for (directory, owner) in [(stale, dead.processIdentifier), (live, getppid())] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try JSONSerialization.data(withJSONObject: ["parentPID": owner, "semaphore": staleSemaphore]).write(to: directory.appendingPathComponent("config.json"))
        }
        let semaphoreHandle = sem_open(staleSemaphore, O_CREAT | O_EXCL, 0o600, 0)
        precondition(semaphoreHandle != SEM_FAILED); sem_close(semaphoreHandle)
        HostedInsert.removeStaleWorkerFiles()
        precondition(!FileManager.default.fileExists(atPath: stale.path), "A dead owner's worker directory must be removed")
        precondition(FileManager.default.fileExists(atPath: live.path), "A live owner's worker directory must be kept")
        precondition(sem_open(staleSemaphore, 0) == SEM_FAILED, "A dead owner's semaphore must be unlinked")
        try FileManager.default.removeItem(at: live)
        fflush(stdout); print("Quit releases worker IPC; stale IPC of a dead owner is swept, a live owner's is kept")
    }
}
