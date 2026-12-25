import Foundation

struct BusAnalysisModules: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let vu = BusAnalysisModules(rawValue: 1)
    static let levels = BusAnalysisModules(rawValue: 2)
    static let loudness = BusAnalysisModules(rawValue: 4)
    static let stereo = BusAnalysisModules(rawValue: 8)
    static let spectrum = BusAnalysisModules(rawValue: 16)
    static let music = BusAnalysisModules(rawValue: 32)
    static let all: BusAnalysisModules = [.vu, .levels, .loudness, .stereo, .spectrum, .music]
}

struct SpectrumModuleConfiguration: Equatable, Sendable {
    /// 2048, 4096, 8192 or 16384.
    var size = 4096
    var window = SpectrumWindow.hann
    var averageSeconds: Float = 0.3
    var slope: Float = 3.0103
    var smoothing: Float = 1.0 / 6
}

struct BusAnalysisConfiguration: Equatable, Sendable {
    var modules: BusAnalysisModules = .vu
    /// Frames published per second (1...120). Never changes what the meters read.
    var framesPerSecond = 30
    var vu = VUConfiguration()
    var levels = ScaledMeterConfiguration()
    var loudness = LoudnessConfiguration()
    var stereo = StereoImageConfiguration()
    var spectrum = SpectrumModuleConfiguration()
}

/// One immutable set of readings. Modules that were not requested are nil.
/// (Unchecked only because the public BusID enum does not declare Sendable.)
struct BusAnalysisFrame: Equatable, @unchecked Sendable {
    var bus: BusID
    /// Counts published frames. A frame equal to the previous one is not published at all.
    var sequence: UInt64 = 0
    var sampleRate = 0.0
    /// false while the engine delivers nothing for this bus (stopped or restarting); needles fall to rest.
    var isReceiving = false
    /// Audio lost to the analysis since the session started. Above 0, integrated loudness has gaps.
    var droppedFrames: UInt64 = 0
    var vu: VUReading?
    var levels: ScaledMeterReading?
    var loudness: LoudnessReading?
    var stereo: StereoImageReading?
    /// 256 values in dB on a logarithmic 20 Hz–20 kHz axis, as SpectrumFFT.display returns them.
    var spectrum: [Float]?
    var music: MusicReading?
}

/// Runs the requested modules over consecutive blocks. Synchronous, without queue or timer,
/// not thread safe: BusAnalyzer owns one per session on its queue, tests drive it directly.
final class BusAnalysisProcessor {
    private(set) var configuration: BusAnalysisConfiguration
    private(set) var sampleRate: Double
    private var vu: VUMeter?
    private var levels: ScaledMeter?
    private var loudness: LoudnessMeter?
    private var stereo: StereoImageAnalyzer?
    private var spectrum: SpectrumTracker?
    private var music: MusicAnalyzer?
    private lazy var ownBlock = AnalysisBlock()

    init(configuration: BusAnalysisConfiguration, sampleRate: Double) {
        self.configuration = configuration
        self.sampleRate = sampleRate
        apply(configuration)
    }

    /// Modules that stay requested keep their state: moving the PAD neither drops the needle
    /// nor restarts integrated loudness.
    func apply(_ new: BusAnalysisConfiguration) {
        configuration = new
        func update<Module>(_ module: inout Module?, _ kind: BusAnalysisModules, make: () -> Module, change: (Module) -> Void) {
            guard new.modules.contains(kind) else { module = nil; return }
            if let module { change(module) } else { module = make() }
        }
        update(&vu, .vu, make: { VUMeter(configuration: new.vu, sampleRate: sampleRate) }, change: { $0.configuration = new.vu })
        update(&levels, .levels, make: { ScaledMeter(configuration: new.levels, sampleRate: sampleRate) }, change: { $0.configuration = new.levels })
        update(&loudness, .loudness, make: { LoudnessMeter(configuration: new.loudness, sampleRate: sampleRate) }, change: { $0.configuration = new.loudness })
        update(&stereo, .stereo, make: { StereoImageAnalyzer(configuration: new.stereo, sampleRate: sampleRate) }, change: { $0.configuration = new.stereo })
        update(&music, .music, make: { MusicAnalyzer(sampleRate: sampleRate) }, change: { _ in })
        if spectrum?.configuration != new.spectrum || !new.modules.contains(.spectrum) {
            spectrum = new.modules.contains(.spectrum) ? SpectrumTracker(configuration: new.spectrum) : nil
        }
    }

    /// New clock, or a gap in the audio. Filters and windows restart, needles and measurements stay.
    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        vu?.prepare(sampleRate: sampleRate)
        levels?.prepare(sampleRate: sampleRate)
        loudness?.prepare(sampleRate: sampleRate)
        stereo?.prepare(sampleRate: sampleRate)
        spectrum?.reset()
        music?.prepare(sampleRate: sampleRate)
    }

    func process(_ block: AnalysisBlock) {
        vu?.process(left: block.left, right: block.right, frames: block.frames)
        levels?.process(left: block.left, right: block.right, frames: block.frames)
        loudness?.process(left: block.left, right: block.right, frames: block.frames)
        stereo?.process(left: block.left, right: block.right, frames: block.frames)
        spectrum?.append(block.interleaved, frames: block.frames)
        music?.process(left: block.left, right: block.right, frames: block.frames)
    }
    /// Any amount of interleaved stereo audio, NaN and Inf included.
    func process(interleaved: UnsafePointer<Float>, frames: Int) {
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, ownBlock.capacity)
            ownBlock.interleaved.update(from: interleaved + offset * 2, count: count * 2)
            ownBlock.prepare(frames: count)
            process(ownBlock)
            offset += count
        }
    }
    /// The bus delivers nothing: everything falls as in silence, but no loudness time passes.
    fileprivate func processIdle(_ silence: AnalysisBlock) {
        vu?.process(left: silence.left, right: silence.right, frames: silence.frames)
        levels?.process(left: silence.left, right: silence.right, frames: silence.frames)
        stereo?.process(left: silence.left, right: silence.right, frames: silence.frames)
        spectrum?.append(silence.interleaved, frames: silence.frames)
        music?.process(left: silence.left, right: silence.right, frames: silence.frames)
    }
    fileprivate func beginIdle() { loudness?.prepare(sampleRate: sampleRate) }

    func resetLoudness() { loudness?.reset() }
    func setLoudnessPaused(_ paused: Bool) { loudness?.isPaused = paused }
    func resetPeaks() { levels?.resetPeaks() }
    func resetMusic() { music?.reset() }

    /// The current readings. `elapsed` is the time since the previous frame (spectrum averaging only).
    func frame(bus: BusID, elapsed: Double) -> BusAnalysisFrame {
        BusAnalysisFrame(bus: bus, sampleRate: sampleRate, isReceiving: true, vu: vu?.reading, levels: levels?.reading,
                         loudness: loudness?.reading, stereo: stereo?.reading, spectrum: spectrum?.frame(sampleRate: sampleRate, elapsed: elapsed), music: music?.reading)
    }
}

/// One FFT of the newest `size` samples per published frame, averaged over time.
private final class SpectrumTracker {
    let configuration: SpectrumModuleConfiguration
    private let fft: SpectrumFFT
    private var history: [Float] = []
    private var averaged: [Float] = []
    private var silentFrames = 0 // At the end of the history.
    private var silence: (sampleRate: Double, display: [Float])?
    init(configuration: SpectrumModuleConfiguration) {
        self.configuration = configuration
        fft = SpectrumFFT(size: configuration.size, window: configuration.window)
        reset()
    }
    func reset() { history = [Float](repeating: 0, count: fft.size * 2); averaged = []; silentFrames = fft.size }
    func append(_ interleaved: UnsafePointer<Float>, frames: Int) {
        silentFrames = isDigitalSilence(interleaved, count: frames * 2) ? min(fft.size, silentFrames + frames) : 0
        let count = min(frames, fft.size) * 2, keep = history.count - count
        history.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            memmove(base, base + count, keep * MemoryLayout<Float>.stride)
            memcpy(base + keep, interleaved + frames * 2 - count, count * MemoryLayout<Float>.stride)
        }
    }
    func frame(sampleRate: Double, elapsed: Double) -> [Float] {
        // Nothing in the window and the average faded far below the scale: the display stands still.
        if silentFrames >= fft.size && (averaged.max() ?? 0) < 1e-20 {
            if silence?.sampleRate != sampleRate {
                averaged = [Float](repeating: 0, count: fft.size / 2)
                silence = (sampleRate, SpectrumFFT.display(averaged, rate: Float(sampleRate), size: fft.size, slope: configuration.slope, smoothing: configuration.smoothing))
            }
            return silence!.display
        }
        let powers = fft.powers(history)
        if averaged.count != powers.count { averaged = powers } else {
            let keep: Float = configuration.averageSeconds > 0 ? expf(-Float(elapsed) / configuration.averageSeconds) : 0
            for i in averaged.indices { averaged[i] = keep * averaged[i] + (1 - keep) * powers[i] }
        }
        return SpectrumFFT.display(averaged, rate: Float(sampleRate), size: fft.size, slope: configuration.slope, smoothing: configuration.smoothing)
    }
}

/// Single-slot hand-over to the display: a slow reader only ever finds the newest frame.
final class BusAnalysisMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: BusAnalysisFrame?
    private var listener: (() -> Void)?
    private var isClosed = false

    /// The newest frame, once.
    func take() -> BusAnalysisFrame? {
        lock.lock(); defer { lock.unlock() }
        let result = frame; frame = nil; return result
    }
    /// Called on the analysis queue when a frame arrives in the *empty* mailbox, so a busy
    /// main thread collects at most one pending notification. Follow it with take().
    func setListener(_ listener: (() -> Void)?) {
        lock.lock()
        self.listener = isClosed ? nil : listener
        let pending = frame != nil ? self.listener : nil
        lock.unlock()
        pending?()
    }
    fileprivate func publish(_ new: BusAnalysisFrame) {
        lock.lock()
        let notify = !isClosed && frame == nil ? listener : nil
        if !isClosed { frame = new }
        lock.unlock()
        notify?()
    }
    fileprivate func close() {
        lock.lock(); let old = listener; isClosed = true; frame = nil; listener = nil; lock.unlock()
        _ = old // Released outside the lock: it may own the session's owner.
    }
}

/// A running analysis of one bus. Stops when stop() is called or the last reference goes away.
final class BusAnalysisSession: @unchecked Sendable {
    let bus: BusID
    let mailbox: BusAnalysisMailbox
    fileprivate let id: Int
    private let analyzer: BusAnalyzer
    fileprivate init(id: Int, bus: BusID, mailbox: BusAnalysisMailbox, analyzer: BusAnalyzer) {
        self.id = id; self.bus = bus; self.mailbox = mailbox; self.analyzer = analyzer
    }
    deinit { stop() }
    /// Changes modules, frame rate or any setting on the fly. Unaffected modules keep their state.
    func update(_ configuration: BusAnalysisConfiguration) { analyzer.update(id, configuration) }
    /// Restarts integrated loudness, LRA and the loudness and true-peak maxima.
    func resetLoudness() { analyzer.perform(id) { $0.resetLoudness() } }
    func setLoudnessPaused(_ paused: Bool) { analyzer.perform(id) { $0.setLoudnessPaused(paused) } }
    /// Clears peak-hold marks, maxima and clip counters of the level meters.
    func resetPeaks() { analyzer.perform(id) { $0.resetPeaks() } }
    /// Tempo and key start afresh, for the next piece.
    func resetMusic() { analyzer.perform(id) { $0.resetMusic() } }
    /// After this returns, no further frame becomes available. Repeated calls do nothing.
    func stop() { mailbox.close(); analyzer.stop(id) }
}

/// Analyses any number of buses from one background queue and one timer.
///
/// Every bus is drained once per tick and shared by all sessions on it, so a VU in the strip
/// and the meter bridge can watch the same bus with different settings. The timer exists only
/// while there is a session, and a bus is captured only while a session wants it: without
/// sessions nothing runs anywhere.
final class BusAnalyzer: @unchecked Sendable {
    /// Queue-confined state of a session.
    private final class Worker {
        let id: Int, mailbox: BusAnalysisMailbox, processor: BusAnalysisProcessor
        let droppedBefore: UInt64
        var sinceFrame = 0.0
        var last: BusAnalysisFrame?
        init(id: Int, mailbox: BusAnalysisMailbox, processor: BusAnalysisProcessor, droppedBefore: UInt64) {
            self.id = id; self.mailbox = mailbox; self.processor = processor; self.droppedBefore = droppedBefore
        }
    }
    private final class BusState {
        let bus: BusID
        var workers: [Worker] = []
        var sampleRate: Double
        var withoutAudio = 0.0, isIdle = false
        init(bus: BusID, sampleRate: Double) { self.bus = bus; self.sampleRate = sampleRate }
    }

    let tap: BusAnalysisTap
    private let isAutomatic: Bool
    private let queue = DispatchQueue(label: "Audiomeeter.bus-analysis", qos: .utility)
    // Control side, guarded by `lock`. Work is queued while holding it, so the queue sees the
    // same order of starts and stops as the tap.
    private let lock = NSLock()
    private var sessions: [Int: (bus: BusID, framesPerSecond: Int)] = [:]
    private var nextID = 0
    private var timer: DispatchSourceTimer?
    private var timerRate = 0
    // Queue side.
    private var buses: [BusState] = []
    private let block = AnalysisBlock()
    private var lastTick: UInt64 = 0

    /// With `automatic` false there is no timer; call runOnce() instead (tests).
    init(tap: BusAnalysisTap, automatic: Bool = true) { self.tap = tap; isAutomatic = automatic }
    deinit { timer?.cancel() } // Sessions keep their analyzer alive, so none is left here.

    /// Number of running sessions, and whether the shared timer exists.
    var sessionCount: Int { lock.lock(); defer { lock.unlock() }; return sessions.count }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return timer != nil }

    /// Starts capturing and analysing `bus`. With `onFrame`, frames are delivered on the main
    /// thread (capture the receiver weakly); without it, read `session.mailbox`.
    func start(bus: BusID, configuration: BusAnalysisConfiguration, onFrame: (@MainActor (BusAnalysisFrame) -> Void)? = nil) -> BusAnalysisSession {
        let mailbox = BusAnalysisMailbox()
        if let onFrame {
            mailbox.setListener { [weak mailbox] in
                DispatchQueue.main.async { MainActor.assumeIsolated { if let frame = mailbox?.take() { onFrame(frame) } } }
            }
        }
        lock.lock(); defer { lock.unlock() }
        nextID += 1
        let id = nextID
        sessions[id] = (bus, Self.limitedRate(configuration))
        let dropped = tap.droppedFrames(bus)
        tap.setEnabled(true, bus: bus)
        let rate = tap.sampleRate
        queue.async { [self] in
            let state = buses.first { $0.bus == bus } ?? { let new = BusState(bus: bus, sampleRate: rate); buses.append(new); return new }()
            state.workers.append(Worker(id: id, mailbox: mailbox, processor: BusAnalysisProcessor(configuration: configuration, sampleRate: state.sampleRate), droppedBefore: dropped))
        }
        updateTimerLocked()
        return BusAnalysisSession(id: id, bus: bus, mailbox: mailbox, analyzer: self)
    }

    fileprivate func stop(_ id: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let bus = sessions.removeValue(forKey: id)?.bus else { return }
        if !sessions.values.contains(where: { $0.bus == bus }) { tap.setEnabled(false, bus: bus) }
        queue.async { [self] in
            for state in buses { state.workers.removeAll { $0.id == id } }
            buses.removeAll { $0.workers.isEmpty }
        }
        updateTimerLocked()
    }
    fileprivate func update(_ id: Int, _ configuration: BusAnalysisConfiguration) {
        lock.lock(); defer { lock.unlock() }
        guard sessions[id] != nil else { return }
        sessions[id]!.framesPerSecond = Self.limitedRate(configuration)
        performLocked(id) { $0.apply(configuration) }
        updateTimerLocked()
    }
    fileprivate func perform(_ id: Int, _ work: @escaping (BusAnalysisProcessor) -> Void) {
        lock.lock(); defer { lock.unlock() }
        performLocked(id, work)
    }
    private func performLocked(_ id: Int, _ work: @escaping (BusAnalysisProcessor) -> Void) {
        queue.async { [self] in
            for state in buses { for worker in state.workers where worker.id == id { work(worker.processor) } }
        }
    }

    private static func limitedRate(_ configuration: BusAnalysisConfiguration) -> Int { min(120, max(1, configuration.framesPerSecond)) }
    private func updateTimerLocked() {
        guard isAutomatic else { return }
        // At least 5 ticks a second whatever the display wants, so the rings never come close to full.
        let rate = sessions.isEmpty ? 0 : max(5, sessions.values.map(\.framesPerSecond).max()!)
        guard rate != timerRate else { return }
        timerRate = rate
        guard rate > 0 else { timer?.cancel(); timer = nil; return }
        let isNew = timer == nil
        let source = timer ?? DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 1.0 / Double(rate), repeating: 1.0 / Double(rate), leeway: .milliseconds(rate >= 60 ? 1 : 4))
        guard isNew else { return }
        timer = source
        queue.async { [weak self] in self?.lastTick = DispatchTime.now().uptimeNanoseconds }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = Double(now &- self.lastTick) / 1_000_000_000
            self.lastTick = now
            self.tick(elapsed: min(0.5, max(0, elapsed)))
        }
        source.resume()
    }

    /// Performs one tick on the caller's thread and waits for it. `elapsed` is the time since the last one.
    func runOnce(elapsed: Double) { queue.sync { tick(elapsed: elapsed) } }

    private func tick(elapsed: Double) {
        for state in buses {
            drain(state, elapsed: elapsed)
            for worker in state.workers {
                worker.sinceFrame += elapsed
                let interval = 1 / Double(Self.limitedRate(worker.processor.configuration))
                // Half a tick of tolerance: timer jitter must not halve a session's frame rate.
                guard worker.sinceFrame >= interval - elapsed / 2 else { continue }
                publish(worker, state)
                worker.sinceFrame = 0
            }
        }
    }

    private func drain(_ state: BusState, elapsed: Double) {
        var received = 0
        while received < tap.capacityFrames { // One ring's worth at most: the producer keeps writing.
            let chunk = tap.read(bus: state.bus, into: block.interleaved, maxFrames: block.capacity)
            if chunk.startsSegment {
                state.sampleRate = chunk.sampleRate
                for worker in state.workers { worker.processor.prepare(sampleRate: chunk.sampleRate) }
            }
            guard chunk.frames > 0 else { break }
            block.prepare(frames: chunk.frames)
            for worker in state.workers { worker.processor.process(block) }
            received += chunk.frames
        }
        if received > 0 { state.withoutAudio = 0; state.isIdle = false; return }
        // Large device buffers leave some ticks empty; a stopped engine leaves all of them empty.
        state.withoutAudio += elapsed
        guard state.withoutAudio > 0.25 else { return }
        if !state.isIdle { state.isIdle = true; for worker in state.workers { worker.processor.beginIdle() } }
        var remaining = Int(min(0.5, elapsed) * state.sampleRate)
        while remaining > 0 {
            block.fillSilence(frames: remaining)
            for worker in state.workers { worker.processor.processIdle(block) }
            remaining -= block.frames
        }
    }

    private func publish(_ worker: Worker, _ state: BusState) {
        var frame = worker.processor.frame(bus: state.bus, elapsed: worker.sinceFrame)
        frame.isReceiving = !state.isIdle
        frame.droppedFrames = tap.droppedFrames(state.bus) &- worker.droppedBefore
        frame.sequence = worker.last?.sequence ?? 0
        guard frame != worker.last else { return } // At rest: no redraw.
        frame.sequence += 1
        worker.last = frame
        worker.mailbox.publish(frame)
    }
}
