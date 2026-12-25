import SwiftUI
import AppKit
import QuartzCore

/// Stereo bar meter with peak hold, beside a fader (vertical) or in a row (horizontal).
struct LevelMeter: NSViewRepresentable {
    let meters: MixerMeterStore
    let target: InsertTarget
    var style = LevelMeterView.Style.vertical
    func makeNSView(context: Context) -> LevelMeterView { LevelMeterView() }
    func updateNSView(_ view: LevelMeterView, context: Context) { view.configure(meters, target, style, VMTheme.skin) }
    static func dismantleNSView(_ view: LevelMeterView, coordinator: ()) { view.end() }
}

/// The scale is the fader's: a level lines up with the same dB mark. Colour belongs to the
/// position on the scale, so only signal above -12 dB turns yellow and only signal
/// near 0 dB turns red.
///
/// The lit scale is a picture that is drawn once; a level only moves the cover above it. A frame
/// that changes no pixel touches nothing.
final class LevelMeterView: NSView, MeterDisplay {
    enum Style { case vertical, horizontal }
    /// What is on screen, in pixels from the quiet end.
    private struct Drawn: Equatable { var bars = SIMD2<Int32>(-1, -1), peaks = SIMD2<Int32>(-1, -1), hot = SIMD2<Int32>(0, 0) }

    private let covers = [CALayer(), CALayer()], peaks = [CALayer(), CALayer()]
    private var store: MixerMeterStore?, target = InsertTarget.bus(.A1), style = Style.vertical, skin = AppSkin.console
    private var drawn = Drawn()
    private var observer: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.masksToBounds = true
        for item in covers + peaks { layer?.addSublayer(item) }
        setAccessibilityRole(.levelIndicator)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityValue() -> Any? {
        guard let level = store?.frame.level(target) else { return nil }
        let loudest = max(level.leftRMSDB, level.rightRMSDB)
        return loudest > -60 ? String(format: "%.0f dB", loudest) : "−∞ dB"
    }

    func configure(_ store: MixerMeterStore, _ target: InsertTarget, _ style: Style, _ skin: AppSkin) {
        if self.store !== store { self.store?.setWatching(self, false); self.store = store; refreshWatching() }
        if self.style != style || self.skin != skin { self.style = style; self.skin = skin; needsLayout = true }
        if self.target != target { self.target = target; show(store.frame) }
        // The bar beside a fader repeats what the channel already says; the others stand alone.
        setAccessibilityElement(style == .horizontal)
    }
    func end() {
        store?.setWatching(self, false); store = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil
    }

    // MARK: Visibility

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshWatching() }
            }
        }
        refreshWatching()
    }
    private func refreshWatching() {
        guard let store else { return }
        store.setWatching(self, window.map { $0.occlusionState.contains(.visible) || UIPreview.isActive } ?? false)
    }

    // MARK: Drawing

    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }
    override func layout() {
        super.layout()
        let p = VMTheme.p
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        layer?.contents = LevelMeterArtwork.image(bounds.size, scale: scale, style: style, skin: skin)
        layer?.borderWidth = style == .vertical ? 1 : 0; layer?.borderColor = NSColor(theme: p.border).cgColor
        for cover in covers { cover.backgroundColor = NSColor(theme: p.meterTrack).cgColor }
        CATransaction.commit()
        drawn = Drawn()
        if let store { show(store.frame) }
    }

    /// Distance from the quiet end in points; nil: nothing to show.
    private func position(_ db: Float, from floor: Float) -> CGFloat? {
        guard db.isFinite, db > floor else { return nil }
        switch style {
        case .vertical: return bounds.height - FaderTravel.y(min(6, db), height: bounds.height)
        case .horizontal: return bounds.width * CGFloat(min(1, (db + 60) / 66))
        }
    }
    func show(_ frame: MixerMeterStore.Frame) {
        guard bounds.width > 6, bounds.height > 4 else { return }
        let level = frame.level(target), scale = scale
        func pixels(_ db: Float, _ floor: Float) -> Int32 { position(db, from: floor).map { Int32(($0 * scale).rounded()) } ?? 0 }
        let peakFloor: Float = style == .vertical ? -59 : -60, limit: Float = style == .vertical ? -0.5 : .infinity
        let next = Drawn(bars: SIMD2(pixels(level.leftRMSDB, -60), pixels(level.rightRMSDB, -60)),
                         peaks: SIMD2(pixels(level.leftPeakDB, peakFloor), pixels(level.rightPeakDB, peakFloor)),
                         hot: SIMD2(level.leftPeakDB > limit ? 1 : 0, level.rightPeakDB > limit ? 1 : 0))
        guard next != drawn else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for side in 0..<2 {
            let lane = LevelMeterArtwork.lane(side, bounds.size, scale, style)
            if next.bars[side] != drawn.bars[side] {
                let end = CGFloat(next.bars[side]) / scale
                covers[side].frame = style == .vertical ? CGRect(x: lane.minX, y: end, width: lane.width, height: max(0, bounds.height - end))
                                                        : CGRect(x: end, y: lane.minY, width: max(0, bounds.width - end), height: lane.height)
            }
            if next.peaks[side] != drawn.peaks[side] {
                let end = CGFloat(next.peaks[side]) / scale
                peaks[side].isHidden = next.peaks[side] == 0
                peaks[side].frame = style == .vertical ? CGRect(x: lane.minX, y: end - 1, width: lane.width, height: 2)
                                                       : CGRect(x: max(0, end - 1.5), y: lane.minY, width: 1.5, height: lane.height)
            }
            if next.hot[side] != drawn.hot[side] || drawn.bars[side] < 0 { peaks[side].backgroundColor = NSColor(theme: next.hot[side] == 1 ? VMTheme.p.meterHigh : VMTheme.p.meterPeak).cgColor }
        }
        CATransaction.commit()
        drawn = next
    }
}

/// The scale at full level, shared by all meters of one size.
@MainActor private enum LevelMeterArtwork {
    private struct Key: Hashable { let width, height, scale: CGFloat; let style: LevelMeterView.Style; let skin: AppSkin }
    private static var cache: [Key: CGImage] = [:]

    /// Bar of one channel, on whole pixels: a cover with a soft edge would let the scale shine
    /// through. Channel 0 is the left or the upper one.
    static func lane(_ side: Int, _ size: CGSize, _ scale: CGFloat, _ style: LevelMeterView.Style) -> CGRect {
        func snapped(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        switch style {
        case .vertical:
            let bar = snapped((size.width - 5) / 2 - 0.01)
            return CGRect(x: side == 0 ? 2 : size.width - 2 - bar, y: 0, width: bar, height: size.height)
        case .horizontal:
            let bar = snapped((size.height - 1) / 2 - 0.01)
            return CGRect(x: 0, y: side == 0 ? size.height - bar : 0, width: size.width, height: bar)
        }
    }
    static func image(_ size: CGSize, scale: CGFloat, style: LevelMeterView.Style, skin: AppSkin) -> CGImage? {
        let key = Key(width: size.width, height: size.height, scale: scale, style: style, skin: skin)
        if let hit = cache[key] { return hit }
        guard size.width > 6, size.height > 4,
              let context = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let p = VMTheme.p
        func fill(_ rect: CGRect, _ colour: Color) { context.setFillColor(NSColor(theme: colour).cgColor); context.fill(rect) }
        fill(CGRect(origin: .zero, size: size), p.meterTrack)
        func snapped(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        for side in 0..<2 {
            let lane = lane(side, size, scale, style)
            switch style {
            case .vertical:
                let yellow = snapped(size.height - FaderTravel.y(-12, height: size.height)), red = snapped(size.height - FaderTravel.y(-1, height: size.height))
                fill(CGRect(x: lane.minX, y: 1, width: lane.width, height: yellow - 1), p.meterLow)
                fill(CGRect(x: lane.minX, y: yellow, width: lane.width, height: red - yellow), p.meterMid)
                fill(CGRect(x: lane.minX, y: red, width: lane.width, height: size.height - red), p.meterHigh)
            case .horizontal:
                let yellow = snapped(size.width * 48 / 66), red = snapped(size.width * 59 / 66)
                fill(CGRect(x: 0, y: lane.minY, width: yellow, height: lane.height), p.meterLow)
                fill(CGRect(x: yellow, y: lane.minY, width: red - yellow, height: lane.height), p.meterMid)
                fill(CGRect(x: red, y: lane.minY, width: size.width - red, height: lane.height), p.meterHigh)
            }
        }
        if style == .vertical, p.meter == .segments {
            for y in stride(from: CGFloat(3), to: size.height, by: 4) { fill(CGRect(x: 0, y: size.height - y - 1.2, width: size.width, height: 1.2), p.meterTrack) }
        }
        if cache.count > 24 { cache.removeAll() } // Window resizing passes through many sizes.
        let image = context.makeImage()
        cache[key] = image
        return image
    }
}
