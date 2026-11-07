import SwiftUI

struct LiveVUMeterView: View {
    @ObservedObject var meters: MixerMeterStore
    let target: InsertTarget
    let height: CGFloat
    var body: some View { VUMeterView(level: meters.level(target), height: height) }
}

/// Stereo VU Meter Bar with Peak Hold and Tri-color LED Gradient
public struct VUMeterView: View {
    public let level: MeterLevel
    public let height: CGFloat

    public init(level: MeterLevel, height: CGFloat = 180) {
        self.level = level
        self.height = height
    }

    private func dbToNormalized(_ db: Float) -> CGFloat {
        if db <= -60.0 { return 0.0 }
        if db >= 6.0 { return 1.0 }
        // Non-linear visual curve: expand top range (-20 to 0dB) for visual readability
        let clamped = max(-60.0, min(6.0, db))
        let norm = CGFloat((clamped + 60.0) / 66.0)
        return pow(norm, 1.4)
    }

    public var body: some View {
        HStack(spacing: 2) {
            // Left Channel
            meterBar(rmsDB: level.leftRMSDB, peakDB: level.leftPeakDB)
            // Right Channel
            meterBar(rmsDB: level.rightRMSDB, peakDB: level.rightPeakDB)
        }
        .padding(2)
        .background(VMTheme.vuBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 2)
                .stroke(VMTheme.panelBorder.opacity(0.8), lineWidth: 1)
        )
        .frame(width: 14, height: height)
        .drawingGroup()
    }

    private static let gradientStops: [Gradient.Stop] = [
        .init(color: VMTheme.vuGreen, location: 0.0),
        .init(color: VMTheme.vuGreen, location: 0.65),
        .init(color: VMTheme.vuYellow, location: 0.85),
        .init(color: VMTheme.vuRed, location: 0.95),
        .init(color: VMTheme.vuRed, location: 1.0)
    ]

    /// Drawn with Canvas: a level change redraws the bar without a layout pass,
    /// which a GeometryReader with a changing frame height forced on every meter
    /// frame. The shapes are the ones the layout version produced: dark track,
    /// gradient bar spanning its own height, 2 pt peak-hold line.
    private func meterBar(rmsDB: Float, peakDB: Float) -> some View {
        let rmsNorm = dbToNormalized(rmsDB)
        let peakNorm = dbToNormalized(peakDB)
        let peakColor = peakDB > -0.5 ? VMTheme.vuRed : VMTheme.vuPeakHold
        return Canvas { context, size in
            let height = size.height
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.black.opacity(0.6)))
            let barHeight = max(0, height * rmsNorm)
            if barHeight > 0 {
                let bar = CGRect(x: 0, y: height - barHeight, width: size.width, height: barHeight)
                context.fill(Path(bar), with: .linearGradient(Gradient(stops: Self.gradientStops),
                                                              startPoint: CGPoint(x: 0, y: bar.maxY), endPoint: CGPoint(x: 0, y: bar.minY)))
            }
            if peakNorm > 0.02 {
                let lift = max(0, height * peakNorm - 2)
                context.fill(Path(CGRect(x: 0, y: height - 2 - lift, width: size.width, height: 2)), with: .color(peakColor))
            }
        }
    }
}
