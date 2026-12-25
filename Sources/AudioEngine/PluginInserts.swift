import AppKit
import Darwin
import VMNative

/// Where a para-out part is sent: an output bus, or an input strip, where it is
/// added to that strip's input and goes through its processing and routing.
public enum PartDestination: Codable, Hashable {
    case bus(BusID), strip(StripID)
    private enum CodingKeys: String, CodingKey { case bus, strip }
    public init(from decoder: Decoder) throws {
        // The first para-out builds stored a bare bus number.
        if let bus = try? decoder.singleValueContainer().decode(BusID.self) { self = .bus(bus); return }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let bus = try container.decodeIfPresent(BusID.self, forKey: .bus) { self = .bus(bus) }
        else { self = .strip(try container.decode(StripID.self, forKey: .strip)) }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bus(let bus): try container.encode(bus, forKey: .bus)
        case .strip(let strip): try container.encode(strip, forKey: .strip)
        }
    }
}

public struct InsertConfig: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var path: String
    public var name: String
    public var position: InsertPosition
    public var bypassed = false
    public var state = ""
    public var identifier: String? = nil
    public var sidechain: StripID? = nil
    public var sidechainBus: BusID? = nil
    public var savedLatency: Int? = nil
    /// nil on legacy settings, where a bypass was always a full bypass.
    public var bypassMode: InsertBypassMode? = nil
    /// MIDI input to the plugin: nil = off, 0 = all channels, 1...16 = one channel.
    public var midiInput: Int? = nil
    /// Para-out: where each of the plugin's part buses is sent, by part index.
    /// nil, or a nil element, means that part is not sent anywhere -- which is
    /// the behaviour of every insert that predates this, and of every plugin
    /// without part buses.
    public var partRoutes: [PartDestination?]? = nil
    func partRoute(_ index: Int) -> PartDestination? {
        guard let partRoutes, index >= 0, index < partRoutes.count else { return nil }
        return partRoutes[index]
    }
    var hasPartRoutes: Bool { partRoutes?.contains { $0 != nil } ?? false }
    var effectiveBypass: InsertBypassMode? { bypassed ? (bypassMode ?? .full) : nil }
    var isFullyBypassed: Bool { effectiveBypass == .full }
    var isSoftBypassed: Bool { effectiveBypass == .latency }
}

struct PluginParameterInfo: Codable, Identifiable, Equatable {
    var index: Int
    var name: String
    var value: Float
    var automatable: Bool?
    var id: Int { index }
}

/// Forwards controller MIDI from the CoreMIDI thread straight into worker rings.
/// Registration is locked; this is not the audio thread, and workers drain lock-free.
final class MIDIPluginRouter: @unchecked Sendable {
    static let shared = MIDIPluginRouter()
    private var lock = os_unfair_lock()
    private var routes: [ObjectIdentifier: (handle: UnsafeMutableRawPointer, channel: Int)] = [:]
    func register(_ owner: AnyObject, handle: UnsafeMutableRawPointer, channel: Int) {
        os_unfair_lock_lock(&lock); routes[ObjectIdentifier(owner)] = (handle, channel); os_unfair_lock_unlock(&lock)
    }
    func unregister(_ owner: AnyObject) {
        os_unfair_lock_lock(&lock); routes[ObjectIdentifier(owner)] = nil; os_unfair_lock_unlock(&lock)
    }
    /// One MIDI 1.0 channel-voice message (status, data1, data2).
    func forward(status: UInt8, data1: UInt8, data2: UInt8) {
        guard status >= 0x80, status < 0xF0 else { return }
        let message = UInt32(status) | UInt32(data1) << 8 | UInt32(data2) << 16
        let channel = Int(status & 0x0F) + 1
        os_unfair_lock_lock(&lock)
        for route in routes.values where route.channel == 0 || route.channel == channel { _ = vmw_midi_push(route.handle, message) }
        os_unfair_lock_unlock(&lock)
    }
    var isEmpty: Bool { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return routes.isEmpty }
}

/// Problems with a plugin bundle that can be named without loading it.
enum PluginBundle {
    static func problem(_ path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return L10n.text("プラグインが見つかりません（移動または削除されています）: {0}", [path]) }
        guard let executable = Bundle(url: URL(fileURLWithPath: path))?.executableURL else { return L10n.text("macOS用のVST3プラグインではありません。") }
        // Read from the file every time: Bundle caches by path, and the user may have just
        // replaced an Intel build with a universal one.
        guard let architectures = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber], !architectures.isEmpty else { return nil }
        guard architectures.contains(where: { $0.intValue == NSBundleExecutableArchitectureARM64 }) else {
            return L10n.text("Apple Silicon（arm64）に対応していないプラグインです。Intel専用版は読み込めません。")
        }
        return nil
    }
    /// The worker's "<code>:<detail>" as text for the user.
    static func describe(_ error: String) -> String {
        let parts = error.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let detail = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        switch parts[0] {
        case "instrument": return L10n.text("楽器プラグインのため、エフェクトとして挿入できません。")
        case "missing": return L10n.text("このプラグインはファイルの中に見つかりません。更新で入れ替わった可能性があるため、一覧から選び直してください。")
        case "layout": return L10n.text("モノラル／ステレオの入出力に対応していないプラグインです。")
        case "latency": return L10n.text("プラグインの遅延が対応範囲を超えています（{0}サンプル）", [detail])
        case "load" where !detail.isEmpty: return L10n.text("プラグインを読み込めませんでした") + ": " + detail
        case "load", "create", "ipc": return L10n.text("プラグインを読み込めませんでした")
        default: return error
        }
    }
}

/// Each instance owns a disposable worker process. The mixer never calls plugin code.
/// Routing fields (position, sidechain) are captured by InsertChainSnapshot; changing
/// them publishes a new snapshot instead of mutating a slot the callback is using.
final class HostedInsert {
    var config: InsertConfig
    // 0 active, 1 soft (latency-preserving) bypass, 2 full bypass. Atomic: changes while audio runs.
    private let bypassCounter = vm_counter_create()!
    var fullyBypassed: Bool { vm_counter_load(bypassCounter) == 2 }
    /// Legacy name used by tests and latency accounting: true only for a full bypass.
    var bypassed: Bool { fullyBypassed }
    func setBypass(_ mode: InsertBypassMode?) {
        config.bypassed = mode != nil; config.bypassMode = mode
        applyBypass()
    }
    func setBypassed(_ value: Bool) { setBypass(value ? (config.bypassMode ?? .full) : nil) }
    /// Soft bypass imposed by the whole chain being switched off in soft mode. It is
    /// not part of the saved config, so the insert's own bypass setting survives.
    var chainSoftBypass = false { didSet { if chainSoftBypass != oldValue { applyBypass() } } }
    private func applyBypass() {
        let own = config.effectiveBypass
        let state: UInt64 = own == .full ? 2 : (own == .latency || chainSoftBypass) ? 1 : 0
        vm_counter_store(bypassCounter, state)
        if let handle { vmw_set_soft_bypass(handle, state == 1 ? 1 : 0) }
    }
    func updateControls() { applyBypass(); applyMIDIRoute() }
    func setMIDIInput(_ channel: Int?) { config.midiInput = channel.map { min(16, max(0, $0)) }; applyMIDIRoute() }
    private func applyMIDIRoute() {
        if let handle, let channel = config.midiInput { MIDIPluginRouter.shared.register(self, handle: handle, channel: channel) }
        else { MIDIPluginRouter.shared.unregister(self) }
    }
    // Render-callback only: set while the slot is skipped, consumed by the next process call.
    private var idle = false
    func markIdle() { idle = true }
    private var handle: UnsafeMutableRawPointer!
    private var worker: Process?
    private var directory: URL!
    private var semaphore = ""
    private var started = Date()
    private var readySince: Date?
    /// A load is only given up after this long, and never while the plugin shows a window.
    /// Large sample sets, licence checks and a session full of plugins starting at once take
    /// far longer than the 15 s that used to kill (and endlessly relaunch) a healthy worker.
    static var loadLimit: TimeInterval = 180
    private static let slowLoad: TimeInterval = 15
    private var loadNote: String?
    private let sideDelay = StereoDelayLine()
    private let mainDelay = StereoDelayLine()
    private let alignmentCounter = vm_counter_create()!
    var alignmentDelaySamples: Int { Int(vm_counter_load(alignmentCounter)) }
    private let sideBuffer = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    /// Para-out parts for the block just rendered: VMW_MAX_PARTS stereo blocks
    /// back to back. Only filled when something is actually routed, so an
    /// ordinary insert pays nothing for this.
    private let partBuffer = UnsafeMutablePointer<Float>.allocate(capacity: Int(VMW_MAX_PARTS) * 8192)
    private var partsWanted = false
    private var faultMessage: String?
    private var rate: Double = 48000
    private var block: UInt32 = 256
    /// The mixer waits for this worker inside the same block, so the transport adds no delay.
    /// Change it only while nothing is processing (stopped IO, or a slot not yet published).
    private(set) var synchronous = false
    static var synchronousAvailable: Bool { vmw_synchronous_available() != 0 }
    func setSynchronous(_ value: Bool) {
        let value = value && Self.synchronousAvailable
        guard value != synchronous else { return }
        synchronous = value
        if let handle { vmw_set_synchronous(handle, value ? 1 : 0) }
        reset()
    }
    /// Delay of the hand-over to the worker, on top of the plugin's own latency.
    private var transportLatency: Int { synchronous ? 0 : Int(block) }
    private var snapshotToken: UInt64 = 0
    private var editorToken: UInt64 = 0
    private var editorRequested: Date?
    private var editorRecoveries = 0
    private(set) var parameters: [PluginParameterInfo] = []
    private var parametersLoaded = false
    var needsEditorRecovery: Bool {
        // Counted from when the plugin became ready: an editor asked for during a long load
        // is answered right after it, and is not a blocked worker.
        guard let handle, vmw_ready(handle) == 1, let editorRequested, let readySince else { return false }
        return editorRecoveries < 1 && vmw_editor_ack(handle) < editorToken && Date().timeIntervalSince(max(editorRequested, readySince)) > 5
    }
    /// Editor recoveries already spent on this open request (carried to the replacement).
    var editorRecoveryCount: Int { editorRecoveries }
    /// Marks a recovery attempt as spent without asking for the editor again: the
    /// replacement worker could not be launched, and this slot stays in the chain.
    func spendEditorRecovery(_ recoveries: Int) { editorRecoveries = max(editorRecoveries, recoveries) }
    private func requestEditor() {
        if let handle { editorToken = vmw_editor(handle); editorRequested = Date() }
    }

    init(config: InsertConfig, rate: Double, block: UInt32, synchronous: Bool = false) throws {
        self.config = config
        self.synchronous = synchronous && Self.synchronousAvailable
        sideBuffer.initialize(repeating: 0, count: 8192)
        partBuffer.initialize(repeating: 0, count: Int(VMW_MAX_PARTS) * 8192)
        // Every stored property is initialized by now, so a throw releases `self` and
        // runs deinit, which disposes the IPC and frees the buffers and counters.
        // Freeing them here as well was a double free on every failed launch.
        try launch(rate: rate, block: block)
        updateControls()
    }
    deinit { dispose(); sideBuffer.deallocate(); partBuffer.deallocate(); vm_counter_destroy(alignmentCounter); vm_counter_destroy(bypassCounter) }
    private func launch(rate: Double, block: UInt32) throws {
        self.rate = rate; self.block = block; faultMessage = nil; started = Date(); readySince = nil; loadNote = nil; parametersLoaded = false; metadataStamp = nil
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("audiomeeter-worker-\(token)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        semaphore = "/vmw-" + token.prefix(20)
        handle = vmw_open(directory.appendingPathComponent("audio").path, semaphore, Int32(block), rate)
        guard handle != nil else { throw AudioConfigurationError.message(L10n.text("プラグインIPCを作成できませんでした。")) }
        vmw_seed_latency(handle, Int32(config.savedLatency ?? 0))
        vmw_set_synchronous(handle, synchronous ? 1 : 0)
        // The slot stays in the chain with its latency and settings, says why, and can be reloaded.
        if let problem = PluginBundle.problem(config.path) { faultMessage = problem; vmw_set_fault(handle, 1); applyBypass(); applyMIDIRoute(); return }
        let settings: [String: Any] = ["path": config.path, "identifier": config.identifier ?? "", "state": config.state,
            "rate": rate, "shared": directory.appendingPathComponent("audio").path, "semaphore": semaphore,
            "metadata": directory.appendingPathComponent("metadata.json").path, "parentPID": ProcessInfo.processInfo.processIdentifier]
        let file = directory.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: settings).write(to: file, options: .atomic)
        let process = Process(); process.executableURL = PluginRuntime.workerURL
        var environment = ProcessInfo.processInfo.environment
        environment["AUDIOMEETER_LANGUAGE"] = LocalizationStore.shared.language
        process.environment = environment
        process.arguments = [file.path]; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        do { try process.run(); worker = process }
        catch { dispose(); throw error }
        applyBypass(); applyMIDIRoute()
    }
    private func dispose() {
        editorRequested = nil; editorToken = 0
        MIDIPluginRouter.shared.unregister(self) // Before the shared memory goes away.
        if let process = worker, process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now()+0.2) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        }
        worker = nil
        if let handle { vmw_close(handle); self.handle = nil }
        if !semaphore.isEmpty { sem_unlink(semaphore); semaphore = "" }
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
    /// App quit: stops the worker and removes its shared memory, semaphore and directory
    /// now. Quitting never ran deinit, so every quit left them behind (about 1 MB of
    /// temporary files and one named semaphore per insert). Engine stopped only.
    func shutdown() { dispose() }
    /// Removes worker IPC left by an Audiomeeter process that no longer exists (a crash,
    /// a forced quit, or builds before `shutdown()`). Directories whose owner is still
    /// alive, or cannot be identified, are left alone.
    static func removeStaleWorkerFiles() {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory
        guard let names = try? manager.contentsOfDirectory(atPath: temporary.path) else { return }
        let own = ProcessInfo.processInfo.processIdentifier
        for name in names where name.hasPrefix("audiomeeter-worker-") {
            let directory = temporary.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let owner = (settings["parentPID"] as? NSNumber)?.int32Value, owner > 0, owner != own,
                  kill(owner, 0) != 0, errno == ESRCH else { continue }
            if let semaphore = settings["semaphore"] as? String, semaphore.hasPrefix("/vmw-") { sem_unlink(semaphore) }
            try? manager.removeItem(at: directory)
        }
    }
    var workerProcessID: Int32? { worker?.processIdentifier }
    var latency: Int { handle == nil ? transportLatency : max(transportLatency, Int(vmw_latency(handle))) }
    var sidechainChannels: Int { handle == nil ? 0 : Int(vmw_side_channels(handle)) }
    /// Para-out buses this plugin publishes; 0 for an ordinary effect.
    var partCount: Int { handle == nil ? 0 : Int(vmw_part_count(handle)) }
    /// The plugin's own name for a part bus, e.g. "Vocals".
    func partName(_ index: Int) -> String {
        guard let handle, index >= 0, index < partCount else { return "" }
        var buffer = [CChar](repeating: 0, count: 64)
        vmw_part_name(handle, Int32(index), &buffer, 64)
        let name = String(cString: buffer)
        return name.isEmpty ? L10n.text("パート") + " \(index + 1)" : name
    }
    /// Read-only view of one part of the block just processed.
    func partPointer(_ index: Int, frames: Int) -> UnsafeMutablePointer<Float>? {
        guard partsWanted, index >= 0, index < Int(VMW_MAX_PARTS) else { return nil }
        return partBuffer.advanced(by: index * frames * 2)
    }
    var lateBlocks: UInt64 { handle == nil ? 0 : vmw_late(handle) }
    var renderMicros: Double { handle == nil ? 0 : Double(vmw_render_micros(handle)) }
    /// Input and output have been silent for so long that the plugin is only run now and then.
    var isResting: Bool { handle != nil && vmw_resting(handle) != 0 && faultCode == 0 }
    /// Lets all plugins rest in silence, after this long. Reverbs and echoes that report their length get that on top.
    static func setRestsInSilence(_ enabled: Bool) { vmw_set_rest_seconds(enabled ? 10 : 0) }
    var hasBypassParameter: Bool { handle != nil && vmw_has_bypass_parameter(handle) != 0 }
    /// Fault reason from the transport: 0 none, 1 load failure, 2 crash, 3 late/timeout, 4 bad latency.
    var faultCode: Int { handle == nil ? 1 : Int(vmw_fault(handle)) }
    var isLoading: Bool { handle != nil && vmw_ready(handle) == 0 && vmw_fault(handle) == 0 }
    /// How long the plugin has been running since it finished loading.
    var runningSeconds: TimeInterval { faultCode == 0 ? readySince.map { Date().timeIntervalSince($0) } ?? 0 : 0 }
    var isLoaded: Bool { handle != nil && vmw_ready(handle) == 1 }
    var status: String {
        if let faultMessage { return faultMessage }
        guard handle != nil else { return L10n.text("ワーカーを起動できませんでした") }
        if vmw_fault(handle) == 4 { return L10n.text("プラグインの遅延が対応範囲を超えています（{0}サンプル）", [String(Int(vmw_latency(handle)) - transportLatency)]) }
        if vmw_fault(handle) != 0 { return L10n.text("処理が間に合いません。遅延を保ってバイパス中") }
        return vmw_ready(handle) == 0 ? loadNote ?? L10n.text("読込中…") : ""
    }
    /// The plugin runs, but its results keep arriving after the block they belong to.
    var isStarving: Bool { handle != nil && vmw_starving(handle) != 0 && faultCode == 0 && isLoaded }
    /// Modification stamp of the last metadata.json parsed. The worker rewrites it only on
    /// snapshots, so re-reading and re-parsing a possibly large plugin state every second
    /// (this runs once per second per insert) is skipped while it is unchanged.
    private var metadataStamp: MetadataStamp?
    private struct MetadataStamp: Equatable { var seconds: Int, nanoseconds: Int, size: off_t, node: ino_t }
    func refresh() {
        guard let handle else { return }
        let metadataURL = directory.appendingPathComponent("metadata.json")
        var file = stat()
        let found = stat(metadataURL.path, &file) == 0
        let stamp = found ? MetadataStamp(seconds: file.st_mtimespec.tv_sec, nanoseconds: file.st_mtimespec.tv_nsec, size: file.st_size, node: file.st_ino) : nil
        if stamp == nil || stamp != metadataStamp,
           let data = try? Data(contentsOf: metadataURL),
           let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            metadataStamp = stamp
            if let name = metadata["name"] as? String { config.name = name }
            // Remembers which class of the file was loaded: the next launch goes straight to it.
            if let identifier = metadata["identifier"] as? String, !identifier.isEmpty { config.identifier = identifier }
            if let state = metadata["state"] as? String { config.state = state }
            if let error = metadata["error"] as? String { faultMessage = PluginBundle.describe(error); vmw_set_fault(handle, 1) }
        }
        let ready = vmw_ready(handle)
        if ready == 1 && readySince == nil { readySince = Date() }
        if !parametersLoaded, ready == 1,
           let data = try? Data(contentsOf: directory.appendingPathComponent("parameters.json")),
           let list = try? JSONDecoder().decode([PluginParameterInfo].self, from: data) {
            parameters = list; parametersLoaded = true
        }
        // The first fault is the reason. The worker ends after every one of them (by itself
        // or killed below), which must not turn a load failure or a missed deadline into a
        // "crash": a crash is restarted automatically, a plugin that cannot load is not.
        if vmw_fault(handle) == 0 {
            if ready == 2 { faultMessage = L10n.text("プラグインを読み込めませんでした"); vmw_set_fault(handle, 1) }
            else if let worker, !worker.isRunning {
                faultMessage = ready == 0 ? L10n.text("読込中にプラグインが終了しました") : L10n.text("プラグインが終了しました（遅延を保ってバイパス中）")
                vmw_set_fault(handle, 2)
            } else if ready == 0 { checkSlowLoad(handle) }
        }
        if vmw_fault(handle) != 0, let worker, worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
        config.savedLatency = max(0, latency - transportLatency)
    }
    private func checkSlowLoad(_ handle: UnsafeMutableRawPointer) {
        let elapsed = Date().timeIntervalSince(started)
        guard elapsed > min(Self.slowLoad, Self.loadLimit) else { return }
        if workerShowsWindow { loadNote = L10n.text("プラグインが画面を表示して応答を待っています。編集ボタンで前面に出せます。") }
        else if elapsed > Self.loadLimit { faultMessage = L10n.text("プラグインの読込がタイムアウトしました"); vmw_set_fault(handle, 1) }
        else { loadNote = L10n.text("読込に時間がかかっています…") }
    }
    /// A licence or error dialog, for example. Owner and layer need no screen permission.
    private var workerShowsWindow: Bool {
        guard let pid = worker?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
    }
    /// Sends a normalized (0...1) parameter value to the plugin (main thread).
    func setParameter(_ index: Int, _ value: Float) {
        guard let handle, index >= 0 else { return }
        let clamped = min(1, max(0, value))
        if vmw_parameter_push(handle, UInt32(index), clamped) != 0, let position = parameters.firstIndex(where: { $0.index == index }) {
            parameters[position].value = clamped
        }
    }
    func parameterValue(_ index: Int) -> Float? { parameters.first { $0.index == index }?.value }
    /// Index of the parameter last changed in the plugin's own editor, with a change serial.
    func lastTouchedParameter() -> (index: Int, serial: UInt32)? {
        guard let handle else { return nil }
        var serial: UInt32 = 0
        let index = vmw_touched(handle, &serial)
        return serial == 0 ? nil : (Int(index), serial)
    }
    func needsRelaunch(rate: Double, block: UInt32) -> Bool { self.rate != rate || self.block != block }
    func prepare(rate: Double, block: UInt32) {
        if !needsRelaunch(rate: rate, block: block) { reset(); return }
        refresh(); dispose()
        do { try launch(rate: rate, block: block) } catch { faultMessage = error.localizedDescription }
        reset()
    }
    /// In-place relaunch. Only with the slot outside the render path (stopped IO or tests);
    /// the running mixer replaces the whole slot instead (AudiomeeterEngine.replaceInsert).
    func retry() { refresh(); dispose(); do { try launch(rate: rate, block: block) } catch { faultMessage = error.localizedDescription }; reset() }
    func reset() { if let handle { vmw_reset(handle) }; sideDelay.reset(); mainDelay.reset(); vm_counter_store(alignmentCounter, 0); idle = false; partsWanted = false }
    func process(_ buffer: UnsafeMutablePointer<Float>, sidechain: UnsafeMutablePointer<Float>?, upstreamLatency: Int, frames: Int, mainDelaySamples: Int = 0, sideDelaySamples: Int? = nil, wantParts: Bool = false, deadline: UInt64 = 0) {
        guard let handle else { partsWanted = false; return }
        partsWanted = wantParts && frames * 2 * Int(VMW_MAX_PARTS) <= Int(VMW_MAX_PARTS) * 8192
        if idle {
            // Resuming after bypass: drop the stale wet block and pre-pause dry history.
            idle = false; vmw_resync(handle); sideDelay.reset(); mainDelay.reset()
        }
        if let sidechain {
            sideBuffer.update(from: sidechain, count: frames*2)
        } else { sideBuffer.update(repeating: 0, count: frames*2) }
        sideDelay.process(sideBuffer, frames: frames, delay: sideDelaySamples ?? upstreamLatency)
        mainDelay.process(buffer, frames: frames, delay: mainDelaySamples)
        vm_counter_store(alignmentCounter, UInt64(max(0, mainDelaySamples)))
        if synchronous { vmw_process_synchronous(handle, buffer, sideBuffer, partsWanted ? partBuffer : nil, Int32(frames), deadline) }
        else if partsWanted { vmw_process_parts(handle, buffer, sideBuffer, partBuffer, Int32(frames)) }
        else { vmw_process(handle, buffer, sideBuffer, Int32(frames)) }
    }
    /// `recoveries` > 0 when this worker replaces one whose editor never acknowledged
    /// the request; a user's own open passes 0 and may be recovered once again.
    func showEditor(recoveries: Int = 0) {
        editorRecoveries = recoveries; requestEditor()
        // Still loading: the worker cannot answer, but a dialog it is waiting in can be raised.
        if isLoading, workerShowsWindow, let pid = worker?.processIdentifier { NSRunningApplication(processIdentifier: pid)?.activate() }
    }
    /// Asks the plugin to clear its internal buffers before its next block (stream restart).
    func requestPluginReset() { if let handle { vmw_plugin_reset(handle) } }
    /// After a stream restart, missed deadlines for `seconds` do not fault the worker (IO stopped).
    func armLatenessGrace(seconds: Double) { if let handle { vmw_arm_grace(handle, seconds) } }
    func requestSnapshot() { if let handle { snapshotToken = vmw_snapshot(handle) } }
    var snapshotReady: Bool { handle == nil || vmw_snapshot_ack(handle) >= snapshotToken || vmw_fault(handle) != 0 }
    func snapshot() -> InsertConfig { refresh(); return config }
}

@MainActor
final class PluginRuntime {
    static let shared = PluginRuntime()
    let available: Bool
    nonisolated private static let workerPath = "AMPluginWorker.app/Contents/MacOS/AMPluginWorker"
    nonisolated static var workerURL: URL {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(workerPath)")
        if FileManager.default.isExecutableFile(atPath: helper.path) { return helper }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/plugin-host/\(workerPath)")
    }
    // The mixer itself never loads plugin or JUCE code: workers scan and run everything.
    private init() { available = FileManager.default.isExecutableFile(atPath: Self.workerURL.path) }
}
