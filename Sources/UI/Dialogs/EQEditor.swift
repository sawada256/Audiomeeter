import SwiftUI

/// State of an open EQ dialog. Dragging changes this object and the engine only; the mixer
/// settings (which redraw the whole mixer and are saved to disk) follow when the edit ends.
@MainActor final class EQEditor: ObservableObject {
    let bus: BusID
    private let appState: AppState
    @Published private(set) var config: MasterEQConfig
    @Published var layer = EQLayer.stereo { didSet { if layer != oldValue { selection = nil } } }
    /// Index into the bands of the current layer.
    @Published var selection: Int?
    @Published private(set) var undoStack: [MasterEQConfig] = []
    @Published private(set) var redoStack: [MasterEQConfig] = []
    @Published private(set) var comparing = false
    /// Settings before the running edit; nil when nothing is being edited.
    private var before: MasterEQConfig?
    private var auditioning = false

    init(appState: AppState, bus: BusID) {
        self.appState = appState; self.bus = bus
        config = appState.buses[bus]?.eqConfig ?? MasterEQConfig()
        config.isEnabled = appState.buses[bus]?.isEQEnabled ?? false
    }

    /// Bands shown for a layer. Mid and side start with the same flat bands as the stereo
    /// EQ; they are stored once one of them is changed.
    func bands(_ layer: EQLayer) -> [EQBandConfig] {
        switch layer {
        case .stereo: return config.bands
        case .mid: return config.midBands ?? MasterEQConfig().bands
        case .side: return config.sideBands ?? MasterEQConfig().bands
        }
    }
    var bands: [EQBandConfig] { bands(layer) }
    var selectedBand: EQBandConfig? { selection.flatMap { bands.indices.contains($0) ? bands[$0] : nil } }
    var canAdd: Bool { bands.count < MasterEQConfig.maximumBands }

    // MARK: Editing

    /// Changes that belong to one gesture: preview until `commit()`.
    func edit(_ change: (inout MasterEQConfig) -> Void) {
        endAudition()
        if before == nil { before = config }
        change(&config)
        appState.previewBusEQConfig(bus: bus, config: config)
    }
    func editBand(_ index: Int, _ change: (inout EQBandConfig) -> Void) {
        var next = bands
        guard next.indices.contains(index) else { return }
        change(&next[index])
        let band = next[index]
        next[index].freqHz = Self.clamp(band.freqHz, MasterEQConfig.frequencyRange)
        next[index].gainDB = Self.clamp(band.gainDB, MasterEQConfig.gainRange)
        next[index].q = Self.clamp(band.q, MasterEQConfig.qRange)
        guard next[index] != bands[index] else { return }
        edit { $0[layer] = next }
    }
    func commit() {
        guard let previous = before else { return }
        before = nil
        guard previous != config else { return }
        undoStack.append(previous); if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack = []
        appState.setBusEQConfig(bus: bus, config: config)
    }
    private static func clamp(_ value: Float, _ range: ClosedRange<Float>) -> Float { value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : range.lowerBound }

    func add(type: FilterType = .peaking, frequency: Float, gain: Float) {
        guard canAdd else { return }
        commit()
        var next = bands
        // Ids give a band its colour, so a new one takes the first free id.
        let id = (0...).first { id in !next.contains { $0.id == id } } ?? next.count
        let cut = type == .highPass || type == .lowPass
        var band = EQBandConfig(id: id, type: type, freqHz: Self.clamp(frequency, MasterEQConfig.frequencyRange), gainDB: Self.clamp(gain, MasterEQConfig.gainRange), q: type == .peaking ? 1 : type == .notch ? 4 : 0.707)
        if cut { band.slope = 2 }
        next.append(band)
        edit { $0[layer] = next }
        selection = next.count - 1
    }
    func remove(_ index: Int) {
        guard bands.indices.contains(index) else { return }
        commit()
        var next = bands; next.remove(at: index)
        edit { $0[layer] = next }
        commit()
        selection = next.isEmpty ? nil : min(index, next.count - 1)
    }
    func setType(_ type: FilterType, _ index: Int) {
        editBand(index) { band in
            // A resonant or shelving Q makes no sense for the other kinds.
            if band.isCut != (type == .highPass || type == .lowPass) || type == .notch || band.type == .notch { band.q = type == .peaking ? 1 : type == .notch ? 4 : 0.707 }
            band.type = type
            if band.isCut, band.slope == nil { band.slope = 2 }
        }
        commit()
    }
    func resetLayer() {
        commit()
        edit { switch layer { case .stereo: $0.bands = MasterEQConfig().bands; case .mid: $0.midBands = nil; case .side: $0.sideBands = nil } }
        commit(); selection = nil
    }
    func resetAll() { commit(); let enabled = config.isEnabled; edit { $0 = MasterEQConfig(isEnabled: enabled) }; commit(); selection = nil }
    func apply(_ preset: EQFactoryPreset) { commit(); let enabled = config.isEnabled; edit { $0 = preset.config; $0.isEnabled = enabled }; commit(); selection = nil }
    func setEnabled(_ enabled: Bool) { commit(); edit { $0.isEnabled = enabled }; before = nil; appState.setBusEQConfig(bus: bus, config: config) }

    func undo() { commit(); guard let previous = undoStack.popLast() else { return }; redoStack.append(config); restore(previous) }
    func redo() { commit(); guard let next = redoStack.popLast() else { return }; undoStack.append(config); restore(next) }
    private func restore(_ next: MasterEQConfig) {
        let enabled = config.isEnabled // ON/OFF is not an edit.
        config = next; config.isEnabled = enabled
        if let selection, !bands.indices.contains(selection) { self.selection = nil }
        appState.setBusEQConfig(bus: bus, config: config)
    }

    /// Presets, macros and shortcuts change the EQ from outside while the dialog is open.
    func adoptExternal() {
        guard before == nil, !auditioning, !comparing, let settings = appState.buses[bus] else { return }
        var next = settings.eqConfig; next.isEnabled = settings.isEQEnabled
        guard next != config else { return }
        config = next
        if let selection, !bands.indices.contains(selection) { self.selection = nil }
    }

    // MARK: Listening aids (never stored)

    /// Plays only the band's frequency range while held.
    func beginAudition(_ index: Int) {
        guard bands.indices.contains(index), !auditioning else { return }
        commit(); auditioning = true
        let band = bands[index], octaves = band.type == .peaking || band.type == .notch ? max(0.35, min(3, 1.4 / band.q)) : 1
        var low = EQBandConfig(id: 0, type: .highPass, freqHz: band.freqHz * powf(2, -octaves / 2), q: 0.707), high = EQBandConfig(id: 1, type: .lowPass, freqHz: band.freqHz * powf(2, octaves / 2), q: 0.707)
        switch band.type {
        case .lowShelf, .highPass: low.isEnabled = false; high.freqHz = band.freqHz
        case .highShelf, .lowPass: high.isEnabled = false; low.freqHz = band.freqHz
        default: break
        }
        low.slope = 2; high.slope = 2
        var filtered = MasterEQConfig(isEnabled: true); filtered.bands = [low, high]
        appState.previewBusEQ(bus: bus, config: filtered, enabled: true)
    }
    func endAudition() { if auditioning { auditioning = false; appState.previewBusEQ(bus: bus, config: config, enabled: config.isEnabled) } }
    /// Plays without the EQ while held.
    func setComparing(_ on: Bool) {
        guard comparing != on else { return }
        commit(); comparing = on
        appState.previewBusEQ(bus: bus, config: config, enabled: !on && config.isEnabled)
    }
    func finish() { setComparing(false); endAudition(); commit() }
}

/// Starting points that leave headroom: boosts are small, cuts do most of the work.
struct EQFactoryPreset: Identifiable {
    let id: String
    let config: MasterEQConfig
    private static func band(_ id: Int, _ type: FilterType, _ frequency: Float, _ gain: Float, _ q: Float, slope: Int? = nil) -> EQBandConfig {
        var band = EQBandConfig(id: id, type: type, freqHz: frequency, gainDB: gain, q: q); band.slope = slope; return band
    }
    private static func make(_ name: String, _ bands: [EQBandConfig], mid: [EQBandConfig]? = nil, side: [EQBandConfig]? = nil) -> EQFactoryPreset {
        var config = MasterEQConfig(); config.bands = bands; config.midBands = mid; config.sideBands = side; return EQFactoryPreset(id: name, config: config)
    }
    static var all: [EQFactoryPreset] {
        [make(L10n.text("声を聞き取りやすく"), [band(0, .highPass, 90, 0, 0.707, slope: 2), band(1, .peaking, 280, -3, 1), band(2, .peaking, 3200, 3, 0.9), band(3, .highShelf, 9000, 1.5, 0.707)]),
         make(L10n.text("小音量リスニング"), [band(0, .lowShelf, 90, 4, 0.707), band(1, .peaking, 1000, -1.5, 0.6), band(2, .highShelf, 9000, 3, 0.707)]),
         make(L10n.text("低音を強める"), [band(0, .highPass, 28, 0, 0.707, slope: 2), band(1, .lowShelf, 100, 4.5, 0.707), band(2, .peaking, 300, -1.5, 1)]),
         make(L10n.text("明るく"), [band(0, .peaking, 350, -1.5, 0.9), band(1, .highShelf, 7000, 3, 0.707)]),
         make(L10n.text("耳への刺激を抑える"), [band(0, .peaking, 3500, -3, 1.2), band(1, .highShelf, 9500, -2, 0.707)]),
         make(L10n.text("低音を中央に・横を広く（M/S）"), [], mid: [], side: [band(0, .highPass, 120, 0, 0.707, slope: 2), band(1, .highShelf, 6000, 2, 0.707)])]
    }
}
