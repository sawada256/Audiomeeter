import Foundation

/// Which signal a set of EQ bands works on. All three sets run in series: the whole
/// (stereo) set first, then mid and side.
public enum EQLayer: String, CaseIterable, Identifiable, Codable, Hashable {
    case stereo, mid, side
    public var id: String { rawValue }
}

extension MasterEQConfig {
    static let maximumBands = 12
    static let frequencyRange: ClosedRange<Float> = 20...20000
    static let gainRange: ClosedRange<Float> = -24...24
    static let qRange: ClosedRange<Float> = 0.1...18

    /// Bands of one layer. Mid and side stay nil until they are first edited, so settings
    /// written by older versions (and by this one, without M/S) look the same.
    subscript(layer: EQLayer) -> [EQBandConfig] {
        get { switch layer { case .stereo: return bands; case .mid: return midBands ?? []; case .side: return sideBands ?? [] } }
        set {
            switch layer {
            case .stereo: bands = newValue
            case .mid: midBands = newValue
            case .side: sideBands = newValue
            }
        }
    }
    /// Whether the layer changes the sound.
    func isActive(_ layer: EQLayer) -> Bool { self[layer].contains { !$0.isNeutral } }
}

extension EQBandConfig {
    var usesGain: Bool { type == .peaking || type == .lowShelf || type == .highShelf }
    var isCut: Bool { type == .highPass || type == .lowPass }
    var isNeutral: Bool { !isEnabled || (usesGain && abs(gainDB) < 0.05) }
    /// Second-order sections in series: 12, 24, 36 or 48 dB per octave for the cut filters.
    var sections: Int { isCut ? min(EQSection.perBand, max(1, slope ?? 1)) : 1 }
}

/// Target coefficients of one second-order section, in double precision. In single
/// precision, 1 - cos(w) of a 20 Hz band at 96 kHz has almost no digits left, which moved
/// low bands and added noise.
struct EQSection: Equatable {
    static let perBand = 4
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    static let identity = EQSection()

    static func make(_ band: EQBandConfig, section: Int, sampleRate: Double) -> EQSection {
        guard section < band.sections, !band.isNeutral, sampleRate > 0 else { return .identity }
        func finite(_ value: Float, _ fallback: Double) -> Double { value.isFinite ? Double(value) : fallback }
        let frequency = min(sampleRate * 0.49, max(10, finite(band.freqHz, 1000)))
        let gain = min(36, max(-36, finite(band.gainDB, 0)))
        let q = min(40, max(0.05, finite(band.q, 1)))
        let w = 2 * Double.pi * frequency / sampleRate, sine = sin(w), cosine = cos(w)
        // 1 - cos(w), without cancellation at low frequencies.
        let half = sin(w / 2), versine = 2 * half * half
        func normalised(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) -> EQSection {
            EQSection(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
        }
        switch band.type {
        case .peaking:
            let a = pow(10, gain / 40), alpha = sine / (2 * q)
            return normalised(1 + alpha * a, -2 * cosine, 1 - alpha * a, 1 + alpha / a, -2 * cosine, 1 - alpha / a)
        case .notch:
            let alpha = sine / (2 * q)
            return normalised(1, -2 * cosine, 1, 1 + alpha, -2 * cosine, 1 - alpha)
        case .lowShelf, .highShelf:
            let a = pow(10, gain / 40)
            // Q had no effect on shelves before. 0.707 (their default) keeps exactly the
            // slope they always had, so saved settings sound the same.
            let alpha = sine / 2 * sqrt((a + 1 / a) * (1 / 0.707 - 1) + 2) * (0.707 / q), root = 2 * sqrt(a) * alpha
            if band.type == .lowShelf {
                return normalised(a * ((a + 1) - (a - 1) * cosine + root), 2 * a * ((a - 1) - (a + 1) * cosine), a * ((a + 1) - (a - 1) * cosine - root),
                                  (a + 1) + (a - 1) * cosine + root, -2 * ((a - 1) + (a + 1) * cosine), (a + 1) + (a - 1) * cosine - root)
            }
            return normalised(a * ((a + 1) + (a - 1) * cosine + root), -2 * a * ((a - 1) + (a + 1) * cosine), a * ((a + 1) + (a - 1) * cosine - root),
                              (a + 1) - (a - 1) * cosine + root, 2 * ((a - 1) - (a + 1) * cosine), (a + 1) - (a - 1) * cosine - root)
        case .highPass, .lowPass:
            // Butterworth cascade; the band's Q scales the most resonant section, so 0.707
            // is maximally flat at every slope and one section is the previous filter.
            let count = band.sections, order = Double(count * 2)
            let butterworth = 1 / (2 * cos(Double.pi * (Double(count - 1 - section) * 2 + 1) / (2 * order)))
            let sectionQ = section == 0 ? butterworth * q / 0.7071067811865476 : butterworth
            let alpha = sine / (2 * (count == 1 ? q : sectionQ))
            if band.type == .highPass { return normalised((1 + cosine) / 2, -(1 + cosine), (1 + cosine) / 2, 1 + alpha, -2 * cosine, 1 - alpha) }
            return normalised(versine / 2, versine, versine / 2, 1 + alpha, -2 * cosine, 1 - alpha)
        }
    }

    /// |H|² at the frequency whose sin²(w/2) is `phi`. This form stays accurate where the
    /// direct polynomial subtracts nearly equal numbers.
    @inline(__always) func power(_ phi: Double) -> Double {
        func term(_ c0: Double, _ c1: Double, _ c2: Double) -> Double {
            let sum = c0 + c1 + c2
            return sum * sum - 4 * (c0 * c1 + 4 * c0 * c2 + c1 * c2) * phi + 16 * c0 * c2 * phi * phi
        }
        // Both terms are near w^4, about 1e-12 for a low band at 192 kHz.
        return max(0, term(b0, b1, b2)) / max(1e-30, term(1, a1, a2))
    }
}

/// Bus EQ: up to twelve bands for the whole signal, plus as many for mid and for side.
/// Edits, and switching the EQ or a band on or off, glide over 10 ms whatever the buffer
/// size; parts that do nothing are skipped. No allocation after init.
public final class ParametricEQ {
    private struct State {
        var target = EQSection.identity, current = EQSection.identity
        var rampLeft = 0
        // Transposed direct form II, two channels.
        var s1L = 0.0, s2L = 0.0, s1R = 0.0, s2R = 0.0
        var running = false
        var idle: Bool { target == .identity && current == .identity }
        var isAtRest: Bool { rampLeft == 0 && s1L == 0 && s2L == 0 && s1R == 0 && s2R == 0 }
        mutating func clear() { s1L = 0; s2L = 0; s1R = 0; s2R = 0 }
    }
    /// Band parameters last applied, held by value: keeping the caller's config would
    /// retain its band array and could free the previous one on the render thread.
    private struct Applied: Equatable {
        var type = FilterType.peaking, freqHz: Float = 0, gainDB: Float = 0, q: Float = 0, isEnabled = false, slope = 0
    }
    private static let bandsPerLayer = MasterEQConfig.maximumBands
    private static let sectionsPerLayer = bandsPerLayer * EQSection.perBand
    private let states: UnsafeMutablePointer<State>
    private let applied: UnsafeMutablePointer<Applied>
    private var counts = (0, 0, 0)
    private var sampleRate = 0.0
    private var enabled = false
    private var fresh = true

    public init() {
        states = .allocate(capacity: Self.sectionsPerLayer * 3); states.initialize(repeating: State(), count: Self.sectionsPerLayer * 3)
        applied = .allocate(capacity: Self.bandsPerLayer * 3); applied.initialize(repeating: Applied(), count: Self.bandsPerLayer * 3)
    }
    deinit {
        states.deinitialize(count: Self.sectionsPerLayer * 3); states.deallocate()
        applied.deinitialize(count: Self.bandsPerLayer * 3); applied.deallocate()
    }

    public func reset() {
        for index in 0..<Self.sectionsPerLayer * 3 { states[index].clear(); states[index].current = states[index].target; states[index].rampLeft = 0; states[index].running = false }
    }

    private func update(_ bands: [EQBandConfig], layer: Int, count previous: inout Int, force: Bool) {
        let count = min(Self.bandsPerLayer, bands.count)
        for index in 0..<max(count, previous) {
            var next = Applied()
            if index < count {
                let band = bands[index]
                next = Applied(type: band.type, freqHz: band.freqHz, gainDB: band.gainDB, q: band.q, isEnabled: band.isEnabled, slope: band.sections)
            }
            let slot = layer * Self.bandsPerLayer + index
            guard force || applied[slot] != next else { continue }
            applied[slot] = next
            for section in 0..<EQSection.perBand {
                let target = enabled && index < count ? EQSection.make(bands[index], section: section, sampleRate: sampleRate) : .identity
                let state = slot * EQSection.perBand + section
                if states[state].target != target { states[state].target = target; states[state].rampLeft = max(1, Int(sampleRate * 0.01)) }
            }
        }
        previous = count
    }

    public func update(config: MasterEQConfig, enabled: Bool, sampleRate: Float) {
        let force = self.enabled != enabled || self.sampleRate != Double(sampleRate)
        let jump = self.sampleRate != Double(sampleRate) || fresh
        self.enabled = enabled; self.sampleRate = Double(sampleRate)
        update(config.bands, layer: 0, count: &counts.0, force: force)
        if let mid = config.midBands { update(mid, layer: 1, count: &counts.1, force: force) } else if counts.1 > 0 { update([], layer: 1, count: &counts.1, force: force) }
        if let side = config.sideBands { update(side, layer: 2, count: &counts.2, force: force) } else if counts.2 > 0 { update([], layer: 2, count: &counts.2, force: force) }
        if jump { reset(); fresh = false }
    }

    /// Runs one layer. `channels`: 0 both, 1 left only (mid), 2 right only (side).
    private func run(_ layer: Int, channels: Int, _ buffer: UnsafeMutablePointer<Float>, _ frames: Int, silent: inout Bool) {
        for index in layer * Self.sectionsPerLayer..<(layer + 1) * Self.sectionsPerLayer {
            // A band that went neutral glides to unity before it is skipped; one that comes
            // back starts from clean state at unity.
            if states[index].idle { states[index].running = false; continue }
            if !states[index].running { states[index].clear(); states[index].running = true }
            // Silence into a filter that has rung out stays silence.
            if silent && states[index].isAtRest { continue }
            silent = false
            Self.process(&states[index], channels: channels, buffer, frames)
        }
    }
    private func isIdle(_ layer: Int) -> Bool {
        for index in layer * Self.sectionsPerLayer..<(layer + 1) * Self.sectionsPerLayer where !states[index].idle { return false }
        return true
    }

    @inline(__always) private static func process(_ state: inout State, channels: Int, _ buffer: UnsafeMutablePointer<Float>, _ frames: Int) {
        var c = state.current
        let t = state.target, ramp = min(frames, state.rampLeft), scale = 1 / Double(max(1, state.rampLeft))
        state.rampLeft -= ramp
        let landed = state.rampLeft == 0
        let d0 = (t.b0 - c.b0) * scale, d1 = (t.b1 - c.b1) * scale, d2 = (t.b2 - c.b2) * scale, e1 = (t.a1 - c.a1) * scale, e2 = (t.a2 - c.a2) * scale
        @inline(__always) func channel(_ offset: Int, _ s1: inout Double, _ s2: inout Double) {
            var c = c, x1 = s1, x2 = s2
            for frame in 0..<frames {
                if frame < ramp { c.b0 += d0; c.b1 += d1; c.b2 += d2; c.a1 += e1; c.a2 += e2 } else if frame == ramp, landed { c = t }
                let input = Double(buffer[frame * 2 + offset]), output = c.b0 * input + x1
                x1 = c.b1 * input - c.a1 * output + x2
                x2 = c.b2 * input - c.a2 * output
                buffer[frame * 2 + offset] = Float(output)
            }
            // A decayed tail must not run on in subnormal numbers.
            s1 = x1.isFinite && abs(x1) > 1e-30 ? x1 : 0; s2 = x2.isFinite && abs(x2) > 1e-30 ? x2 : 0
        }
        if channels != 2 { channel(0, &state.s1L, &state.s2L) }
        if channels != 1 { channel(1, &state.s1R, &state.s2R) }
        let done = Double(ramp)
        c.b0 += d0 * done; c.b1 += d1 * done; c.b2 += d2 * done; c.a1 += e1 * done; c.a2 += e2 * done
        state.current = landed ? t : c
    }

    public func process(buffer: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        var silent = isDigitalSilence(buffer, count: frames * 2)
        run(0, channels: 0, buffer, frames, silent: &silent)
        let mid = !isIdle(1), side = !isIdle(2)
        guard mid || side else { return }
        for i in 0..<frames {
            let left = buffer[i * 2], right = buffer[i * 2 + 1]
            buffer[i * 2] = (left + right) * 0.5; buffer[i * 2 + 1] = (left - right) * 0.5
        }
        if mid { run(1, channels: 1, buffer, frames, silent: &silent) }
        if side { run(2, channels: 2, buffer, frames, silent: &silent) }
        for i in 0..<frames {
            let m = buffer[i * 2], s = buffer[i * 2 + 1]
            buffer[i * 2] = m + s; buffer[i * 2 + 1] = m - s
        }
    }

    // MARK: Display

    /// dB response of a set of bands on a logarithmic 20 Hz - 20 kHz axis.
    public static func responseCurve(_ bands: [EQBandConfig], sampleRate: Float, points: Int = 201) -> [Float] {
        let count = max(2, points), rate = Double(sampleRate)
        let sections = bands.filter { !$0.isNeutral }.flatMap { band in (0..<band.sections).map { EQSection.make(band, section: $0, sampleRate: rate) } }
        guard !sections.isEmpty else { return [Float](repeating: 0, count: count) }
        return (0..<count).map { index in
            decibels(sections, frequency: 20 * pow(1000, Double(index) / Double(count - 1)), rate)
        }
    }
    public static func responseDB(_ bands: [EQBandConfig], frequency: Float, sampleRate: Float) -> Float {
        decibels(bands.filter { !$0.isNeutral }.flatMap { band in (0..<band.sections).map { EQSection.make(band, section: $0, sampleRate: Double(sampleRate)) } }, frequency: Double(frequency), Double(sampleRate))
    }
    private static func decibels(_ sections: [EQSection], frequency: Double, _ rate: Double) -> Float {
        let sine = sin(Double.pi * min(frequency, rate * 0.4999) / rate), phi = sine * sine
        var power = 1.0
        for section in sections { power *= section.power(phi) }
        return Float(max(-120, 10 * log10(max(1e-12, power))))
    }
}
