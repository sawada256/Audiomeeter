import SwiftUI

struct LiveVUMeterView: View {
    @ObservedObject var meters: MixerMeterStore
    let target: InsertTarget
    let height: CGFloat
    var width: CGFloat = 16
    var body: some View { VUMeterView(level: meters.level(target), height: height, width: width) }
}

/// Stereo bar meter with peak hold. The scale is the fader's: a level lines up with the
/// same dB mark. Colour belongs to the position on the scale, so only signal above
/// -12 dB turns yellow and only signal near 0 dB turns red. (The bar's gradient used to
/// span the bar itself, which put a red tip on every level, however low.)
public struct VUMeterView: View {
    public let level: MeterLevel
    public let height: CGFloat
    var width: CGFloat = 16

    static func fraction(_ db: Float, height: CGFloat) -> CGFloat {
        guard db.isFinite, db > -60 else { return 0 }
        return 1 - FaderTravel.y(min(6, db), height: height) / height
    }
    static func colour(_ db: Float) -> Color { db >= -1 ? VMTheme.vuRed : db >= -12 ? VMTheme.vuYellow : VMTheme.vuGreen }

    public var body: some View {
        Canvas { context, size in
            let p = VMTheme.p
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(p.meterTrack))
            let bar = (size.width - 5) / 2, h = size.height
            let yellow = FaderTravel.y(-12, height: h), red = FaderTravel.y(-1, height: h), bottom = h - 1
            for (index, channel) in [(level.leftRMSDB, level.leftPeakDB), (level.rightRMSDB, level.rightPeakDB)].enumerated() {
                let x = 2 + CGFloat(index) * (bar + 1)
                let top = channel.0.isFinite && channel.0 > -60 ? FaderTravel.y(min(6, channel.0), height: h) : bottom
                func zone(_ from: CGFloat, _ to: CGFloat, _ colour: Color) {
                    let upper = max(top, from)
                    if upper < to { context.fill(Path(CGRect(x: x, y: upper, width: bar, height: to - upper)), with: .color(colour)) }
                }
                zone(yellow, bottom, p.meterLow); zone(red, yellow, p.meterMid); zone(0, red, p.meterHigh)
                if channel.1.isFinite, channel.1 > -59 {
                    let y = FaderTravel.y(min(6, channel.1), height: h)
                    context.fill(Path(CGRect(x: x, y: y - 1, width: bar, height: 2)), with: .color(channel.1 > -0.5 ? p.meterHigh : p.meterPeak))
                }
            }
            if p.meter == .segments {
                var gaps = Path()
                for y in stride(from: CGFloat(3), to: h, by: 4) { gaps.addRect(CGRect(x: 0, y: y, width: size.width, height: 1.2)) }
                context.fill(gaps, with: .color(p.meterTrack))
            }
        }
        .overlay(Rectangle().strokeBorder(VMTheme.panelBorder, lineWidth: 1))
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}
