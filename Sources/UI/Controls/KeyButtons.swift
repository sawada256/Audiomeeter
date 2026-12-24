import SwiftUI
import AppKit

/// The one definition of how a push button looks in each skin. SwiftUI and AppKit
/// buttons both use it, so an EQ key, a routing key and a dialog key always match.
struct KeyStyle: Equatable {
    var fill: Color, border: Color, text: Color
    var glow: Color?
    static func resolve(active: Bool, color: Color, soft: Bool = false) -> KeyStyle {
        let p = VMTheme.p
        guard active else {
            // `soft`: processing kept running but bypassed; lighter than a plain OFF.
            return KeyStyle(fill: soft ? p.raised : p.off, border: soft ? p.textDim : p.border.opacity(p.button == .flat ? 0.55 : 1), text: soft ? p.text : p.offText)
        }
        switch p.button {
        case .lit: return KeyStyle(fill: color.opacity(0.24), border: color, text: color, glow: color)
        case .lamp: return KeyStyle(fill: color, border: .black.opacity(0.45), text: p.onText)
        case .flat: return KeyStyle(fill: color, border: .black.opacity(0.35), text: p.onText)
        }
    }
}

/// Key cap drawing shared by every SwiftUI button.
struct KeyCap: View {
    let style: KeyStyle
    var pressed = false
    var body: some View {
        let shape = VMTheme.shape
        ZStack {
            shape.fill(style.fill)
            if VMTheme.p.button == .lamp {
                // A moulded cap: light catches the upper edge, unless it is pushed in.
                shape.fill(LinearGradient(colors: [.white.opacity(pressed ? 0 : 0.13), .clear, .black.opacity(pressed ? 0.05 : 0.14)], startPoint: .top, endPoint: .bottom))
            }
            if pressed { shape.fill(Color.black.opacity(0.18)) }
            shape.strokeBorder(style.border, lineWidth: 1)
        }
    }
}

/// Routing, mute/solo and other on/off keys of a strip.
public struct LEDButton: View {
    public let label: String
    public let isActive: Bool
    public let activeColor: Color
    public let action: () -> Void
    public var fontSize: CGFloat = 10
    var height: CGFloat = 20
    /// For assistive technology, where the legend alone does not say what the key does.
    var name: String?

    public init(label: String, isActive: Bool, activeColor: Color, fontSize: CGFloat = 10, height: CGFloat = 20, name: String? = nil, action: @escaping () -> Void) {
        self.name = name; self.label = label; self.isActive = isActive; self.activeColor = activeColor
        self.fontSize = fontSize; self.height = height; self.action = action
    }
    public var body: some View {
        Button(action: action) {
            Text(label).font(VMTheme.font(VMTheme.skin == .studio ? fontSize + 1 : fontSize, .bold, digits: VMTheme.skin == .console))
                .lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 2)
        }
        .buttonStyle(KeyButtonStyle(active: isActive, color: activeColor, height: height))
        .accessibilityLabel(name ?? label).accessibilityValue(isActive ? "ON" : "OFF")
    }
}

struct KeyButtonStyle: ButtonStyle {
    var active = false
    var color: Color = VMTheme.on
    var height: CGFloat = 20
    func makeBody(configuration: Configuration) -> some View {
        let style = KeyStyle.resolve(active: active, color: color)
        configuration.label
            .foregroundStyle(style.text)
            .shadow(color: VMTheme.p.glow ? style.glow?.opacity(0.7) ?? .clear : .clear, radius: 3)
            .frame(maxWidth: .infinity).frame(height: height)
            .background(KeyCap(style: style, pressed: configuration.isPressed))
            .contentShape(Rectangle())
    }
}

/// Text buttons in dialogs, settings and tool windows.
struct VMButtonStyle: ButtonStyle {
    enum Role { case normal, primary, destructive }
    var role = Role.normal
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let p = VMTheme.p
        let fill: Color = role == .primary ? (p.isLight ? p.on : p.on) : p.raised
        let text: Color = role == .primary ? p.onText : role == .destructive ? VMTheme.danger : p.text
        configuration.label
            .font(VMTheme.font(compact ? 10.5 : 12, .semibold)).foregroundStyle(text).lineLimit(1)
            .padding(.horizontal, compact ? 7 : 12).frame(minHeight: compact ? 20 : 25)
            .background(KeyCap(style: KeyStyle(fill: fill, border: p.border, text: text), pressed: configuration.isPressed))
            .contentShape(Rectangle()).opacity(enabled ? 1 : 0.4)
    }
}
extension ButtonStyle where Self == VMButtonStyle {
    static var vm: VMButtonStyle { VMButtonStyle() }
    static var vmCompact: VMButtonStyle { VMButtonStyle(compact: true) }
    static var vmPrimary: VMButtonStyle { VMButtonStyle(role: .primary) }
    static var vmDestructive: VMButtonStyle { VMButtonStyle(role: .destructive, compact: true) }
}

/// Keys with a secondary action: left click switches, right click opens the editor
/// directly, without a context-menu step.
struct DualActionButton: NSViewRepresentable {
    let title: String
    let isActive: Bool
    let onLeftClick: () -> Void
    let onRightClick: () -> Void
    var fontSize: CGFloat = 10
    var activeColor: Color = VMTheme.on
    /// Appearance while OFF: `.soft` (latency-preserving bypass) or `.off`.
    var inactiveStyle: InactiveStyle = .off
    var tip = L10n.text("左クリック: ON/OFF、右クリック: 編集")
    enum InactiveStyle { case off, soft }
    func makeNSView(context: Context) -> ActionButton { ActionButton() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ActionButton, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: proposal.height ?? 20)
    }
    func updateNSView(_ view: ActionButton, context: Context) {
        view.left = onLeftClick; view.right = onRightClick
        // The parent views observe all of AppState, so this runs for every button on
        // every published change. Restyle only when something it shows changed.
        let look = ActionButton.Look(title: title, isActive: isActive, fontSize: fontSize, style: .resolve(active: isActive, color: activeColor, soft: inactiveStyle == .soft),
                                     tip: tip, skin: VMTheme.skin)
        guard view.look != look else { return }
        view.look = look
        let size = VMTheme.skin == .studio ? fontSize + 1 : fontSize
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center; paragraph.lineBreakMode = .byTruncatingTail
        view.cell?.lineBreakMode = .byTruncatingTail
        view.attributedTitle = NSAttributedString(string: title, attributes: [.font: VMTheme.nsFont(size, .bold), .foregroundColor: NSColor(theme: look.style.text), .paragraphStyle: paragraph])
        view.layer?.cornerRadius = VMTheme.corner
        view.layer?.backgroundColor = NSColor(theme: look.style.fill).cgColor
        view.layer?.borderColor = NSColor(theme: look.style.border).cgColor
        view.toolTip = look.tip
        view.setAccessibilityLabel(title); view.setAccessibilityValue(isActive ? "ON" : "OFF")
    }
    /// Keeps long names clear of the key's border.
    final class PaddedCell: NSButtonCell {
        override func titleRect(forBounds rect: NSRect) -> NSRect { super.titleRect(forBounds: rect.insetBy(dx: 4, dy: 0)) }
        override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in view: NSView) -> NSRect {
            super.drawTitle(title, withFrame: frame.intersection(view.bounds.insetBy(dx: 4, dy: 0)), in: view)
        }
    }
    final class ActionButton: NSButton {
        override class var cellClass: AnyClass? { get { PaddedCell.self } set {} }
        var left: (() -> Void)?, right: (() -> Void)?
        /// Everything updateNSView draws from, as last applied.
        struct Look: Equatable { var title: String; var isActive: Bool; var fontSize: CGFloat; var style: KeyStyle; var tip: String; var skin: AppSkin }
        var look: Look?
        init() {
            super.init(frame: .zero); setButtonType(.momentaryChange); isBordered = false
            wantsLayer = true; layer?.borderWidth = 1
            target = self; action = #selector(pressed)
            setAccessibilityCustomActions([NSAccessibilityCustomAction(name: L10n.text("編集")) { [weak self] in self?.right?(); return true }])
        }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        @objc private func pressed() { left?() }
        override func rightMouseDown(with event: NSEvent) { right?() }
        override func accessibilityPerformShowMenu() -> Bool { right?(); return true }
    }
}
