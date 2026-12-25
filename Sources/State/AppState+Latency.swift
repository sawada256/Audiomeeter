import Foundation

/// Delay from one input to one output, split by where it arises. Milliseconds.
struct LatencyPath: Identifiable, Equatable {
    var id: String
    var name: String
    var inputDevice = 0.0
    var link = 0.0
    var processing = 0.0
    var outputDevice = 0.0
    var raised = false
    var total: Double { inputDevice + link + processing + outputDevice }
}

@MainActor
extension AppState {
    nonisolated static let lowLatencySizes: [UInt32] = [16, 32, 64, 128]

    /// Sizes the A1 device accepts.
    var availableLowLatencySizes: [UInt32] {
        guard !isUIPreview, let uid = buses[.A1]?.deviceUID, let device = outputDevices.first(where: { $0.uid == uid }) else { return Self.lowLatencySizes }
        let range = AudioDeviceManager.shared.bufferSizeRange(id: device.id)
        let accepted = Self.lowLatencySizes.filter(range.contains)
        return accepted.isEmpty ? [range.lowerBound] : accepted
    }

    /// Passes the settings on. The engine applies them when its streams are next built.
    func configureLowLatency() {
        engine.setLowLatency(frames: lowLatencyEnabled ? lowLatencyFrames : nil)
        engine.synchronousInserts = lowLatencyEnabled && lowLatencyDirectPlugins
        if lowLatencyEnabled, latencyActivity == nil {
            // Keeps macOS from coalescing timers and lowering clocks behind the short deadlines.
            latencyActivity = ProcessInfo.processInfo.beginActivity(options: [.latencyCritical, .userInitiatedAllowingIdleSystemSleep], reason: "Low-latency audio")
        } else if !lowLatencyEnabled, let activity = latencyActivity {
            ProcessInfo.processInfo.endActivity(activity); latencyActivity = nil
        }
    }

    func setLowLatency(_ enabled: Bool, frames: UInt32? = nil) {
        let frames = frames ?? lowLatencyFrames
        guard enabled != lowLatencyEnabled || frames != lowLatencyFrames else { return }
        guard !isStartingAudio else { return }
        guard !recorderPlayer.isRecording else { audioError = L10n.text("録音中はオーディオ設定を変更できません。"); return }
        let rebuild = enabled || lowLatencyEnabled
        lowLatencyEnabled = enabled; lowLatencyFrames = frames
        guard !isUIPreview else { return }
        saveSettings()
        guard rebuild else { return }
        configureLowLatency()
        rebuildAudioEngine(reason: enabled ? "low latency \(frames)" : "low latency off")
    }

    func setDirectPlugins(_ enabled: Bool) {
        guard enabled != lowLatencyDirectPlugins, !isStartingAudio else { return }
        guard !recorderPlayer.isRecording else { audioError = L10n.text("録音中はオーディオ設定を変更できません。"); return }
        lowLatencyDirectPlugins = enabled
        guard !isUIPreview else { return }
        saveSettings()
        guard lowLatencyEnabled else { return }
        configureLowLatency()
        rebuildAudioEngine(reason: enabled ? "plugins in the same block" : "plugins in the next block")
    }

    /// Every input in use, on its way to A1.
    func latencyPaths() -> [LatencyPath] {
        if isUIPreview {
            let block = lowLatencyEnabled ? Double(lowLatencyFrames) / 48 : 256.0 / 48, link = lowLatencyEnabled ? 1.33 + block : 11 + block
            return [LatencyPath(id: "0", name: "HW 1", inputDevice: block + 0.6, processing: 0, outputDevice: block + 0.9),
                    LatencyPath(id: "1", name: "HW 2", inputDevice: block + 1.1, link: link, processing: 0, outputDevice: block + 0.9, raised: lowLatencyEnabled),
                    LatencyPath(id: "5", name: "VAIO", inputDevice: block, link: link, processing: 0, outputDevice: block + 0.9)]
        }
        guard isEngineRunning, let output = engine.outputLatency(.A1) else { return [] }
        let ms = 1000 / max(1, engine.engineSampleRate)
        let mixer = Double(engine.nodeLatency(.bus(.A1)) + engine.compensationSamples(target: .bus(.A1)))
        return visibleStrips.compactMap { strip in
            guard strips[strip]?.routing[.A1] == true, let input = engine.inputLatency(strip) else { return nil }
            return LatencyPath(id: "\(strip.rawValue)", name: strip.shortName, inputDevice: input.device * ms, link: input.link * ms,
                               processing: mixer * ms, outputDevice: output.device * ms, raised: input.raised)
        }
    }
}
