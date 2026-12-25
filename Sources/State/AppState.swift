import Foundation
import SwiftUI
import AppKit
import CoreAudio
import Combine
import VMNative
import ServiceManagement
import os

/// Observable application state bridging UI and real-time AudiomeeterEngine
@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    // Available devices on the Mac
    @Published public var inputDevices: [AudioDeviceInfo] = []
    @Published public var outputDevices: [AudioDeviceInfo] = []

    // Strip Settings
    @Published public var strips: [StripID: StripSettings] = [:]
    // Bus Settings
    @Published var busEQPosition = BusEQPosition.beforeLimiter
    @Published var busProcessingOrder = BusProcessingStage.standard
    @Published public var buses: [BusID: BusSettings] = [:]

    @Published public var eqPresets: [Int: [MasterEQConfig?]] = [:]
    @Published public var stripEQPresets: [Int: [EQ3Band?]] = [:]

    // Meter readings (0...1 normalized for UI display)
    var spectrumCapture: SpectrumCapture { engine.spectrumCapture }
    let meterStore = MixerMeterStore()
    private(set) lazy var busAnalyzer = BusAnalyzer(tap: engine.busAnalysisTap)
    public var stripMeters: [StripID: MeterLevel] {
        get { meterStore.frame.strips }
        set { meterStore.frame.strips = newValue }
    }
    public var busMeters: [BusID: MeterLevel] {
        get { meterStore.frame.buses }
        set { meterStore.frame.buses = newValue }
    }

    // Engine status
    @Published public var isStartingAudio = false
    @Published public var isEngineRunning: Bool = false
    @Published public var engineSampleRate: Double = 48000.0
    @Published public var engineBufferSize: UInt32 = 256
    @Published public var masterA1DeviceName: String = "Select A1 Master Device"

    public let recorderPlayer = AudioRecorderPlayer()

    // Per-application volume lists (dedicated VAIO/AUX/AUX2 drivers), one per virtual strip
    @Published public var appVolumes: [StripID: [AppVolumeItem]] = [:]
    public var vaioAppVolumes: [AppVolumeItem] { appVolumes[.virtualVAIO] ?? [] }
    public var auxAppVolumes: [AppVolumeItem] { appVolumes[.virtualAUX] ?? [] }

    @Published public var audioError: String?
    @Published public var insertConfigs: [InsertTarget: [InsertConfig]] = [:]
    @Published var desktopControls = DesktopControlsPreferences()
    @Published var desktopControlsStatus = ""
    @Published var systemOutputStrip: StripID?
    @Published var systemOutputDeviceID: AudioObjectID?
    @Published var busDeviceVolumes: [BusID: DeviceVolumeState] = [:]
    var previousSystemOutputUID: String?
    var lastDeviceVolumeEdit = Date.distantPast
    @Published var insertChainEnabled: [Int: Bool] = [:]
    // MIDI controller mappings (see AppState+MIDI.swift).
    @Published var midiMappings: [MIDIMapping] = []
    @Published var midiEnabled = true
    @Published var midiLearnMappingID: UUID?
    let midiInput = MIDIInputManager()
    let midiMonitor = MIDIMonitor()
    var midiPickup: [UUID: MIDIPickupState] = [:]
    var midiButtonsDown: [UUID: Bool] = [:]
    // Macro buttons and scenes (see AppState+Macros.swift).
    @Published var macroButtons: [MacroButton] = []
    @Published var scenes: [MixerScene] = []
    @Published var activeSceneID: UUID?
    func setDesktopControls(_ preferences: DesktopControlsPreferences) {
        var value = preferences; value.normalize(); desktopControls = value; saveSettings()
    }
    func insertChainIsEnabled(_ target: InsertTarget) -> Bool { insertChainEnabled[target.id] ?? true }
    func toggleInsertChain(_ target: InsertTarget) {
        insertChainEnabled[target.id] = !insertChainIsEnabled(target)
        applyInsertChainBypass(); updateInsertLatency(); saveSettings()
    }
    /// Pushes the switched-off chains to the engine in the chosen kind. Full: the
    /// chain leaves the path (atomic node mask, devices keep running) and its latency
    /// leaves compensation. Soft: each insert uses its latency-preserving bypass.
    /// Plugins stay loaded either way, so switching back on is instant.
    func applyInsertChainBypass() {
        let off = Set(insertChainEnabled.filter { !$0.value }.compactMap { InsertTarget.from($0.key) })
        engine.disabledInsertTargets = chainBypassMode == .full ? off : []
        engine.softDisabledInsertTargets = chainBypassMode == .latency ? off : []
    }
    func setChainBypassMode(_ mode: InsertBypassMode) {
        chainBypassMode = mode; applyInsertChainBypass(); updateInsertLatency(); saveSettings()
    }
    func applyHotkey(target id: Int, action: MixerHotkeyAction) {
        guard let target = InsertTarget.from(id), !isStartingAudio else { return }
        let step = Float(desktopControls.gainStep) * (action == .decrease ? -1 : 1)
        switch target {
        case .strip(let strip):
            if action == .mute { toggleStripMute(strip: strip) }
            else { setStripGain(strip: strip, gainDB: min(12, max(-60, (strips[strip]?.gainDB ?? 0) + step))) }
        case .bus(let bus):
            if action == .mute { toggleBusMute(bus: bus) }
            else { setBusGain(bus: bus, gainDB: min(12, max(-60, (buses[bus]?.gainDB ?? 0) + step))) }
        }
    }
    @Published public var insertLatencies: [InsertTarget: Int] = [:]
    @Published public var appTrimSupported: [StripID: Bool] = [:]
    @Published public var appTrimErrors: [StripID: String] = [:]
    @Published public var meterRefreshRate: Double = 30
    /// Where all meters measure. Display only.
    @Published private(set) var meterPoint = MeterPoint.output
    func setMeterPoint(_ point: MeterPoint) { meterPoint = point; engine.meterPoint = point; saveSettings() }
    @Published public var preferredBuffer: UInt32?
    @Published public var preferredRate: Double?
    @Published var lowLatencyEnabled = false
    /// Buffer of every device while the mode is on; the normal A1 buffer is kept apart.
    @Published var lowLatencyFrames: UInt32 = 64
    /// In the low-latency mode, wait for the plugins inside the same block.
    @Published var lowLatencyDirectPlugins = false
    var latencyActivity: NSObjectProtocol?
    public var pluginHostingAvailable: Bool { PluginRuntime.shared.available }
    private var saveWork: DispatchWorkItem?
    let isUIPreview = ProcessInfo.processInfo.arguments.contains("--ui-preview") || Bundle.main.bundleIdentifier == "local.audiomeeter.uipreview"
    private var savedAppTrims: [String: Float] = [:]

    private var meterTimer: Timer?
    @Published public var insertStatus: [UUID: String] = [:]
    @Published public var insertSideChannels: [UUID: Int] = [:]
    /// Para-out part names a plugin publishes, e.g. ["Drums","Bass","Other","Vocals"].
    /// Empty for an ordinary effect, which is most of them.
    @Published public var insertPartNames: [UUID: [String]] = [:]
    @Published public var latencyCompensationEnabled = true
    @Published public var outputBusAlignmentEnabled = true
    @Published public var sidechainAlignmentEnabled = true
    @Published public var insertAlignmentDelays: [UUID: Int] = [:]
    @Published public var routeCompensation: [InsertTarget: Int] = [:]
    // Atomic engine options: switching them keeps every device running.
    public func setLatencyCompensation(_ enabled: Bool) {
        engine.latencyCompensationEnabled = enabled
        latencyCompensationEnabled = enabled; saveSettings()
    }
    public func setSidechainAlignment(_ enabled: Bool) {
        engine.sidechainAlignmentEnabled = enabled
        sidechainAlignmentEnabled = enabled; saveSettings()
    }
    public func setOutputBusAlignment(_ enabled: Bool) {
        engine.outputBusAlignmentEnabled = enabled
        outputBusAlignmentEnabled = enabled; saveSettings()
    }
    @Published var defaultBypassMode = InsertBypassMode.latency
    /// What switching off a whole chain (the INSERT heading) does. Full matches the
    /// behaviour before this setting existed.
    @Published var chainBypassMode = InsertBypassMode.full
    @Published var automaticPluginRestart = true
    @Published var pluginsRestInSilence = true
    private var deviceChoices = DeviceChoices()
    var layoutWindowFrame = LayoutWindowFrame()
    @Published var insertHasBypassParameter: [UUID: Bool] = [:]
    var pluginRestartCounts: [UUID: Int] = [:]
    private var pluginFaultSince: [UUID: Date] = [:]
    private var pluginRestartAttempts: [UUID: Int] = [:]
    func setDefaultBypassMode(_ mode: InsertBypassMode) { defaultBypassMode = mode; saveSettings() }
    func setPluginsRestInSilence(_ enabled: Bool) { pluginsRestInSilence = enabled; HostedInsert.setRestsInSilence(enabled); saveSettings() }
    func setAutomaticPluginRestart(_ enabled: Bool) { automaticPluginRestart = enabled; saveSettings() }

    // Configurable layout: 3 to 5 physical input strips and A buses, 2 or 3 virtual pairs
    // (VAIO/B1, AUX/B2 and optionally AUX2/B3).
    @Published var hardwareInputCount = 3
    @Published var physicalBusCount = 3
    @Published var virtualChannelCount = 2
    /// Drivers of AUX2 and B3; see AppState+Expansion.
    @Published var expansionStates: [VirtualDevicePublisher.Device: ExpansionState] = [:]
    var expansionDevicesPending = false
    var layout: ChannelLayout { ChannelLayout(hardwareInputs: hardwareInputCount, physicalBuses: physicalBusCount, virtualChannels: virtualChannelCount) }
    var visibleStrips: [StripID] { layout.strips }
    var visibleBuses: [BusID] { layout.buses }
    func isVisible(_ target: InsertTarget) -> Bool { layout.contains(target) }
    var visibleRecordingSources: [RecordingSource] {
        let order = visibleBuses.map { InsertTarget.bus($0) } + visibleStrips.map { InsertTarget.strip($0) }
        return order.compactMap { target in RecordingSource.allCases.first { $0.target == target } }
    }
    /// Hidden strips/buses release their devices but keep the saved assignment.
    /// `virtualChannels` is 2 or 3; nil keeps the current count.
    func setLayout(hardwareInputs: Int, physicalBuses: Int, virtualChannels: Int? = nil) {
        guard !isStartingAudio else { return }
        let previous = layout
        let next = ChannelLayout(hardwareInputs: hardwareInputs, physicalBuses: physicalBuses, virtualChannels: virtualChannels ?? virtualChannelCount)
        guard next != previous else { return }
        hardwareInputCount = next.hardwareInputs; physicalBusCount = next.physicalBuses; virtualChannelCount = next.virtualChannels
        // A hidden source would record silence without the picker showing why.
        if !recorderPlayer.isRecording, !isVisible(recorderPlayer.recordingSource.target) { recorderPlayer.recordingSource = .busB1 }
        if !isUIPreview { applyLayoutDevices(previous: previous) }
        saveSettings()
    }
    /// Opens or releases the devices of the channels whose visibility changed, with a
    /// single engine stop and start for all of them.
    private func applyLayoutDevices(previous: ChannelLayout) {
        let layout = self.layout
        engine.withStoppedAudio {
            engine.hiddenTargets = layout.hiddenTargets
            for strip in StripID.allCases where layout.contains(strip) != previous.contains(strip) {
                let uid = layout.contains(strip) ? strips[strip]?.deviceUID : nil
                engine.assignInputDevice(strip: strip, device: uid.flatMap { uid in inputDevices.first { $0.uid == uid } })
                // Keep the assignment of a device that is unplugged now, so it reconnects later.
                engine.updateStripSettings(strip: strip) { $0.deviceUID = uid }
            }
            for bus in BusID.allCases where layout.contains(bus) != previous.contains(bus) {
                let uid = layout.contains(bus) ? buses[bus]?.deviceUID : nil
                engine.assignOutputDevice(bus: bus, device: uid.flatMap { uid in outputDevices.first { $0.uid == uid } })
                engine.updateBusSettings(bus: bus) { $0.deviceUID = uid }
            }
            if !previous.contains(.virtualAUX2) { autoAssignExpansionDevices() }
        }
        isEngineRunning = engine.isRunning
        reportDeviceErrors()
    }
    public func sidechainUsesPreviousBlock(target: InsertTarget, bus: BusID) -> Bool {
        SidechainRenderGraph(strips: strips, inserts: insertConfigs.filter { insertChainIsEnabled($0.key) }).usesPreviousBlock(source: bus, target: target)
    }
    public func sidechainAlignmentSamples(target: InsertTarget) -> Int {
        insertChainIsEnabled(target) ? (insertConfigs[target] ?? []).filter { !$0.bypassed }.reduce(0) { $0 + (insertAlignmentDelays[$1.id] ?? 0) } : 0
    }
    @Published public var automaticDeviceRestart = true
    @Published public var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published public var loginApprovalRequired = SMAppService.mainApp.status == .requiresApproval
    private var lastHeartbeat: UInt64 = 0
    private var lastAudioProgress = Date()
    private var lastAutoRestart = Date.distantPast
    public func setAutomaticDeviceRestart(_ enabled: Bool) {
        automaticDeviceRestart = enabled; lastAudioProgress = Date(); saveSettings()
        if enabled { refreshDevices() }
    }
    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { audioError = L10n.text("ログイン時の自動起動設定に失敗しました: {0}", [String(describing: error.localizedDescription)]) }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        loginApprovalRequired = SMAppService.mainApp.status == .requiresApproval
    }
    public func setStripPan(strip: StripID, pan: Float) {
        guard pan.isFinite else { return }
        let value = StereoPanControl.normalized(pan)
        strips[strip]?.pan = value; engine.updateStripSettings(strip: strip) { $0.pan = value }; saveSettings()
    }
    private func checkAudioRecovery() {
        // Maintenance (dark) wakes run this timer for a few seconds with the audio
        // hardware still powered down; restarting against it only makes things worse.
        guard automaticDeviceRestart, !isStartingAudio, !isUIPreview, !systemAsleep, engine.isRunning else { lastAudioProgress = Date(); return }
        let heartbeat = engine.renderHeartbeat
        if heartbeat == lastHeartbeat {
            if Date().timeIntervalSince(lastAudioProgress) > 3 && Date().timeIntervalSince(lastAutoRestart) > 10 {
                lastAutoRestart = Date(); lastAudioProgress = Date()
                rebuildAudioEngine(reason: "stalled")
            }
            return
        }
        lastHeartbeat = heartbeat; lastAudioProgress = Date()
        // A stream that failed to start (A1 on the fallback timer, or a secondary device
        // that refused to start) is never retried by the stall check above, because the
        // fallback timer keeps the heartbeat moving. Retry with backoff, then give up
        // until the next device change, wake or manual restart.
        if engine.hasFailedStreams {
            let delays: [TimeInterval] = [2, 5, 15, 30, 60]
            if failedStreamRetries < delays.count, Date().timeIntervalSince(lastRebuild) >= delays[failedStreamRetries] {
                failedStreamRetries += 1
                rebuildAudioEngine(reason: "stream start failed (attempt \(failedStreamRetries))", resetRetries: false)
            }
        } else if Date().timeIntervalSince(lastRebuild) > 5 {
            failedStreamRetries = 0
        }
    }

    // MARK: Sleep / wake

    /// True between the system's will-sleep and did-wake notifications.
    private(set) var systemAsleep = false
    private var failedStreamRetries = 0
    private var lastRebuild = Date.distantPast
    private var pendingWakeRebuild: DispatchWorkItem?
    private var sleepObservers: [NSObjectProtocol] = []
    let engineLog = Logger(subsystem: "com.audiomeeter.app", category: "engine")

    func observeSystemSleep() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleep() }
        })
        sleepObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemDidWake() }
        })
        // Safety net: the engine stays stopped until a wake is seen, so also treat the
        // displays coming back as one should did-wake ever be missed. Maintenance wakes
        // keep the displays off, so they do not trigger this.
        sleepObservers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.systemAsleep == true { self?.systemDidWake() } }
        })
    }

    /// Stops every IOProc before the hardware powers down, so nothing keeps running against
    /// a sleeping device and no plugin worker is declared late across the sleep gap.
    private func systemWillSleep() {
        pendingWakeRebuild?.cancel(); pendingWakeRebuild = nil
        systemAsleep = true
        guard !isStartingAudio, !isUIPreview, !isShuttingDown else { return }
        engineLog.notice("will sleep: stopping engine \(self.engine.diagnosticsSummary(), privacy: .public)")
        engine.stop()
        isEngineRunning = engine.isRunning
    }

    /// After wake the HAL re-enumerates USB devices and resets the built-in device, in
    /// bursts over a second or so. Wait for it to settle, then rebuild every stream from
    /// the fresh device list rather than resuming the pre-sleep ones.
    private func systemDidWake() {
        systemAsleep = false
        lastAudioProgress = Date()
        guard !isUIPreview, !isShuttingDown else { return }
        pendingWakeRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.systemAsleep, !self.isShuttingDown else { return }
                self.pendingWakeRebuild = nil
                if self.isStartingAudio { return }
                self.rebuildAudioEngine(reason: "wake", resetPlugins: true)
                // Record how the rebuilt engine settled, so the next failure documents itself.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.engineLog.notice("5 s after wake: \(self.engine.diagnosticsSummary(), privacy: .public)")
                    }
                }
            }
        }
        pendingWakeRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Re-enumerates devices and rebuilds the engine from scratch (wake, stall, manual restart).
    /// `resetPlugins` (wake) clears every plugin's internal buffers in place, and
    /// `relaunchPlugins` (manual restart) starts fresh worker processes, like an app relaunch;
    /// the stall and failed-stream retries leave plugin state alone.
    func rebuildAudioEngine(reason: String, resetRetries: Bool = true, resetPlugins: Bool = false, relaunchPlugins: Bool = false) {
        guard !isStartingAudio, !isUIPreview, !isShuttingDown else { return }
        if resetRetries { failedStreamRetries = 0 }
        lastRebuild = Date(); lastAudioProgress = Date()
        engineLog.notice("rebuild (\(reason, privacy: .public)) before: \(self.engine.diagnosticsSummary(), privacy: .public)")
        let rateBefore = engine.engineSampleRate
        deviceManager.refreshDevices()
        inputDevices = deviceManager.getInputDevices()
        outputDevices = deviceManager.getOutputDevices()
        rememberConnectedDeviceNames()
        if recorderPlayer.isRecording, let uid = buses[.A1]?.deviceUID,
           let device = outputDevices.first(where: { $0.uid == uid }), abs(device.sampleRate - rateBefore) >= 1 {
            recorderPlayer.stopRecording()
            audioError = L10n.text("マスターデバイスのサンプルレートが変更されたため、録音を終了しました。")
        }
        engine.rebuildAndStart(devices: deviceManager.devices, preferredRate: preferredRate, preferredFrames: preferredBuffer, resetPlugins: resetPlugins, relaunchPlugins: relaunchPlugins)
        if recorderPlayer.isRecording && abs(engine.engineSampleRate - rateBefore) >= 1 {
            recorderPlayer.stopRecording()
            audioError = L10n.text("マスターデバイスのサンプルレートが変更されたため、録音を終了しました。")
        }
        isEngineRunning = engine.isRunning
        engineSampleRate = engine.engineSampleRate
        engineBufferSize = engine.bufferSize
        lastHeartbeat = engine.renderHeartbeat
        reportDeviceErrors()
        updateInsertLatency()
        engineLog.notice("rebuild (\(reason, privacy: .public)) done: \(self.engine.diagnosticsSummary(), privacy: .public)")
    }
    private var appPollTimer: Timer?
    private let appQueryQueue = DispatchQueue(label: "Audiomeeter.app-volume-query", qos: .utility)
    private var appQueryInFlight = false
    private var appTrimRevision = 0
    private var isShuttingDown = false
    private var recorderChanges: Set<AnyCancellable> = []
    let engine = AudiomeeterEngine.shared
    private let deviceManager = AudioDeviceManager.shared

    public init() {
        // Link recorder to engine
        engine.recorderPlayer = recorderPlayer
        // Views of the mixer show these two; the rest (position, levels) changes many times a
        // second and is observed only by the recorder deck.
        Publishers.Merge(recorderPlayer.$isRecording.removeDuplicates().map { _ in () }, recorderPlayer.$playbackRouting.removeDuplicates().map { _ in () })
            .sink { [weak self] in self?.objectWillChange.send() }.store(in: &recorderChanges)

        // Initialize default strip and bus settings
        for strip in StripID.allCases {
            strips[strip] = StripSettings(
                routing: RoutingMatrix(a1: true, b1: strip.isHardware)
            )
            stripMeters[strip] = MeterLevel()
        }

        for bus in BusID.allCases {
            buses[bus] = BusSettings()
            busMeters[bus] = MeterLevel()
        }

        // Load saved settings if any
        loadSettings()
        engine.hiddenTargets = layout.hiddenTargets
        // The driver remembers its state per Mac, the setting is per user.
        publishExpansionDevices()

        // Setup device manager callback
        deviceManager.onDevicesChanged = { [weak self] _ in
            Task { @MainActor in
                self?.refreshDevices()
            }
        }
        refreshDevices()

        // Reconnect all saved devices from previous session
        if !isUIPreview { reconnectSavedDevices() }

        // Automatically assign virtual devices (BlackHole / Audiomeeter) if still unassigned
        if !isUIPreview { autoAssignVirtualDevices() }

        if !isUIPreview, preferredBuffer != nil || preferredRate != nil {
            do { try engine.configureClock(rate: preferredRate, frames: preferredBuffer) }
            catch { audioError = error.localizedDescription }
        }
        if !isUIPreview { restoreInserts() }
        if !isUIPreview { startMIDI() }

        // HAL startup can wait for a driver. Keep the window responsive while
        // starting and prohibit graph changes until the start operation completes.
        if isUIPreview {
            startMeterPolling()
            startAppPolling()
        } else {
            isStartingAudio = true
            let startup = DispatchWorkItem { [weak self, engine] in
                engine.start()
                Task { @MainActor in
                    guard let self else { return }
                    self.isStartingAudio = false
                    self.isEngineRunning = self.engine.isRunning
                    self.engineSampleRate = self.engine.engineSampleRate
                    self.engineBufferSize = self.engine.bufferSize
                    self.refreshDevices()
                    self.reportDeviceErrors()
                    self.startMeterPolling()
                    self.startAppPolling()
                }
            }
            observeSystemSleep()
            DispatchQueue.global(qos: .userInitiated).async(execute: startup)
        }
    }

    public func refreshDevices() {
        self.inputDevices = deviceManager.getInputDevices()
        self.outputDevices = deviceManager.getOutputDevices()
        rememberConnectedDeviceNames()
        if !isStartingAudio && !isUIPreview {
            if recorderPlayer.isRecording,
               let uid = buses[.A1]?.deviceUID,
               let device = outputDevices.first(where: { $0.uid == uid }),
               abs(device.sampleRate - engine.engineSampleRate) >= 1 {
                recorderPlayer.stopRecording()
                audioError = L10n.text("マスターデバイスのサンプルレートが変更されたため、録音を終了しました。")
            }
            if automaticDeviceRestart { engine.reconcileDevices(deviceManager.devices) }
            connectExpansionDevices()
        }
        engineSampleRate = engine.engineSampleRate
        engineBufferSize = engine.bufferSize
    }

    private func reconnectSavedDevices() {
        // Sanitize legacy incorrect bus assignments
        if buses[.B1]?.deviceUID == "Audiomeeter_UID" {
            buses[.B1]?.deviceUID = nil
        }
        if buses[.B2]?.deviceUID == "AudiomeeterAUX_UID" {
            buses[.B2]?.deviceUID = nil
        }

        for (strip, setting) in strips where visibleStrips.contains(strip) {
            if let uid = setting.deviceUID, let dev = inputDevices.first(where: { $0.uid == uid }) {
                setStripDevice(strip: strip, device: dev)
            }
        }
        for (bus, setting) in buses where visibleBuses.contains(bus) {
            if let uid = setting.deviceUID, let dev = outputDevices.first(where: { $0.uid == uid }) {
                setBusDevice(bus: bus, device: dev)
            }
        }
    }

    /// Whether the app may pick a device: none is set, and the user did not remove it.
    func assignsAutomatically(_ target: InsertTarget) -> Bool {
        switch target {
        case .strip(let strip): return deviceChoices.assignsAutomatically(target, current: strips[strip]?.deviceUID)
        case .bus(let bus): return deviceChoices.assignsAutomatically(target, current: buses[bus]?.deviceUID)
        }
    }

    private func autoAssignVirtualDevices() {
        // 1. Virtual Input 1 (VAIO): Audiomeeter VAIO, Audiomeeter, or BlackHole 2ch
        if let vaio = inputDevices.first(where: { DedicatedDevice.vaio.contains($0.uid) || DedicatedDevice.vaioNames.contains($0.name) || $0.name == "BlackHole 2ch" }) {
            if assignsAutomatically(.strip(.virtualVAIO)) {
                setStripDevice(strip: .virtualVAIO, device: vaio)
            }
        }

        // 2. Virtual Input 2 (AUX): Audiomeeter AUX or BlackHole 16ch
        if let aux = inputDevices.first(where: { DedicatedDevice.aux.contains($0.uid) || DedicatedDevice.auxNames.contains($0.name) || $0.name.contains("BlackHole 16ch") }) {
            if assignsAutomatically(.strip(.virtualAUX)) {
                setStripDevice(strip: .virtualAUX, device: aux)
            }
        }

        // 3. Virtual Output B1 (VAIO Out): Audiomeeter B1 ONLY (never assign to Audiomeeter playback!)
        if let outB1 = outputDevices.first(where: { DedicatedDevice.b1.contains($0.uid) }) {
            if assignsAutomatically(.bus(.B1)) {
                setBusDevice(bus: .B1, device: outB1)
            }
        }

        // 4. Virtual Output B2 (AUX Out): Audiomeeter B2 ONLY (never assign to Audiomeeter AUX playback!)
        if let outB2 = outputDevices.first(where: { DedicatedDevice.b2.contains($0.uid) }) {
            if assignsAutomatically(.bus(.B2)) {
                setBusDevice(bus: .B2, device: outB2)
            }
        }

        // The third pair (AUX2 / B3) exists only in the expanded layout.
        autoAssignExpansionDevices()

        // 5. Default Output for A1 (Master Clock)
        if assignsAutomatically(.bus(.A1)) {
            if let defOut = outputDevices.first(where: { $0.isDefaultOutput && !$0.name.contains("BlackHole") && !$0.name.contains("Audiomeeter") }) {
                setBusDevice(bus: .A1, device: defOut)
            } else if let nonVirtualOut = outputDevices.first(where: { !$0.name.contains("BlackHole") && !$0.name.contains("Audiomeeter") && $0.outChannels > 0 }) {
                setBusDevice(bus: .A1, device: nonVirtualOut)
            }
        }

        // 6. Default Hardware 1 to default input mic if unset
        if assignsAutomatically(.strip(.hardware1)) {
            if let defIn = inputDevices.first(where: { $0.isDefaultInput && !$0.name.contains("BlackHole") && !$0.name.contains("Audiomeeter") }) {
                setStripDevice(strip: .hardware1, device: defIn)
            }
        }
    }

    /// AUX2 and B3 use their dedicated devices when those are installed and nothing else
    /// was chosen. Does nothing while the channels are hidden: they must not open a device.
    private func autoAssignExpansionDevices() {
        if layout.contains(.virtualAUX2), assignsAutomatically(.strip(.virtualAUX2)),
           let aux2 = inputDevices.first(where: { DedicatedDevice.aux2.contains($0.uid) || DedicatedDevice.aux2Names.contains($0.name) }) {
            setStripDevice(strip: .virtualAUX2, device: aux2)
        }
        if layout.contains(.B3), assignsAutomatically(.bus(.B3)), let b3 = outputDevices.first(where: { DedicatedDevice.b3.contains($0.uid) }) {
            setBusDevice(bus: .B3, device: b3)
        }
    }

    // MARK: - Device Assignment

    /// Connected device of a bus.
    func outputDevice(_ bus: BusID) -> AudioDeviceInfo? { buses[bus]?.deviceUID.flatMap { uid in outputDevices.first { $0.uid == uid } } }

    /// Keeps the name of each assigned device while it is present, so it can still be
    /// shown after the device is unplugged (settings from older versions have no name).
    private func rememberConnectedDeviceNames() {
        var changed = false
        for strip in StripID.allCases {
            guard let uid = strips[strip]?.deviceUID, let name = inputDevices.first(where: { $0.uid == uid })?.name, strips[strip]?.deviceName != name else { continue }
            strips[strip]?.deviceName = name; changed = true
        }
        for bus in BusID.allCases {
            guard let uid = buses[bus]?.deviceUID, let name = outputDevices.first(where: { $0.uid == uid })?.name, buses[bus]?.deviceName != name else { continue }
            buses[bus]?.deviceName = name; changed = true
        }
        if changed && !isUIPreview { saveSettings() }
    }

    /// Label for an assigned device that is not connected now (e.g. unplugged headphones).
    func disconnectedDeviceLabel(uid: String?, name: String?) -> String? {
        guard let uid else { return nil }
        let fallback = uid == "BuiltInHeadphoneOutputDevice" ? L10n.text("ヘッドフォン") : uid
        return L10n.text("未接続: {0}", [name ?? fallback])
    }

    public func setStripDevice(strip: StripID, device: AudioDeviceInfo?) {
        guard !isStartingAudio else { return }
        deviceChoices.record(.strip(strip), device: device?.uid)
        strips[strip]?.deviceUID = device?.uid
        strips[strip]?.deviceName = device?.name
        if let device, strips[strip]?.fitChannels(to: device.inChannels) == true { engine.updateStripSettings(strip: strip) { _ = $0.fitChannels(to: device.inChannels) } }
        if let source = InternalBusRouting.source(device?.uid) {
            strips[strip]?.routing[source] = false
            if InternalBusRouting.hasCycle(strips) {
                for bus in BusID.virtualBuses { strips[strip]?.routing[bus] = false }
            }
            if let routing = strips[strip]?.routing { engine.updateStripSettings(strip: strip) { $0.routing = routing } }
        }
        engine.assignInputDevice(strip: strip, device: device)
        reportDeviceErrors()
        saveSettings()
    }

    public func setBusDevice(bus: BusID, device: AudioDeviceInfo?) {
        guard !isStartingAudio else { return }
        if bus == .A1, recorderPlayer.isRecording, let device, abs(device.sampleRate - engine.engineSampleRate) >= 1 {
            audioError = L10n.text("録音中は異なるサンプルレートのマスターへ切り替えできません。")
            return
        }
        deviceChoices.record(.bus(bus), device: device?.uid)
        buses[bus]?.deviceUID = device?.uid
        buses[bus]?.deviceName = device?.name
        if let device, buses[bus]?.fitChannels(to: device.outChannels) == true { engine.updateBusSettings(bus: bus) { _ = $0.fitChannels(to: device.outChannels) } }
        if bus == .A1 {
            masterA1DeviceName = device?.name ?? "Select A1 Master Device"
            engineSampleRate = device?.sampleRate ?? 48000.0
        }
        engine.assignOutputDevice(bus: bus, device: device)
        engineSampleRate = engine.engineSampleRate
        engineBufferSize = engine.bufferSize
        reportDeviceErrors()
        saveSettings()
    }

    // MARK: - Strip Controls

    public func setStripChannels(strip: StripID, offset: Int) {
        guard !isStartingAudio else { return }
        strips[strip]?.channelOffset = offset
        strips[strip]?.leftChannel = nil; strips[strip]?.rightChannel = nil
        engine.updateStripSettings(strip: strip) { $0.channelOffset = offset; $0.leftChannel = nil; $0.rightChannel = nil }
        let device = inputDevices.first { $0.uid == strips[strip]?.deviceUID }
        engine.assignInputDevice(strip: strip, device: device)
        reportDeviceErrors()
        saveSettings()
    }

    public func setBusChannels(bus: BusID, offset: Int) {
        guard !isStartingAudio else { return }
        buses[bus]?.channelOffset = offset
        buses[bus]?.leftChannel = nil; buses[bus]?.rightChannel = nil
        engine.updateBusSettings(bus: bus) { $0.channelOffset = offset; $0.leftChannel = nil; $0.rightChannel = nil }
        let device = outputDevices.first { $0.uid == buses[bus]?.deviceUID }
        engine.assignOutputDevice(bus: bus, device: device)
        saveSettings()
    }

    public func setStripChannel(strip: StripID, left: Bool, channel: Int) {
        guard !isStartingAudio, let device = inputDevices.first(where: { $0.uid == strips[strip]?.deviceUID }), channel >= 0, channel < device.inChannels else { return }
        if left { strips[strip]?.leftChannel = channel } else { strips[strip]?.rightChannel = channel }
        let settings = strips[strip]!
        engine.updateStripSettings(strip: strip) { $0.leftChannel = settings.leftChannel; $0.rightChannel = settings.rightChannel }
        engine.assignInputDevice(strip: strip, device: device)
        reportDeviceErrors()
        saveSettings()
    }

    public func setBusChannel(bus: BusID, left: Bool, channel: Int) {
        guard !isStartingAudio, let device = outputDevices.first(where: { $0.uid == buses[bus]?.deviceUID }), channel >= 0, channel < device.outChannels else { return }
        if left { buses[bus]?.leftChannel = channel } else { buses[bus]?.rightChannel = channel }
        let settings = buses[bus]!
        engine.updateBusSettings(bus: bus) { $0.leftChannel = settings.leftChannel; $0.rightChannel = settings.rightChannel }
        engine.assignOutputDevice(bus: bus, device: device)
        reportDeviceErrors()
        saveSettings()
    }

    public func setStripGain(strip: StripID, gainDB: Float) {
        strips[strip]?.gainDB = gainDB
        engine.updateStripSettings(strip: strip) { $0.gainDB = gainDB }
        saveSettings()
    }

    public func toggleStripMute(strip: StripID) {
        guard var s = strips[strip] else { return }
        s.isMuted.toggle()
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { $0.isMuted = s.isMuted }
        saveSettings()
    }

    public func toggleStripSolo(strip: StripID) {
        guard var s = strips[strip] else { return }
        s.isSolo.toggle()
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { $0.isSolo = s.isSolo }
        saveSettings()
    }

    public func toggleRouting(strip: StripID, bus: BusID) {
        guard var s = strips[strip] else { return }
        s.routing[bus].toggle()
        var candidate = strips; candidate[strip] = s
        guard !InternalBusRouting.hasCycle(candidate) else {
            audioError = L10n.text("内部バスへ戻す経路が循環するため、このルーティングは有効にできません。"); return
        }
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { $0.routing[bus] = s.routing[bus] }
        saveSettings()
    }

    func setInputPad(strip: StripID, mode: InputPadMode? = nil, state: PadState? = nil, smooth: Bool? = nil) {
        guard var s = strips[strip] else { return }
        if let mode { s.padMode = mode }
        if let smooth { s.pitchSmooth = smooth }
        if let state {
            switch s.padMode ?? .colorPan {
            case .colorPan: s.colorPad = state
            case .pan: s.pan = state.x
            case .modulation: s.padModulation = state
            case .pitch: s.padPitch = state
            case .formant: s.padFormant = state
            }
        }
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { let device = $0.deviceUID; $0 = s; $0.deviceUID = device }
        saveSettings()
    }

    public func setStripIntellipan(strip: StripID, x: Float, y: Float) {
        strips[strip]?.colorPad = PadState(x: x, y: y)
        engine.updateStripSettings(strip: strip) { $0.colorPad = PadState(x: x, y: y) }
        saveSettings()
    }

    public func setStripDynamics(strip: StripID, comp: Float? = nil, gate: Float? = nil) {
        guard var s = strips[strip] else { return }
        if let c = comp { s.dynamics.compKnob = c }
        if let g = gate { s.dynamics.gateKnob = g }
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { $0.dynamics = s.dynamics }
        saveSettings()
    }

    public func setStripEQ(strip: StripID, low: Float? = nil, mid: Float? = nil, high: Float? = nil) {
        guard var s = strips[strip] else { return }
        if let l = low { s.eq.lowGainDB = l }
        if let m = mid { s.eq.midGainDB = m }
        if let h = high { s.eq.highGainDB = h }
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { $0.eq = s.eq }
        saveSettings()
    }

    // MARK: - Bus Controls

    public func setBusGain(bus: BusID, gainDB: Float) {
        buses[bus]?.gainDB = gainDB
        engine.updateBusSettings(bus: bus) { $0.gainDB = gainDB }
        saveSettings()
    }

    public func toggleBusMute(bus: BusID) {
        guard var b = buses[bus] else { return }
        b.isMuted.toggle()
        buses[bus] = b
        engine.updateBusSettings(bus: bus) { $0.isMuted = b.isMuted }
        saveSettings()
    }

    public func toggleStripKaraoke(strip: StripID) {
        guard var s = strips[strip] else { return }
        s.isKaraoke.toggle()
        strips[strip] = s
        engine.updateStripSettings(strip: strip) { $0.isKaraoke = s.isKaraoke }
        saveSettings()
    }

    func setBusEQPosition(_ position: BusEQPosition) {
        engine.busProcessingOrder = position.order // Atomic: applies at the next block.
        busEQPosition = position; busProcessingOrder = position.order
        saveSettings()
    }

    func setBusProcessingOrder(_ order: [BusProcessingStage]) {
        guard BusProcessingStage.isValid(order) else { return }
        engine.busProcessingOrder = order
        busProcessingOrder = order
        saveSettings()
    }

    func setLimiterValues(bus: BusID, threshold: Float, ceiling: Float) {
        let safeCeiling = min(0, max(-24, ceiling.isFinite ? ceiling : 0))
        let safeThreshold = min(safeCeiling, max(-36, threshold.isFinite ? threshold : -0.91515))
        buses[bus]?.limiterThresholdDB = safeThreshold; buses[bus]?.limiterCeilingDB = safeCeiling
        engine.updateBusSettings(bus: bus) { $0.limiterThresholdDB = safeThreshold; $0.limiterCeilingDB = safeCeiling }
        saveSettings()
    }

    func setLimiterLookahead(bus: BusID, milliseconds: Double) {
        let value = milliseconds.isFinite ? min(20,max(0,milliseconds)) : 0
        buses[bus]?.limiterLookaheadMS = value
        engine.updateBusSettings(bus: bus) { $0.limiterLookaheadMS = value }
        saveSettings()
    }
    public func setBusLimiter(bus: BusID, enabled: Bool) {
        buses[bus]?.isLimiterEnabled = enabled
        engine.updateBusSettings(bus: bus) { $0.isLimiterEnabled = enabled }
        saveSettings()
    }

    public func setBusMode(bus: BusID, mode: BusMode) {
        buses[bus]?.mode = mode
        engine.updateBusSettings(bus: bus) { $0.mode = mode }
        saveSettings()
    }

    // MARK: - Bus EQ Controls (Left click toggle, Right click configure)

    public func toggleBusEQ(bus: BusID) {
        guard var b = buses[bus] else { return }
        b.isEQEnabled.toggle()
        b.eqConfig.isEnabled = b.isEQEnabled
        buses[bus] = b
        engine.updateBusSettings(bus: bus) {
            $0.isEQEnabled = b.isEQEnabled
            $0.eqConfig.isEnabled = b.isEQEnabled
        }
        saveSettings()
    }

    public func setBusEQConfig(bus: BusID, config: MasterEQConfig) {
        guard var b = buses[bus] else { return }
        b.eqConfig = config
        b.isEQEnabled = config.isEnabled
        buses[bus] = b
        engine.updateBusSettings(bus: bus) {
            $0.eqConfig = config
            $0.isEQEnabled = config.isEnabled
        }
        saveSettings()
    }

    // Interactive EQ preview avoids publishing the entire mixer or scheduling disk saves.
    // The editor commits through setBusEQConfig when the drag ends.
    func previewBusEQConfig(bus: BusID, config: MasterEQConfig) {
        engine.updateBusSettings(bus: bus) { $0.eqConfig = config }
    }
    /// Also overrides ON/OFF in the engine only (audition, compare); `buses` keeps the setting.
    func previewBusEQ(bus: BusID, config: MasterEQConfig, enabled: Bool) {
        engine.updateBusSettings(bus: bus) { $0.eqConfig = config; $0.isEQEnabled = enabled }
    }

    private func reportDeviceErrors() {
        if !engine.deviceErrors.isEmpty { audioError = engine.deviceErrors.joined(separator: "\n") }
    }

    public func restartAudioEngine() {
        guard !isStartingAudio else { return }
        rebuildAudioEngine(reason: "manual", resetPlugins: true, relaunchPlugins: true)
    }

    // MARK: - Meter & Transport Polling (Smooth 60 FPS)

    /// The tick that fetches levels for the meters also reclaims retired snapshots and notices
    /// the end of a recording or a file. Without a meter on screen (window hidden, minimised or
    /// covered, display asleep) only the latter is left, a few times a second while the
    /// recorder runs and once a second otherwise.
    private var meterTickRate: Double {
        if meterStore.isWatched { return meterRefreshRate }
        return recorderPlayer.isPlaying || recorderPlayer.isRecording ? 4 : 1
    }
    private func startMeterPolling() {
        meterTimer?.invalidate()
        let rate = meterTickRate
        currentMeterTickRate = rate
        engine.isMetering = meterStore.isWatched
        // The timer fires on the main run loop, so it can run its work in place
        // instead of scheduling a Task every frame.
        let timer = Timer(timeInterval: 1.0 / rate, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.engine.reclaimRetiredChains()
                if self.meterStore.isWatched, !UIPreview.isDemo { // The demo supplies its own levels.
                    // An unchanged frame (silence) is dropped by the store.
                    self.meterStore.frame = MixerMeterStore.Frame(
                        strips: Dictionary(uniqueKeysWithValues: StripID.allCases.map { ($0, self.engine.getStripMeter(strip: $0)) }),
                        buses: Dictionary(uniqueKeysWithValues: BusID.allCases.map { ($0, self.engine.getBusMeter(bus: $0)) }),
                        recorder: self.engine.getRecorderMeter())
                } else { self.engine.reclaimRetiredSettings() }
                // Update tape recorder/player time
                self.recorderPlayer.updatePlaybackTime()
                if self.meterTickRate != self.currentMeterTickRate { self.startMeterPolling() }
            }
        }
        timer.tolerance = meterStore.isWatched ? 0.1 / rate : 0.5 / rate
        RunLoop.main.add(timer, forMode: .common)
        self.meterTimer = timer
        // The first meter that appears gets its levels at once, not on the next slow tick.
        meterStore.watchedChanged = { [weak self] _ in
            guard let self, self.meterTimer != nil, !self.isShuttingDown else { return }
            self.startMeterPolling()
        }
    }
    private var currentMeterTickRate = 0.0

    /// True while any of this app's windows is at least partly on screen.
    private func anyWindowVisible() -> Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
    }

    public func saveStripEQPreset(strip: StripID, slot: Int) {
        guard (0..<3).contains(slot), let config = strips[strip]?.eq else { return }
        var presets = stripEQPresets[strip.rawValue] ?? [nil, nil, nil]
        while presets.count < 3 { presets.append(nil) }
        presets[slot] = config; stripEQPresets[strip.rawValue] = presets; saveSettings()
    }

    public func loadStripEQPreset(strip: StripID, slot: Int) {
        guard let presets = stripEQPresets[strip.rawValue], presets.indices.contains(slot), let config = presets[slot] else { return }
        strips[strip]?.eq = config
        engine.updateStripSettings(strip: strip) { $0.eq = config }
        saveSettings()
    }

    public func saveEQPreset(bus: BusID, slot: Int) {
        guard (0..<3).contains(slot), let config = buses[bus]?.eqConfig else { return }
        var presets = eqPresets[bus.rawValue] ?? [nil, nil, nil]
        while presets.count < 3 { presets.append(nil) }
        presets[slot] = config
        eqPresets[bus.rawValue] = presets
        saveSettings()
    }

    public func loadEQPreset(bus: BusID, slot: Int) {
        guard let presets = eqPresets[bus.rawValue], presets.indices.contains(slot), let config = presets[slot] else { return }
        setBusEQConfig(bus: bus, config: config)
    }

    // MARK: - Persistence

    private struct AppConfig: Codable {
        var strips: [Int: StripSettings]
        var buses: [Int: BusSettings]
        var inserts: [Int: [InsertConfig]]?
        var buffer: UInt32?
        var rate: Double?
        var meterRate: Double?
        var meterPoint: MeterPoint?
        var appTrims: [String: Float]?
        var latencyCompensation: Bool?
        var outputBusAlignment: Bool?
        var sidechainAlignment: Bool?
        var eqPresets: [Int: [MasterEQConfig?]]?
        var stripEQPresets: [Int: [EQ3Band?]]?
        var automaticDeviceRestart: Bool?
        var desktopControls: DesktopControlsPreferences?
        var busEQPosition: BusEQPosition?
        var busProcessingOrder: [BusProcessingStage]?
        var insertChainEnabled: [Int: Bool]?
        var midiMappings: [MIDIMapping]?
        var midiEnabled: Bool?
        var defaultBypassMode: InsertBypassMode?
        var chainBypassMode: InsertBypassMode?
        var automaticPluginRestart: Bool?
        var pluginsRestInSilence: Bool?
        var deviceChoices: DeviceChoices?
        var hardwareInputCount: Int?
        var physicalBusCount: Int?
        var virtualChannelCount: Int?
        var lowLatency: Bool?
        var lowLatencyFrames: UInt32?
        var lowLatencyDirectPlugins: Bool?
        var previousSystemOutputUID: String?
        var macroButtons: [MacroButton]?
        var scenes: [MixerScene]?
    }

    private var settingsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Audiomeeter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    func saveSettings() {
        guard !isUIPreview else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeSettings() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func writeSettings() {
        guard !isUIPreview else { return }
        var rawStrips: [Int: StripSettings] = [:]
        for (k, v) in strips { rawStrips[k.rawValue] = v }
        var rawBuses: [Int: BusSettings] = [:]
        for (k, v) in buses { rawBuses[k.rawValue] = v }

        let config = AppConfig(strips: rawStrips, buses: rawBuses, inserts: Dictionary(uniqueKeysWithValues: insertConfigs.map { ($0.key.id, $0.value) }), buffer: preferredBuffer, rate: preferredRate, meterRate: meterRefreshRate, appTrims: savedAppTrims, latencyCompensation: latencyCompensationEnabled, sidechainAlignment: sidechainAlignmentEnabled, eqPresets: eqPresets, stripEQPresets: stripEQPresets, automaticDeviceRestart: automaticDeviceRestart)
        var savedConfig = config
        savedConfig.busEQPosition = busEQPosition
        savedConfig.busProcessingOrder = busProcessingOrder
        savedConfig.outputBusAlignment = outputBusAlignmentEnabled
        savedConfig.desktopControls = desktopControls; savedConfig.insertChainEnabled = insertChainEnabled
        savedConfig.midiMappings = midiMappings; savedConfig.midiEnabled = midiEnabled
        savedConfig.defaultBypassMode = defaultBypassMode; savedConfig.chainBypassMode = chainBypassMode; savedConfig.automaticPluginRestart = automaticPluginRestart
        savedConfig.pluginsRestInSilence = pluginsRestInSilence; savedConfig.meterPoint = meterPoint
        savedConfig.deviceChoices = deviceChoices
        savedConfig.hardwareInputCount = hardwareInputCount; savedConfig.physicalBusCount = physicalBusCount
        savedConfig.virtualChannelCount = virtualChannelCount
        savedConfig.lowLatency = lowLatencyEnabled; savedConfig.lowLatencyFrames = lowLatencyFrames
        savedConfig.lowLatencyDirectPlugins = lowLatencyDirectPlugins
        savedConfig.macroButtons = macroButtons; savedConfig.scenes = scenes
        savedConfig.previousSystemOutputUID = previousSystemOutputUID
        if let data = try? JSONEncoder().encode(savedConfig) {
            try? data.write(to: settingsFileURL, options: .atomic)
        }
    }

    private func loadSettings() {
        guard let data = try? Data(contentsOf: settingsFileURL),
              let config = try? JSONDecoder().decode(AppConfig.self, from: data) else { return }

        busEQPosition = config.busEQPosition ?? BusEQPosition.migrated(config.busProcessingOrder)
        busProcessingOrder = busEQPosition.order; engine.busProcessingOrder = busEQPosition.order
        automaticDeviceRestart = config.automaticDeviceRestart ?? true
        desktopControls = config.desktopControls ?? DesktopControlsPreferences(); desktopControls.normalize()
        insertChainEnabled = config.insertChainEnabled ?? [:]
        midiMappings = Array((config.midiMappings ?? []).prefix(256)).map { var mapping = $0; mapping.normalize(); return mapping }
        midiEnabled = config.midiEnabled ?? true
        defaultBypassMode = config.defaultBypassMode ?? .latency
        chainBypassMode = config.chainBypassMode ?? .full
        automaticPluginRestart = config.automaticPluginRestart ?? true
        pluginsRestInSilence = config.pluginsRestInSilence ?? true
        let savedLayout = ChannelLayout(hardwareInputs: config.hardwareInputCount, physicalBuses: config.physicalBusCount, virtualChannels: config.virtualChannelCount)
        hardwareInputCount = savedLayout.hardwareInputs; physicalBusCount = savedLayout.physicalBuses; virtualChannelCount = savedLayout.virtualChannels
        macroButtons = Array((config.macroButtons ?? []).prefix(64))
        previousSystemOutputUID = config.previousSystemOutputUID
        scenes = Array((config.scenes ?? []).prefix(128))
        applyInsertChainBypass()
        eqPresets = config.eqPresets ?? [:]
        stripEQPresets = config.stripEQPresets ?? [:]
        latencyCompensationEnabled = config.latencyCompensation ?? true
        engine.latencyCompensationEnabled = latencyCompensationEnabled
        outputBusAlignmentEnabled = config.outputBusAlignment ?? latencyCompensationEnabled
        engine.outputBusAlignmentEnabled = outputBusAlignmentEnabled
        sidechainAlignmentEnabled = config.sidechainAlignment ?? true
        engine.sidechainAlignmentEnabled = sidechainAlignmentEnabled
        preferredBuffer = config.buffer
        preferredRate = config.rate
        lowLatencyFrames = Self.lowLatencySizes.contains(config.lowLatencyFrames ?? 64) ? config.lowLatencyFrames ?? 64 : 64
        lowLatencyEnabled = config.lowLatency ?? false
        lowLatencyDirectPlugins = config.lowLatencyDirectPlugins ?? false
        if !isUIPreview { configureLowLatency() }
        meterRefreshRate = [15.0, 30.0, 60.0].contains(config.meterRate ?? 30) ? (config.meterRate ?? 30) : 30
        deviceChoices = config.deviceChoices ?? DeviceChoices()
        meterPoint = config.meterPoint ?? .output; engine.meterPoint = meterPoint
        savedAppTrims = config.appTrims ?? [:]
        for (key, slots) in config.inserts ?? [:] {
            if let target = InsertTarget.from(key) { insertConfigs[target] = slots }
        }
        for (k, v) in config.strips {
            if let strip = StripID(rawValue: k) {
                strips[strip] = v
                // Hidden strips keep their saved device in the UI state only.
                let hidden = !savedLayout.contains(strip)
                engine.updateStripSettings(strip: strip) { $0 = v; if hidden { $0.deviceUID = nil } }
            }
        }
        for (k, v) in config.buses {
            if let bus = BusID(rawValue: k) {
                buses[bus] = v
                let hidden = !savedLayout.contains(bus)
                engine.updateBusSettings(bus: bus) { $0 = v; if hidden { $0.deviceUID = nil } }
            }
        }
    }
}

@MainActor
extension AppState {
    /// `frames` nil keeps the normal buffer (it is not in use while the low-latency mode is on).
    public func applyAudioSettings(rate: Double, frames: UInt32?, meters: Double) {
        guard !isStartingAudio else { return }
        guard !recorderPlayer.isRecording else { audioError = L10n.text("録音中はオーディオ設定を変更できません。"); return }
        do {
            try engine.configureClock(rate: rate, frames: frames)
            preferredRate = rate
            if let frames { preferredBuffer = frames }
            engineSampleRate = engine.engineSampleRate
            engineBufferSize = engine.bufferSize
            meterRefreshRate = meters
            meterTimer?.invalidate()
            startMeterPolling()
            saveSettings()
        } catch {
            engineSampleRate = engine.engineSampleRate
            engineBufferSize = engine.bufferSize
            audioError = error.localizedDescription
        }
    }

    /// Display only: the audio engine keeps running.
    func setMeterRefreshRate(_ rate: Double) {
        guard rate != meterRefreshRate else { return }
        meterRefreshRate = rate; meterTimer?.invalidate(); startMeterPolling(); saveSettings()
    }

    public func rescanDevices() { deviceManager.refreshDevices() }

    private func restoreInserts() {
        HostedInsert.removeStaleWorkerFiles()
        HostedInsert.setRestsInSilence(pluginsRestInSilence)
        guard pluginHostingAvailable else { return }
        var restored = engine.inserts
        for target in InsertTarget.all {
            for config in insertConfigs[target] ?? [] {
                do {
                    restored[target, default: []].append(try HostedInsert(config: config, rate: engine.engineSampleRate, block: engine.bufferSize, synchronous: engine.synchronousInserts))
                } catch { audioError = "\(config.name): \(error.localizedDescription)" }
            }
        }
        engine.inserts = restored
        updateInsertLatency()
    }

    func hostedInsert(_ target: InsertTarget, _ id: UUID) -> HostedInsert? { engine.inserts[target]?.first { $0.config.id == id } }

    // Chain edits publish a new snapshot to the running mixer; no device is stopped.
    public func addInsert(target: InsertTarget, position: InsertPosition, path: String, identifier: String? = nil) {
        guard !isStartingAudio else { return }
        guard pluginHostingAvailable else { audioError = L10n.text("VST3ホストが見つかりません。build_app.shでアプリをビルドしてください。"); return }
        do {
            var config = InsertConfig(path: path, name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, position: position)
            config.identifier = identifier
            let slot = try HostedInsert(config: config, rate: engine.engineSampleRate, block: engine.bufferSize, synchronous: engine.synchronousInserts)
            var chains = engine.inserts
            chains[target, default: []].append(slot)
            engine.inserts = chains
            insertConfigs[target, default: []].append(slot.snapshot())
        } catch { audioError = error.localizedDescription }
        updateInsertLatency()
        saveSettings()
    }

    public func editInsert(target: InsertTarget, id: UUID) {
        guard let slot = hostedInsert(target, id) else { return }
        slot.refresh()
        if !slot.status.isEmpty && !slot.isLoading { pluginRestartAttempts[id] = nil; restartInsert(target: target, id: id, showEditor: true); return }
        slot.showEditor()
    }

    /// Replaces a slot's worker with a fresh one (same settings and state) while audio runs.
    func restartInsert(target: InsertTarget, id: UUID, showEditor: Bool = false, editorRecoveries: Int = 0) {
        // Quitting: shutdown()'s own refreshPlugins() runs after the engine stopped, and a
        // crashed worker or a pending editor recovery there launched a new worker (and its
        // IPC) only to dispose it a moment later. Never start workers once quitting began.
        guard !isShuttingDown, let old = hostedInsert(target, id) else { return }
        old.refresh()
        do {
            let replacement = try HostedInsert(config: old.config, rate: engine.engineSampleRate, block: engine.bufferSize, synchronous: engine.synchronousInserts)
            engine.replaceInsert(old, with: replacement)
            pluginRestartCounts[id, default: 0] += 1
            if showEditor { replacement.showEditor(recoveries: editorRecoveries) }
        } catch {
            insertStatus[id] = error.localizedDescription
            // The old slot keeps its unanswered editor request; without this it still needs
            // recovery and every 1 s refresh tried (and failed) to launch a worker again.
            if showEditor { old.spendEditorRecovery(editorRecoveries) }
        }
        updateInsertLatency()
    }

    public func changeInsert(target: InsertTarget, id: UUID, remove: Bool = false, move: Int = 0, bypass: Bool? = nil) {
        guard !isStartingAudio else { return }
        if let bypass, !remove, move == 0 { setInsertBypass(target: target, id: id, mode: bypass ? defaultBypassMode : nil); return }
        guard var configs = insertConfigs[target], let index = configs.firstIndex(where: { $0.id == id }) else { return }
        var chains = engine.inserts
        if remove {
            configs.remove(at: index)
            chains[target]?.removeAll { $0.config.id == id }
            midiMappings.removeAll { $0.pluginInsertID == id }
        } else if move != 0 {
            let next = index + move
            guard configs.indices.contains(next), configs[next].position == configs[index].position else { return }
            configs.swapAt(index, next)
            chains[target]?.sort { a, b in (configs.firstIndex { $0.id == a.config.id } ?? 0) < (configs.firstIndex { $0.id == b.config.id } ?? 0) }
        }
        engine.inserts = chains
        insertConfigs[target] = configs
        updateInsertLatency()
        saveSettings()
    }

    /// nil = active. `.latency` keeps the worker and its PDC (the plugin's own VST3 bypass
    /// when it has one); `.full` removes the plugin and its latency from the path.
    func setInsertBypass(target: InsertTarget, id: UUID, mode: InsertBypassMode?) {
        guard let index = insertConfigs[target]?.firstIndex(where: { $0.id == id }) else { return }
        insertConfigs[target]?[index].bypassed = mode != nil
        if let mode { insertConfigs[target]?[index].bypassMode = mode }
        hostedInsert(target, id)?.setBypass(mode)
        updateInsertLatency(); saveSettings()
    }
    /// Click: toggle with the default bypass kind. Option-click: use the other kind.
    func toggleInsertBypass(target: InsertTarget, id: UUID, alternate: Bool) {
        guard let config = insertConfigs[target]?.first(where: { $0.id == id }) else { return }
        let wanted = alternate ? defaultBypassMode.other : defaultBypassMode
        setInsertBypass(target: target, id: id, mode: config.effectiveBypass == wanted ? nil : wanted)
    }
    func setInsertMIDIInput(target: InsertTarget, id: UUID, channel: Int?) {
        guard let index = insertConfigs[target]?.firstIndex(where: { $0.id == id }) else { return }
        insertConfigs[target]?[index].midiInput = channel
        hostedInsert(target, id)?.setMIDIInput(channel)
        saveSettings()
    }

    private func updateInsertLatency() {
        for target in InsertTarget.all {
            let latency = engine.insertLatency(target), compensation = engine.compensationSamples(target: target)
            if insertLatencies[target] != latency { insertLatencies[target] = latency }
            if routeCompensation[target] != compensation { routeCompensation[target] = compensation }
            for slot in engine.inserts[target] ?? [] {
                if insertAlignmentDelays[slot.config.id] != slot.alignmentDelaySamples { insertAlignmentDelays[slot.config.id] = slot.alignmentDelaySamples }
            }
        }
    }
    public func setInsertSidechain(target: InsertTarget, id: UUID, strip: StripID?, bus: BusID? = nil) {
        guard let slot = hostedInsert(target, id) else { return }
        slot.config.sidechain = strip; slot.config.sidechainBus = bus
        if let index = insertConfigs[target]?.firstIndex(where: { $0.id == id }) { insertConfigs[target]?[index].sidechain = strip; insertConfigs[target]?[index].sidechainBus = bus }
        engine.inserts = engine.inserts // Republish: the snapshot captures sidechain routing.
        saveSettings()
    }
    /// Para-out: send one of the plugin's part buses to a bus, or nowhere.
    ///
    /// Parts are pre-fader, so this is a send and not a diversion: the plugin's
    /// main output carries on down the strip it sits on. To hear only the parts
    /// at their destinations, turn the plugin's own mix faders down.
    public func setInsertPartRoute(target: InsertTarget, id: UUID, part: Int, destination: PartDestination?) {
        guard part >= 0, let slot = hostedInsert(target, id) else { return }
        let count = max(slot.partCount, part + 1)
        var routes = slot.config.partRoutes ?? []
        while routes.count < count { routes.append(nil) }
        routes[part] = destination
        // A send is an ordinary mixer edge; one that closes a loop cannot be rendered.
        var proposed = insertConfigs
        if let index = proposed[target]?.firstIndex(where: { $0.id == id }) { proposed[target]?[index].partRoutes = routes }
        guard destination == nil || MixerTopology.isAcyclic(MixerTopology.routingEdges(strips: strips, inserts: proposed.filter { insertChainIsEnabled($0.key) })) else {
            audioError = L10n.text("この送り先はループになるため選べません。"); return
        }
        slot.config.partRoutes = routes
        if let index = insertConfigs[target]?.firstIndex(where: { $0.id == id }) { insertConfigs[target]?[index].partRoutes = routes }
        engine.inserts = engine.inserts // Republish: the snapshot captures part routing.
        saveSettings()
    }
    public func retryInsert(target: InsertTarget, id: UUID) {
        pluginRestartAttempts[id] = nil
        restartInsert(target: target, id: id)
        refreshPlugins()
    }
    private func refreshPlugins() {
        var changed = false
        var restarts: [(InsertTarget, UUID, Bool, Int)] = []
        let now = Date()
        for target in InsertTarget.all {
            for slot in engine.inserts[target] ?? [] {
                let id = slot.config.id
                // The replacement inherits the spent recovery, so an editor that never
                // opens (blocked message thread, modal dialog) restarts the worker once
                // per open request instead of every five seconds forever.
                if slot.needsEditorRecovery { restarts.append((target, id, true, slot.editorRecoveryCount + 1)); continue }
                slot.refresh()
                // Automatic recovery for crashed or late workers: wait 2 s, and give up after 3
                // attempts until the plugin has run for a minute (or the user reloads it). One
                // that keeps crashing while loading would otherwise be relaunched forever.
                let code = slot.faultCode
                if automaticPluginRestart && (code == 2 || code == 3) {
                    let since = pluginFaultSince[id] ?? now
                    pluginFaultSince[id] = since
                    let attempts = pluginRestartAttempts[id] ?? 0
                    if now.timeIntervalSince(since) >= 2 && attempts < 3 {
                        pluginRestartAttempts[id] = attempts + 1; pluginFaultSince[id] = nil
                        restarts.append((target, id, false, 0))
                    }
                } else if code == 0 {
                    pluginFaultSince[id] = nil
                    if pluginRestartAttempts[id] != nil && slot.runningSeconds > 60 { pluginRestartAttempts[id] = nil }
                }
                let status = slot.status.isEmpty && slot.isStarving ? L10n.text("処理が間に合わず、原音を通しています。低遅延時のバッファを大きくしてください。") : slot.status
                if insertStatus[id] != status { insertStatus[id] = status }
                if insertSideChannels[id] != slot.sidechainChannels { insertSideChannels[id] = slot.sidechainChannels }
                let parts = (0..<slot.partCount).map { slot.partName($0) }
                if insertPartNames[id] != parts { insertPartNames[id] = parts }
                if insertHasBypassParameter[id] != slot.hasBypassParameter { insertHasBypassParameter[id] = slot.hasBypassParameter }
                if let index = insertConfigs[target]?.firstIndex(where: { $0.id == id }), insertConfigs[target]?[index] != slot.config {
                    insertConfigs[target]?[index] = slot.config; changed = true
                }
            }
        }
        for (target, id, editor, recoveries) in restarts { restartInsert(target: target, id: id, showEditor: editor, editorRecoveries: recoveries) }
        updateInsertLatency()
        if changed { saveSettings() }
    }

    public func capturePluginStates() { Task { @MainActor in await snapshotPlugins() } }
    public func snapshotPlugins() async {
        let slots = engine.inserts.values.flatMap { $0 }
        for slot in slots { slot.requestSnapshot() }
        for _ in 0..<10 {
            if slots.allSatisfy({ $0.snapshotReady }) { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        refreshPlugins(); saveWork?.cancel(); writeSettings()
    }
    public func setBusDelay(bus: BusID, milliseconds: Double) {
        guard milliseconds.isFinite else { return }
        let value = min(500, max(0, milliseconds))
        buses[bus]?.delayMilliseconds = value
        engine.updateBusSettings(bus: bus) { $0.delayMilliseconds = value }
        saveSettings()
    }
    public func compensationSamples(target: InsertTarget) -> Int {
        routeCompensation[target] ?? 0
    }

    public func shutdown() {
        isShuttingDown = true
        pendingWakeRebuild?.cancel()
        for observer in sleepObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        sleepObservers.removeAll()
        if isStartingAudio { saveWork?.cancel(); writeSettings(); return }
        engine.stop()
        recorderPlayer.stopRecording()
        refreshPlugins()
        saveWork?.cancel()
        writeSettings()
        meterTimer?.invalidate()
        appPollTimer?.invalidate()
        midiInput.stop()
        // States are saved above; release every worker's IPC instead of leaking it.
        for slot in engine.inserts.values.flatMap({ $0 }) { slot.shutdown() }
    }

    private func startAppPolling() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                // A tick queued before shutdown() runs after it, and a quit during startup still
                // starts this timer when startup completes: leave the slots alone once quitting.
                guard let self, !self.isShuttingDown else { return }
                self.pollAppVolumes(); self.refreshPlugins(); self.checkAudioRecovery()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        appPollTimer = timer
        pollAppVolumes()
    }

    private func pollAppVolumes() {
        guard !appQueryInFlight, !isShuttingDown else { return }
        appQueryInFlight = true
        let revision = appTrimRevision
        var requested: [StripID: (AudioDeviceID, String)] = [:]
        for strip in visibleStrips where strip.isVirtual {
            if let uid = strips[strip]?.deviceUID, let device = inputDevices.first(where: { $0.uid == uid }) {
                requested[strip] = (device.id, uid)
            }
        }
        var volumeDevices: [BusID: AudioObjectID] = [:]
        // The device volume bars are display-only. Their HAL queries (several IPC round
        // trips per bus, every second) are skipped while no window can show them; the
        // first poll after a window appears refreshes them.
        let showVolumes = anyWindowVisible()
        for bus in visibleBuses where bus.isPhysical && showVolumes {
            if let uid = buses[bus]?.deviceUID, let device = outputDevices.first(where: { $0.uid == uid }) { volumeDevices[bus] = device.id }
        }
        // HAL queries may wait on IPC. Never run these periodic reads on the UI thread.
        appQueryQueue.async { [weak self] in
            var volumes: [BusID: DeviceVolumeState] = [:]
            for (bus, id) in volumeDevices {
                volumes[bus] = DeviceVolumeState(deviceID: id, volume: AudioDeviceManager.shared.outputVolume(id: id), muted: AudioDeviceManager.shared.outputMuted(id: id))
            }
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var defaultID: AudioObjectID = 0, size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &defaultID)
            var values: [StripID: Result<[VMAppClient], Error>] = [:]
            for (strip, device) in requested { values[strip] = Result { try AppTrimTransport.read(device.0) } }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appQueryInFlight = false
                guard !self.isShuttingDown else { return }
                if showVolumes, Date().timeIntervalSince(self.lastDeviceVolumeEdit) > 1.5, self.busDeviceVolumes != volumes { self.busDeviceVolumes = volumes }
                if status == noErr, self.systemOutputDeviceID != defaultID { self.systemOutputDeviceID = defaultID }
                guard self.appTrimRevision == revision else { self.pollAppVolumes(); return }
                self.applyAppVolumes(defaultID: status == noErr ? defaultID : nil, values: values, requested: requested)
            }
        }
    }

    // MARK: macOS output device and device volume

    /// Output devices the Mac can play to (Audiomeeter's mixer-only B1-B3 returns excluded).
    var systemOutputChoices: [AudioDeviceInfo] {
        outputDevices.filter { !DedicatedDevice.returns.contains($0.uid) }
    }
    private var vaioPlaybackDevice: AudioDeviceInfo? {
        outputDevices.first { $0.uid == strips[.virtualVAIO]?.deviceUID }
            ?? outputDevices.first { DedicatedDevice.vaio.contains($0.uid) }
    }
    var systemOutputIsVAIO: Bool { systemOutputDeviceID != nil && systemOutputDeviceID == vaioPlaybackDevice?.id }

    func setSystemOutput(_ device: AudioDeviceInfo) {
        do {
            if let current = systemOutputDeviceID, current != vaioPlaybackDevice?.id, let uid = deviceManager.findDevice(byID: current)?.uid { previousSystemOutputUID = uid }
            try deviceManager.setDefaultOutputDevice(id: device.id)
            systemOutputDeviceID = device.id
            saveSettings()
        } catch { audioError = error.localizedDescription }
    }
    /// One tap: Mac output -> Audiomeeter VAIO, and a second tap returns to the previous device.
    func toggleSystemOutputVAIO() {
        if systemOutputIsVAIO {
            guard let previous = outputDevices.first(where: { $0.uid == previousSystemOutputUID }) ?? systemOutputChoices.first(where: { $0.id != vaioPlaybackDevice?.id && !DedicatedDevice.playback.contains($0.uid) }) else { return }
            setSystemOutput(previous)
        } else if let vaio = vaioPlaybackDevice {
            setSystemOutput(vaio)
        } else { audioError = L10n.text("VAIOに割り当てたAudiomeeterデバイスが見つかりません。") }
    }

    /// The macOS volume of the device assigned to a physical bus. It is applied after the
    /// mixer by the device/driver, so it trims everything Audiomeeter sends there.
    func setBusDeviceVolume(_ bus: BusID, _ value: Float) {
        guard let state = busDeviceVolumes[bus] else { return }
        lastDeviceVolumeEdit = Date()
        if deviceManager.setOutputVolume(id: state.deviceID, value) { busDeviceVolumes[bus]?.volume = min(1, max(0, value)) }
    }
    func toggleBusDeviceMute(_ bus: BusID) {
        guard let state = busDeviceVolumes[bus], let muted = state.muted else { return }
        lastDeviceVolumeEdit = Date()
        deviceManager.setOutputMuted(id: state.deviceID, !muted)
        busDeviceVolumes[bus]?.muted = !muted
    }

    private func applyAppVolumes(defaultID: AudioObjectID?, values: [StripID: Result<[VMAppClient], Error>], requested: [StripID: (AudioDeviceID, String)]) {
        if let defaultID {
            let uid = deviceManager.findDevice(byID: defaultID)?.uid
            let selected = DedicatedDevice.playbackStrip(uid).flatMap { layout.contains($0) ? $0 : nil }
            if systemOutputStrip != selected { systemOutputStrip = selected }
        }
        for strip in visibleStrips where strip.isVirtual {
            var items: [AppVolumeItem] = []
            var supported = false
            if let uid = strips[strip]?.deviceUID, let device = inputDevices.first(where: { $0.uid == uid }) {
                do {
                    // Discard results for a device that changed while IPC was in flight.
                    guard requested[strip]?.0 == device.id, requested[strip]?.1 == uid, let result = values[strip] else { continue }
                    let values = try result.get()
                    supported = true
                    if appTrimErrors[strip] != nil { appTrimErrors[strip] = nil }
                    var seen: Set<Int32> = []
                    for value in values where value.pid > 0 && value.pid != ProcessInfo.processInfo.processIdentifier {
                        guard seen.insert(value.pid).inserted else { continue }
                        let app = NSRunningApplication(processIdentifier: value.pid)
                        var gain = value.gain
                        if let bundle = app?.bundleIdentifier, let saved = savedAppTrims["\(strip.rawValue):\(bundle)"], abs(saved - gain) > 0.001 {
                            if AppTrimTransport.set(device.id, pid: value.pid, gain: saved) == noErr { gain = saved }
                        }
                        items.append(AppVolumeItem(pid: value.pid, name: app?.localizedName ?? "Process \(value.pid)", volume: gain))
                    }
                } catch { if appTrimErrors[strip] != error.localizedDescription { appTrimErrors[strip] = error.localizedDescription } }
            } else {
                let message = L10n.text("{0}にAudiomeeter専用デバイスを割り当ててください。", [strip.shortName])
                if appTrimErrors[strip] != message { appTrimErrors[strip] = message }
            }
            if appTrimSupported[strip] != supported { appTrimSupported[strip] = supported }
            items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if appVolumes[strip] ?? [] != items { appVolumes[strip] = items }
        }
    }

    public func setAppTrim(strip: StripID, pid: Int32, gain: Float) {
        guard let uid = strips[strip]?.deviceUID, let device = inputDevices.first(where: { $0.uid == uid }) else { return }
        let value = VMAppClient(pid: pid, gain: max(0, min(2, gain)))
        let status = AppTrimTransport.set(device.id, pid: pid, gain: value.gain)
        guard status == noErr else { audioError = L10n.text("アプリのトリム変更に失敗しました (OSStatus {0})。", [String(describing: status)]); return }
        appTrimRevision += 1
        if let index = appVolumes[strip]?.firstIndex(where: { $0.pid == pid }) { appVolumes[strip]?[index].volume = value.gain }
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
            savedAppTrims["\(strip.rawValue):\(bundle)"] = value.gain
            saveSettings()
        }
        pollAppVolumes()
    }
}

/// macOS output volume of a bus's device (nil fields: the device has no such control).
struct DeviceVolumeState: Equatable {
    var deviceID: AudioObjectID
    var volume: Float?
    var muted: Bool?
}
