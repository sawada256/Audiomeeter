import SwiftUI
import AppKit

// MARK: - Skins

/// The three looks of the mixer. Every colour, corner, font and control shape comes from
/// the selected skin; no view may use system colours or native controls of its own.
public enum AppSkin: String, CaseIterable, Identifiable {
    /// The original dark blue console with lit legends.
    case console
    /// A hardware desk: enamelled graphite panels, engraved ivory legends, solid lamp
    /// buttons, coloured knob caps and a tape "scribble strip" per channel.
    case studio
    /// Flat mid-grey session view: no gradients, no glow, solid blocks of colour.
    case live
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .console: return L10n.text("コンソール")
        case .studio: return L10n.text("スタジオデスク")
        case .live: return L10n.text("ライブ")
        }
    }
    var summary: String {
        switch self {
        case .console: return L10n.text("従来の画面。濃紺のパネルに点灯文字")
        case .studio: return L10n.text("実機の卓。黒鉛色のパネル、刻印文字、ランプ式ボタン")
        case .live: return L10n.text("DAWのセッション画面風。明るいグレーで平面的")
        }
    }
}

/// Selected skin, kept with the other display preferences (not in the mixer settings).
public final class ThemeStore: ObservableObject {
    public static let shared = ThemeStore()
    private static let key = "AudiomeeterSkin"
    @Published public private(set) var skin: AppSkin
    /// Read by every VMTheme token, so it is a plain stored value, not a lookup.
    fileprivate(set) var palette: SkinPalette
    private init() {
        let saved = Self.argument ?? UserDefaults.standard.string(forKey: Self.key).flatMap(AppSkin.init) ?? .console
        skin = saved; palette = .make(saved)
    }
    /// `--skin studio` forces a skin for one run (visual checks) without saving it.
    private static var argument: AppSkin? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--skin"), arguments.indices.contains(index + 1) else { return nil }
        return AppSkin(rawValue: arguments[index + 1])
    }
    public func select(_ next: AppSkin, save: Bool = true) {
        guard next != skin else { return }
        palette = .make(next) // Before `skin` publishes: views read the palette when they rebuild.
        skin = next
        if save { UserDefaults.standard.set(next.rawValue, forKey: Self.key) }
    }
}

enum ButtonLook { case lit, lamp, flat }
enum FaderLook { case neon, cap, flat }
enum KnobLook { case pointer, cap, arc }
enum MeterLook { case smooth, segments }

struct SkinPalette {
    // Surfaces
    var background, stripTop, stripBottom, border, inset, raised: Color
    /// Dark glass behind graphs, pads and meters, with its own text and grid colours.
    var display, displayText, displayGrid: Color
    var hardwareHeader, virtualHeader, masterHeader: Color
    // Text
    var text, textDim, accent, virtualText: Color
    // Function colours
    var busA, busB, mute, solo, on: Color
    var onText: Color
    var off, offText: Color
    // Fader / knob
    var track, capTop, capBottom, capLine: Color
    // Meters
    var meterLow, meterMid, meterHigh, meterPeak, meterTrack: Color
    // Shapes
    var corner: CGFloat
    var button: ButtonLook, fader: FaderLook, knob: KnobLook, meter: MeterLook
    var glow: Bool
    var tape: Bool
    var isLight: Bool

    static func hex(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
    static func make(_ skin: AppSkin) -> SkinPalette {
        switch skin {
        case .console:
            return SkinPalette(
                background: hex(0x14171c), stripTop: hex(0x21262e), stripBottom: hex(0x171a1f), border: hex(0x38404d), inset: hex(0x0a0d10), raised: hex(0x2a303a),
                display: hex(0x0b0e12), displayText: hex(0x9aa3b0), displayGrid: .white.opacity(0.10),
                hardwareHeader: hex(0x1c2e3d), virtualHeader: hex(0x2e243d), masterHeader: hex(0x38291f),
                text: hex(0xebf0f5), textDim: hex(0x949ead), accent: hex(0x00d1ff), virtualText: hex(0xffc740),
                busA: hex(0x1ae07a), busB: hex(0xff9e1a), mute: hex(0xff3847), solo: hex(0xffd926), on: hex(0x00d1ff), onText: .black,
                off: hex(0x2e333d), offText: hex(0x828b99),
                track: hex(0x0d0f12), capTop: hex(0x475261), capBottom: hex(0x242933), capLine: hex(0x00d1ff),
                meterLow: hex(0x1fe661), meterMid: hex(0xffd91a), meterHigh: hex(0xff4040), meterPeak: .white, meterTrack: hex(0x07090b),
                corner: 3, button: .lit, fader: .neon, knob: .pointer, meter: .smooth, glow: true, tape: false, isLight: false)
        case .studio:
            return SkinPalette(
                background: hex(0x1d1d1b), stripTop: hex(0x3b3c39), stripBottom: hex(0x363734), border: hex(0x20201e), inset: hex(0x262725), raised: hex(0x4a4b47),
                display: hex(0x141513), displayText: hex(0xb5b09f), displayGrid: hex(0xe9e2cd).opacity(0.10),
                hardwareHeader: hex(0x2c2d2a), virtualHeader: hex(0x2c2d2a), masterHeader: hex(0x2c2d2a),
                text: hex(0xeee8d8), textDim: hex(0xaaa594), accent: hex(0xf0b73f), virtualText: hex(0xeee8d8),
                busA: hex(0x86b96a), busB: hex(0xe39a3b), mute: hex(0xd8503c), solo: hex(0xf0ca45), on: hex(0x7fa9c4), onText: hex(0x161613),
                off: hex(0x2a2b28), offText: hex(0xaaa594),
                track: hex(0x111210), capTop: hex(0xe7e1d0), capBottom: hex(0xb9b3a1), capLine: hex(0x23231f),
                meterLow: hex(0x7cc162), meterMid: hex(0xe8bf45), meterHigh: hex(0xdf4f3a), meterPeak: hex(0xf5eedb), meterTrack: hex(0x10110f),
                corner: 2, button: .lamp, fader: .cap, knob: .cap, meter: .segments, glow: false, tape: true, isLight: false)
        case .live:
            return SkinPalette(
                background: hex(0x8c8c8c), stripTop: hex(0xb3b3b3), stripBottom: hex(0xb3b3b3), border: hex(0x7a7a7a), inset: hex(0xc9c9c9), raised: hex(0xd6d6d6),
                display: hex(0x2b2b2b), displayText: hex(0xb8b8b8), displayGrid: .white.opacity(0.11),
                hardwareHeader: hex(0xc9c9c9), virtualHeader: hex(0xc9c9c9), masterHeader: hex(0xc9c9c9),
                text: hex(0x141414), textDim: hex(0x3d3d3d), accent: hex(0x0f5f8c), virtualText: hex(0x141414),
                busA: hex(0xffb532), busB: hex(0x5fd0de), mute: hex(0xf0533e), solo: hex(0x5b9dff), on: hex(0xffb532), onText: hex(0x101010),
                off: hex(0xd0d0d0), offText: hex(0x3d3d3d),
                track: hex(0x6f6f6f), capTop: hex(0x1e1e1e), capBottom: hex(0x1e1e1e), capLine: hex(0xffb532),
                meterLow: hex(0x5fd34a), meterMid: hex(0xf2c230), meterHigh: hex(0xf0533e), meterPeak: hex(0xe8e8e8), meterTrack: hex(0x2b2b2b),
                corner: 0, button: .flat, fader: .flat, knob: .arc, meter: .smooth, glow: false, tape: false, isLight: true)
        }
    }
}

// MARK: - Tokens

/// Colours, type and shapes of the selected skin.
public enum VMTheme {
    static var skin: AppSkin { ThemeStore.shared.skin }
    static var p: SkinPalette { ThemeStore.shared.palette }
    public static var colorScheme: ColorScheme { p.isLight ? .light : .dark }
    static var appearance: NSAppearance? { NSAppearance(named: p.isLight ? .aqua : .darkAqua) }

    // Surfaces
    public static var consoleBg: Color { p.background }
    public static var backgroundDark: Color { p.background }
    public static var stripBgTop: Color { p.stripTop }
    public static var stripBgBottom: Color { p.stripBottom }
    public static var panelBackground: Color { p.stripTop }
    public static var panelBackgroundDark: Color { p.stripBottom }
    public static var panelBorder: Color { p.border }
    /// Recessed wells: value readouts, menus, list rows.
    public static var grooveDark: Color { p.inset }
    public static var raised: Color { p.raised }
    public static var display: Color { p.display }
    public static var displayText: Color { p.displayText }
    public static var displayGrid: Color { p.displayGrid }
    public static var hwHeaderBg: Color { p.hardwareHeader }
    public static var virtualHeaderBg: Color { p.virtualHeader }
    public static var masterHeaderBg: Color { p.masterHeader }

    // Function colours
    public static var ledAActive: Color { p.busA }
    public static var ledBActive: Color { p.busB }
    public static var btnA: Color { p.busA }
    public static var btnB: Color { p.busB }
    public static var accentGreen: Color { p.busA }
    public static var ledMuteActive: Color { p.mute }
    public static var ledSoloActive: Color { p.solo }
    public static var ledInactive: Color { p.off }
    public static var ledInactiveText: Color { p.offText }
    /// Processing switched on (EQ, LIMIT, inserts).
    public static var on: Color { p.on }
    public static var onText: Color { p.onText }
    public static func bus(_ bus: BusID) -> Color { bus.isPhysical ? p.busA : p.busB }
    /// Bus colour for text on a panel: the light skin's lamp colours are too pale to read.
    public static func busText(_ bus: BusID) -> Color { p.isLight || p.tape ? p.text : Self.bus(bus) }
    public static var warning: Color { p.isLight ? SkinPalette.hex(0xa3420c) : p.busB }
    public static var danger: Color { p.isLight ? SkinPalette.hex(0xb3261a) : p.mute }

    // Fader and meters
    public static var faderTrack: Color { p.track }
    public static var faderCapTop: Color { p.capTop }
    public static var faderCapBottom: Color { p.capBottom }
    public static var faderCyanLine: Color { p.accent }
    public static var vuGreen: Color { p.meterLow }
    public static var vuYellow: Color { p.meterMid }
    public static var vuRed: Color { p.meterHigh }
    public static var vuPeakHold: Color { p.meterPeak }
    public static var vuBackground: Color { p.meterTrack }

    // Text
    public static var textPrimary: Color { p.text }
    public static var textSecondary: Color { p.textDim }
    public static var textAccent: Color { p.accent }
    public static var textGold: Color { p.virtualText }

    // Shape
    public static var corner: CGFloat { p.corner }
    public static var panelCorner: CGFloat { p.corner == 0 ? 0 : p.corner + 3 }
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: p.corner) }

    // Type. One family per skin: monospaced legends, engraved condensed capitals, or
    // plain interface text. `digits` keeps columns of numbers steady in every skin.
    public static func font(_ size: CGFloat, _ weight: Font.Weight = .medium, digits: Bool = false) -> Font {
        switch skin {
        case .console: return digits ? .system(size: size, weight: weight, design: .monospaced) : .system(size: size, weight: weight)
        case .studio: return digits ? .system(size: size, weight: weight).monospacedDigit() : .system(size: size, weight: weight).width(.condensed)
        case .live: return digits ? .system(size: size, weight: weight == .bold || weight == .black ? .semibold : .regular).monospacedDigit()
                                  : .system(size: size, weight: weight == .bold || weight == .black ? .semibold : .regular)
        }
    }
    static func nsFont(_ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSFont {
        switch skin {
        case .console: return .systemFont(ofSize: size, weight: weight)
        case .studio: return .systemFont(ofSize: size, weight: weight, width: .condensed)
        case .live: return .systemFont(ofSize: size, weight: weight.rawValue >= NSFont.Weight.semibold.rawValue ? .semibold : .regular)
        }
    }
    static func nsDigits(_ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSFont {
        skin == .console ? .monospacedSystemFont(ofSize: size, weight: weight) : .monospacedDigitSystemFont(ofSize: size, weight: weight)
    }
    /// Section legends: the console skin has always set them in monospaced capitals.
    public static var fontTitle: Font { skin == .console ? .system(size: 11, weight: .bold, design: .monospaced) : font(skin == .studio ? 12.5 : 11.5, .bold) }
    public static var fontSection: Font { skin == .console ? .system(size: 10, weight: .bold, design: .monospaced) : font(skin == .studio ? 11.5 : 11, .bold) }
    public static var fontLabel: Font { font(skin == .studio ? 10.5 : 9.5, .semibold) }
    public static var fontSmall: Font { skin == .console ? .system(size: 9, weight: .medium, design: .monospaced) : font(skin == .studio ? 10 : 9.5, .medium) }
    public static var fontSmallBold: Font { font(skin == .studio ? 10.5 : 9.5, .bold) }
    public static var fontDigit: Font { font(10, .bold, digits: true) }
    // Dialogs and settings
    public static var fontHeading: Font { font(15, .bold) }
    public static var fontBody: Font { font(12, .medium) }
    public static var fontNote: Font { font(11, .regular) }
}

extension NSColor {
    /// Resolved once per call; AppKit-drawn controls only call this while repainting.
    convenience init(theme color: Color) {
        let resolved = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        self.init(srgbRed: resolved.redComponent, green: resolved.greenComponent, blue: resolved.blueComponent, alpha: resolved.alphaComponent)
    }
}

/// Mixer geometry, computed once for the whole mixer so every fader has the same travel
/// and lines up. Strips narrow and widen smoothly with the window; only when the narrow
/// size does not fit does the mixer scroll.
public struct MixerLayout: Equatable {
    public var stripHeight: CGFloat
    public var stripWidth: CGFloat
    public var busWidth: CGFloat
    public var faderHeight: CGFloat
    /// Extra bus rows present in this layout.
    public var channelRow = false
    public var vuRow = false
    static let vuHeight: CGFloat = 52
    public static let controlsHeight: CGFloat = 204
    static let spacing: CGFloat = 2
    private typealias Widths = (strip: CGFloat, bus: CGFloat)
    /// `compact` lets the full 8 + 8 mixer fit a 13-inch screen without scrolling.
    private static let compact: Widths = (106, 67), narrow: Widths = (122, 76), regular: Widths = (150, 88), wide: Widths = (196, 124)
    private static func total(_ size: Widths, _ strips: Int, _ buses: Int) -> CGFloat { CGFloat(strips) * (size.strip + spacing) + CGFloat(buses) * (size.bus + spacing) + 20 }
    static func minimumWidth(strips: Int, buses: Int, compact small: Bool) -> CGFloat { total(small ? compact : narrow, strips, buses) }

    static func fit(_ available: CGSize, strips: Int, buses: Int, channelRow: Bool = false, vuRow: Bool = false) -> MixerLayout {
        func blend(_ a: Widths, _ b: Widths) -> Widths {
            let from = total(a, strips, buses), to = total(b, strips, buses), t = min(1, max(0, (available.width - from) / max(1, to - from)))
            return ((a.strip + (b.strip - a.strip) * t).rounded(.down), (a.bus + (b.bus - a.bus) * t).rounded(.down))
        }
        let size = available.width < total(narrow, strips, buses) ? blend(compact, narrow) : available.width < total(regular, strips, buses) ? blend(narrow, regular) : blend(regular, wide)
        // Everything above and below the fader, for the taller of the two strip kinds.
        let fixed: CGFloat = max(392, 356 + (channelRow ? 22 : 0) + (vuRow ? vuHeight + 6 : 0))
        let height = max(fixed + 110, min(fixed + 460, available.height - 12))
        return MixerLayout(stripHeight: height, stripWidth: size.strip, busWidth: size.bus, faderHeight: height - fixed, channelRow: channelRow, vuRow: vuRow)
    }
    static let standard = MixerLayout.fit(CGSize(width: 1260, height: 584), strips: 5, buses: 5)
}

private struct MixerLayoutKey: EnvironmentKey { static let defaultValue = MixerLayout.standard }
extension EnvironmentValues {
    var mixerLayout: MixerLayout {
        get { self[MixerLayoutKey.self] }
        set { self[MixerLayoutKey.self] = newValue }
    }
}
