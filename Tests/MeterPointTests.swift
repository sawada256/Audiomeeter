// The meters can measure at seven places. Each must show the level found there, follow the
// processing order, and leave the sound, the limiter lamp and the recorder's meter alone.
import Foundation

@main struct MeterPointTests {
    static let frames = 256
    static let input: Float = -23.01 // RMS of a sine at -20 dBFS.
    static var phase = 0
    static func tone() -> [Float] { // Five whole periods per block, 937.5 Hz.
        (0..<frames).flatMap { i -> [Float] in let v = 0.1 * sinf(2 * .pi * 5 * Float(i) / Float(frames)); return [v, v] }
    }
    static func near(_ value: Float, _ wanted: Float, _ tolerance: Float = 0.35) -> Bool { wanted <= -90 ? value < -90 : abs(value - wanted) < tolerance }

    static func main() throws {
        precondition(MeterPoint.allCases.allSatisfy { MeterPoint.decode($0.code) == $0 })
        for position in BusEQPosition.allCases {
            let order = MeterPoint.ordered(position.order)
            precondition(order.count == 7 && Set(order).count == 7 && order.first == .input && order.last == .output, "\(order)")
        }
        precondition(try! JSONDecoder().decode([MeterPoint].self, from: JSONEncoder().encode(MeterPoint.allCases)) == MeterPoint.allCases)

        for position in BusEQPosition.allCases {
            let engine = AudiomeeterEngine(), recorder = AudioRecorderPlayer()
            engine.recorderPlayer = recorder
            try engine.configureClock(rate: 48000, frames: UInt32(frames))
            engine.busProcessingOrder = position.order
            for strip in StripID.allCases { engine.updateStripSettings(strip: strip) { $0.routing = RoutingMatrix() } }
            // Strip: +6 dB EQ, -10 dB fader. Bus: +8 dB EQ, +12 dB fader, limiter from -20 dB.
            func settings(muted: Bool) {
                engine.updateStripSettings(strip: .virtualVAIO) { $0.routing = RoutingMatrix(a1: true); $0.eq.midGainDB = 6; $0.gainDB = -10; $0.isMuted = false }
                var eq = MasterEQConfig(isEnabled: true)
                eq.bands[0].type = .peaking; eq.bands[0].freqHz = 937.5; eq.bands[0].q = 1; eq.bands[0].gainDB = 8
                engine.updateBusSettings(bus: .A1) { $0.isEQEnabled = true; $0.eqConfig = eq; $0.gainDB = 12; $0.isLimiterEnabled = true; $0.limiterThresholdDB = -20; $0.limiterCeilingDB = -16; $0.isMuted = muted }
            }
            settings(muted: false)
            func run(_ blocks: Int = 60) -> [Float] {
                var last: [Float] = []
                for _ in 0..<blocks { engine.feedOffline(.virtualVAIO, tone()); last = engine.renderOffline()[.A1]! }
                return last
            }
            engine.isMetering = true; engine.busAnalysisTap.setEnabled(true, bus: .A1)
            defer { engine.busAnalysisTap.setEnabled(false, bus: .A1) }
            func analysed() -> Float { // Level of the newest audio in the tap.
                var buffer = [Float](repeating: 0, count: 8192 * 2), newest: [Float] = []
                while true {
                    let chunk = engine.busAnalysisTap.read(bus: .A1, into: &buffer, maxFrames: 8192)
                    if chunk.frames == 0 { break }
                    newest = Array((newest + buffer[0..<chunk.frames * 2]).suffix(frames * 2))
                }
                return 10 * log10f(max(1e-12, newest.reduce(0) { $0 + $1 * $1 } / Float(max(1, newest.count))))
            }

            recorder.recordingSource = .busA1
            var reference: [Float]?, reduction: Float?, before = [MeterPoint: Float]()
            for point in MeterPoint.ordered(position.order).reversed() { // The final output first, as the reference.
                engine.meterPoint = point
                let sound = run()
                if let reference { precondition(sound == reference, "\(point): measuring changes the sound") } else { reference = sound }
                let strip = engine.getStripMeter(strip: .virtualVAIO).leftRMSDB
                let wanted: Float = [.input, .preInserts].contains(point) ? input : point == .eq ? input + 6 : input - 4
                precondition(near(strip, wanted), "\(position) \(point): strip \(strip), expected \(wanted)")
                let level = engine.getBusMeter(bus: .A1), tapped = analysed()
                before[point] = level.leftRMSDB
                precondition(near(tapped, level.leftRMSDB, 0.05), "\(position) \(point): VU reads \(tapped), the bar \(level.leftRMSDB)")
                let now = level.limiterReductionDB
                precondition(now > 0.5 && abs(now - (reduction ?? now)) < 0.05, "\(position) \(point): limiter lamp \(now), was \(reduction ?? 0)"); reduction = reduction ?? now
                let recorded = engine.getRecorderMeter()
                precondition(near(recorded.leftRMSDB, before[.output]!, 0.05), "\(position) \(point): recorder \(recorded.leftRMSDB)")
            }
            // Along the bus: only the stage that changes the level changes the reading.
            var level = input - 4
            for point in MeterPoint.ordered(position.order) {
                switch point {
                case .eq: level += 8
                case .fader: level += 12
                case .limiter: precondition(before[point]! < level - 1, "\(position): the limiter must show: \(before)"); level = before[point]!
                default: break
                }
                precondition(near(before[point]!, level), "\(position) \(point): bus \(before[point]!), expected \(level)")
            }

            // Muted: silence from the fader on, the signal before it.
            settings(muted: true)
            engine.updateStripSettings(strip: .virtualVAIO) { $0.isMuted = true }
            for point in [MeterPoint.input, .eq, .fader, .output] {
                engine.meterPoint = point; _ = run(200)
                let strip = engine.getStripMeter(strip: .virtualVAIO).leftRMSDB
                precondition([.input, .eq].contains(point) ? strip > -30 : strip < -90, "\(point): muted strip \(strip)")
            }
            engine.updateStripSettings(strip: .virtualVAIO) { $0.isMuted = false }
            engine.meterPoint = .input; _ = run(200)
            precondition(near(engine.getBusMeter(bus: .A1).leftRMSDB, input - 4) && engine.getBusMeter(bus: .A1).limiterReductionDB == 0)
            precondition(engine.getRecorderMeter().leftRMSDB < -90, "The recorder gets the muted bus")
            recorder.recordingSource = .stripVAIO; _ = run()
            precondition(near(engine.getRecorderMeter().leftRMSDB, input - 4))
        }
        print("Meter points passed: seven places for strips and buses in 4 stage orders, bars and VU agree, sound, limiter lamp and recorder meter unaffected")
    }
}
