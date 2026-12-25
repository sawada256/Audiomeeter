// Opt-in, on real CoreAudio devices: VM_TEST_LOOPBACK_HAL=1 Tests/run_audio_tests.sh low-latency-hal
//
// Needs two loopback devices nobody uses (BlackHole 2ch and 16ch). An impulse is played into
// the first, runs through the mixer as "hardware input 1" -> A1, and is recorded from the
// second. The host times of both ends give the real delay, to compare with the estimate the
// settings page shows. Nothing is audible and no device setting outside this process changes.
import CoreAudio
import Foundation

final class Probe {
    let source: AudioObjectID, sink: AudioObjectID
    private var sourceProc: AudioDeviceIOProcID?, sinkProc: AudioDeviceIOProcID?
    // Written by one callback each, read after both have stopped.
    var sent = [Double](), received = [Double]()
    private var untilNext = 24000, lastHit = 0.0, tick = 0.0
    init(source: AudioObjectID, sink: AudioObjectID) {
        self.source = source; self.sink = sink
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info); tick = Double(info.numer) / Double(info.denom) * 1e-9
        sent.reserveCapacity(4096); received.reserveCapacity(4096)
    }
    func start() {
        AudioDeviceCreateIOProcIDWithBlock(&sourceProc, source, nil) { [unowned self] _, _, _, output, time in
            let buffers = UnsafeMutableAudioBufferListPointer(output), channels = Int(buffers[0].mNumberChannels)
            let frames = Int(buffers[0].mDataByteSize) / 4 / channels, data = buffers[0].mData!.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                untilNext -= 1
                let value: Float = untilNext == 0 ? 0.5 : 0
                if untilNext == 0 { untilNext = 9601; sent.append(Double(time.pointee.mHostTime) * tick + Double(frame) / 48000) }
                for channel in 0..<channels { data[frame * channels + channel] = value }
            }
        }
        AudioDeviceCreateIOProcIDWithBlock(&sinkProc, sink, nil) { [unowned self] _, input, time, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), channels = Int(buffers[0].mNumberChannels)
            let frames = Int(buffers[0].mDataByteSize) / 4 / channels, data = buffers[0].mData!.assumingMemoryBound(to: Float.self)
            // The conversion spreads the impulse over a few frames; its middle is the peak.
            var best = 0, peak: Float = 0
            for frame in 0..<frames where abs(data[frame * channels]) > peak { peak = abs(data[frame * channels]); best = frame }
            let at = Double(time.pointee.mHostTime) * tick + Double(best) / 48000
            if peak > 0.15 && at - lastHit > 0.05 { lastHit = at; received.append(at) }
        }
        precondition(AudioDeviceStart(sink, sinkProc) == noErr && AudioDeviceStart(source, sourceProc) == noErr)
    }
    func stop() {
        AudioDeviceStop(source, sourceProc); AudioDeviceStop(sink, sinkProc)
        AudioDeviceDestroyIOProcID(source, sourceProc!); AudioDeviceDestroyIOProcID(sink, sinkProc!)
    }
    /// Delays in milliseconds of the impulses sent `after` seconds into the run.
    func delays(after: Double) -> [Double] {
        guard let first = sent.first else { return [] }
        return sent.filter { $0 > first + after }.compactMap { start in received.first { $0 >= start - 0.001 && $0 < start + 0.19 }.map { ($0 - start) * 1000 } }
    }
}

@main struct LowLatencyHALTests {
    static func main() {
        let manager = AudioDeviceManager.shared
        manager.refreshDevices()
        guard let two = manager.devices.first(where: { $0.name == "BlackHole 2ch" }), let sixteen = manager.devices.first(where: { $0.name == "BlackHole 16ch" }) else {
            print("Skipped: needs BlackHole 2ch and 16ch"); return
        }
        for device in [two, sixteen] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0, size = UInt32(4)
            AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, &running)
            if running != 0 || abs(device.sampleRate - 48000) > 1 { print("Skipped: \(device.name) is in use or not at 48 kHz"); return }
        }
        let engine = AudiomeeterEngine()
        engine.updateStripSettings(strip: .hardware1) { $0.routing = RoutingMatrix(a1: true); $0.dynamics = DynamicsConfig() }
        engine.updateBusSettings(bus: .A1) { $0.limiterLookaheadMS = 0 }
        engine.assignOutputDevice(bus: .A1, device: sixteen)
        engine.assignInputDevice(strip: .hardware1, device: two)
        var normal: UInt32 = 0
        // The last two: with two plugins on the way, first in the next block, then in the same one.
        let runs: [(frames: UInt32?, plugins: Int, same: Bool)] = [(nil, 0, false), (128, 0, false), (64, 0, false), (32, 0, false), (nil, 0, false), (64, 2, false), (64, 2, true), (32, 2, true)]
        let gain = FileManager.default.currentDirectoryPath + "/.build/plugin-host/VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3"
        var plain = [UInt32: Double]()
        for (frames, plugins, same) in runs {
            engine.setLowLatency(frames: frames); engine.synchronousInserts = same
            if plugins > 0 && engine.inserts.isEmpty {
                engine.inserts = [.strip(.hardware1): (0..<plugins).map { _ in
                    var config = InsertConfig(path: gain, name: "Gain", position: .pre); config.bypassed = true; config.bypassMode = .latency
                    return try! HostedInsert(config: config, rate: engine.engineSampleRate, block: frames ?? engine.bufferSize)
                }]
            }
            engine.rebuildAndStart(devices: manager.devices, preferredRate: nil, preferredFrames: nil, resetPlugins: false)
            if normal == 0 { normal = engine.bufferSize }
            precondition(engine.bufferSize == frames ?? normal, "A1 buffer \(engine.bufferSize)")
            precondition(manager.getDeviceBufferSize(id: two.id) == frames ?? normal, "input buffer \(manager.getDeviceBufferSize(id: two.id))")
            let slots = engine.inserts.values.flatMap { $0 }
            for _ in 0..<500 where !slots.allSatisfy(\.isLoaded) { usleep(20_000); slots.forEach { $0.refresh() } }
            precondition(slots.allSatisfy { $0.isLoaded && $0.synchronous == same })
            let lateBefore = slots.reduce(0) { $0 + $1.lateBlocks }
            let probe = Probe(source: two.id, sink: sixteen.id)
            probe.start(); usleep(9_000_000); probe.stop()
            let report = engine.diagnostics(resetPeak: true)
            let input = report.inputs[0], estimate = (input.outside!.total + report.outputs[0].outside!.total + Double(engine.nodeLatency(.bus(.A1)))) / 48
            let delays = probe.delays(after: 2).sorted()
            precondition(delays.count >= 25, "only \(delays.count) impulses came back of \(probe.sent.count)")
            let median = delays[delays.count / 2]
            print(String(format: "%@ %4d frames: measured %.2f ms (%.2f to %.2f), estimated %.2f ms, underruns %d, reserve raised %@, clock %.0f ppm%@",
                         frames == nil ? "normal     " : "low latency", engine.bufferSize, median, delays.first!, delays.last!, estimate, input.underruns, input.outside!.raised ? "yes" : "no", input.correctionPPM,
                         plugins == 0 ? "" : "; \(plugins) plugins in the \(same ? "same" : "next") block, late \(slots.reduce(0) { $0 + $1.lateBlocks } - lateBefore), load \(Int(report.load * 100)) % (peak \(Int(report.cycleMaxMicros)) µs)"))
            if plugins == 0 { plain[engine.bufferSize] = median } else if same { precondition(abs(median - plain[frames!]!) < 0.4, "plugins in the same block must not add delay") }
            fflush(stdout)
            // The loopback reads what was played at the same device time: no driver latency.
            precondition(abs(median - estimate) < 0.5, "the estimate must match what is measured")
            engine.stop()
        }
        // A1 not connected while the buffer is chosen, then plugged in.
        for low in [nil, 64] as [UInt32?] {
            let late = AudiomeeterEngine()
            late.setLowLatency(frames: low)
            try! late.configureClock(rate: nil, frames: 128)
            late.assignOutputDevice(bus: .A1, device: sixteen)
            precondition(late.bufferSize == low ?? 128, "late A1 got \(late.bufferSize) frames")
            late.setLowLatency(frames: nil)
            late.rebuildAndStart(devices: manager.devices, preferredRate: nil, preferredFrames: normal, resetPlugins: false); late.stop()
            precondition(late.bufferSize == normal)
        }
        print("Low-latency HAL test passed, also with an A1 that was connected later")
    }
}
