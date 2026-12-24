import SwiftUI

/// How the analysis meters read and look. Shared by the strips and the meter dialog, and
/// kept with the display preferences: nothing here changes the sound.
@MainActor final class MeterPreferences: ObservableObject {
    static let shared = MeterPreferences()

    /// Off: the strips contain no meter view, so no bus is captured and nothing is computed.
    @AppStorage("vuStrip") var showsStripVU = true
    @AppStorage("vuReference") var reference = -18.0
    @AppStorage("vuBallistics") var ballistics = Ballistics.vu
    @AppStorage("vuPads") private var storedPads = ""
    @AppStorage("meterDecay") var decay = 20.0
    /// Seconds; 0 holds until reset.
    @AppStorage("meterHold") var hold = 1.5
    @AppStorage("meterRMS") var rmsSeconds = 0.3
    @AppStorage("loudnessTarget") var loudnessTarget = -14.0
    @AppStorage("scopeMode") var scopeMode = StereoImageConfiguration.ScopeMode.polarLevel
    @AppStorage("scopeAutoGain") var scopeAutoGain = true

    enum Ballistics: String, CaseIterable {
        case vu, ppm1, ppm2
        var title: String { switch self { case .vu: return "VU · 300 ms"; case .ppm1: return "PPM I · 5 ms"; case .ppm2: return "PPM II · 10 ms" } }
        var value: VUConfiguration.Ballistics { switch self { case .vu: return .vu; case .ppm1: return .ppmTypeI; case .ppm2: return .ppmTypeII } }
    }

    /// Gain in front of the needle only, per bus.
    func pad(_ bus: BusID) -> Double { pads[bus.rawValue] ?? 0 }
    func setPad(_ value: Double, _ bus: BusID) {
        var next = pads
        next[bus.rawValue] = value == 0 ? nil : min(24, max(-24, value))
        storedPads = next.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }
    private var pads: [Int: Double] {
        storedPads.split(separator: ",").reduce(into: [:]) { result, item in
            let parts = item.split(separator: ":")
            if parts.count == 2, let bus = Int(parts[0]), let value = Double(parts[1]), value.isFinite { result[bus] = min(24, max(-24, value)) }
        }
    }

    func vu(_ bus: BusID) -> VUConfiguration { VUConfiguration(referenceDBFS: reference, padDB: pad(bus), ballistics: ballistics.value) }
    var levels: ScaledMeterConfiguration { ScaledMeterConfiguration(rmsSeconds: rmsSeconds, decayDBPerSecond: decay, holdSeconds: hold <= 0 ? .infinity : hold) }
    var stereo: StereoImageConfiguration { StereoImageConfiguration(scopeMode: scopeMode, scopeAutoGain: scopeAutoGain) }
}
