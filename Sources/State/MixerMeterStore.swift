import AppKit
import Combine

/// What a meter shows.
enum MeterSource: Equatable {
    case channel(InsertTarget)
    /// The recorder's source as it goes into the file, wherever the other meters measure.
    case recorder
}

/// A meter on screen.
@MainActor protocol MeterDisplay: AnyObject {
    func show(_ frame: MixerMeterStore.Frame)
}

/// Levels of all channels on their way from the engine to the meters.
///
/// Meters are plain views that move their own layers. They sign up only while their window
/// can be seen; with none signed up the engine is not asked for levels and does not
/// measure any. SwiftUI hears of nothing but a limiter that starts or stops working:
/// an observed level would lay out the mixer again for every frame.
@MainActor final class MixerMeterStore {
    struct Frame: Equatable {
        var strips: [StripID: MeterLevel] = [:]
        var buses: [BusID: MeterLevel] = [:]
        var recorder = MeterLevel()
        func level(_ source: MeterSource) -> MeterLevel {
            switch source {
            case .channel(.strip(let strip)): return strips[strip] ?? MeterLevel()
            case .channel(.bus(let bus)): return buses[bus] ?? MeterLevel()
            case .recorder: return recorder
            }
        }
    }
    final class LimiterActivity: ObservableObject {
        @Published fileprivate(set) var reducing: Set<BusID> = []
    }
    let limiters = LimiterActivity()
    var frame = Frame() {
        didSet {
            guard frame != oldValue else { return }
            // One transaction for all of them: each meter on its own would be a round of drawing.
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for case let display? in displays.values.map(\.display) { display.show(frame) }
            CATransaction.commit()
            let reducing = Set(frame.buses.lazy.filter { $0.value.limiterReductionDB > 0.001 }.map(\.key))
            if reducing != limiters.reducing { limiters.reducing = reducing }
        }
    }

    private struct Entry { weak var display: MeterDisplay? }
    private var displays: [ObjectIdentifier: Entry] = [:]
    /// Called when the first meter appears and when the last one is gone.
    var watchedChanged: ((Bool) -> Void)?
    var isWatched: Bool { !displays.isEmpty }
    /// A display must sign off before it goes away.
    func setWatching(_ display: MeterDisplay, _ watching: Bool) {
        let before = isWatched
        if watching { displays[ObjectIdentifier(display)] = Entry(display: display); display.show(frame) }
        else { displays[ObjectIdentifier(display)] = nil }
        if isWatched != before { watchedChanged?(isWatched) }
    }
}
