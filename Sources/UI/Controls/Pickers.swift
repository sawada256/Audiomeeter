import SwiftUI
import AppKit

/// Label of every drop-down in the app: text on the left, ONE chevron on the right.
/// The chevron is ours and the menu's own indicator is hidden, because a borderless
/// Menu adds a second indicator whose side depends on the label's layout.
struct VMMenuLabel: View {
    var text: String
    var systemImage: String? = nil
    var colour: Color = VMTheme.textPrimary
    var background: Color = VMTheme.grooveDark
    var font: Font = VMTheme.font(11, .medium)
    var height: CGFloat = 22
    var centred = false
    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 10)) }
            if centred { Spacer(minLength: 0) }
            Text(text).font(font).lineLimit(1).minimumScaleFactor(0.82).truncationMode(.tail)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(VMTheme.textSecondary)
        }
        .foregroundStyle(colour)
        .padding(.leading, 6).padding(.trailing, 5).frame(maxWidth: .infinity).frame(height: height)
        .background(background, in: VMTheme.shape)
        .overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

/// The only drop-down container used by the app.
struct VMMenu<Label: View, Content: View>: View {
    @ViewBuilder var content: () -> Content
    @ViewBuilder var label: () -> Label
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Menu(content: content, label: label).menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).opacity(enabled ? 1 : 0.4)
    }
}

/// Choice from a list, shown as a drop-down with a check mark on the current item.
struct VMPicker<Value: Hashable>: View {
    var label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var width: CGFloat? = nil
    var compact = false
    var placeholder = "—"
    init(_ label: String, selection: Binding<Value>, options: [(value: Value, title: String)], width: CGFloat? = nil, compact: Bool = false, placeholder: String = "—") {
        self.label = label; self._selection = selection; self.options = options; self.width = width; self.compact = compact; self.placeholder = placeholder
    }
    var body: some View {
        let current = options.first { $0.value == selection }?.title ?? placeholder
        VMMenu {
            ForEach(options.indices, id: \.self) { index in
                Button { selection = options[index].value } label: {
                    if options[index].value == selection { Label(options[index].title, systemImage: "checkmark") } else { Text(options[index].title) }
                }
            }
        } label: { VMMenuLabel(text: current, font: VMTheme.font(compact ? 10 : 11.5, .medium), height: compact ? 18 : 23) }
        .frame(width: width).accessibilityLabel(label).accessibilityValue(current)
    }
}

/// A few exclusive choices side by side.
struct VMSegmented<Value: Hashable>: View {
    var label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var tint: ((Value) -> Color)? = nil
    var height: CGFloat = 23
    var fontSize: CGFloat = 11
    init(_ label: String, selection: Binding<Value>, options: [(value: Value, title: String)], height: CGFloat = 23, fontSize: CGFloat = 11, tint: ((Value) -> Color)? = nil) {
        self.label = label; self._selection = selection; self.options = options; self.height = height; self.fontSize = fontSize; self.tint = tint
    }
    var body: some View {
        HStack(spacing: 1) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                Button { selection = option.value } label: {
                    Text(option.title).font(VMTheme.font(fontSize, .semibold)).lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 6)
                }
                .buttonStyle(KeyButtonStyle(active: option.value == selection, color: tint?(option.value) ?? VMTheme.on, height: height))
                .accessibilityAddTraits(option.value == selection ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

/// On/off switch drawn in the skin; replaces native checkboxes and switches.
struct VMToggleStyle: ToggleStyle {
    var trailing = false
    @Environment(\.isEnabled) private var enabled
    private func track(_ on: Bool) -> some View {
        let p = VMTheme.p, corner: CGFloat = p.corner == 0 ? 0 : 7
        return ZStack(alignment: on ? .trailing : .leading) {
            RoundedRectangle(cornerRadius: corner).fill(on ? p.on.opacity(p.button == .lit ? 0.35 : 1) : p.off)
            RoundedRectangle(cornerRadius: corner).strokeBorder(on && p.button == .lit ? p.on : p.border, lineWidth: 1)
            RoundedRectangle(cornerRadius: max(0, corner - 2)).fill(on ? (p.button == .lit ? p.on : p.onText) : p.textDim).frame(width: 10, height: 10).padding(2.5)
        }.frame(width: 28, height: 15)
    }
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 8) {
                if trailing { configuration.label; Spacer(minLength: 8); track(configuration.isOn) } else { track(configuration.isOn); configuration.label }
            }.font(VMTheme.fontBody).foregroundStyle(VMTheme.textPrimary).contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.4)
        .accessibilityAddTraits(.isToggle).accessibilityValue(configuration.isOn ? "ON" : "OFF")
    }
}
extension ToggleStyle where Self == VMToggleStyle {
    static var vm: VMToggleStyle { VMToggleStyle() }
    static var vmTrailing: VMToggleStyle { VMToggleStyle(trailing: true) }
}

/// Text entry in the skin.
struct VMTextField: View {
    let prompt: String
    @Binding var text: String
    var icon: String? = nil
    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 11)).foregroundStyle(VMTheme.textSecondary) }
            TextField("", text: $text, prompt: Text(prompt).foregroundColor(VMTheme.textSecondary)).textFieldStyle(.plain)
                .font(VMTheme.fontBody).foregroundStyle(VMTheme.textPrimary)
        }
        .padding(.horizontal, 7).frame(height: 25)
        .background(VMTheme.grooveDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }
}

/// The list of devices, identical on input strips and buses.
struct DeviceMenuItems: View {
    let devices: [AudioDeviceInfo]
    let currentUID: String?
    let select: (AudioDeviceInfo?) -> Void
    var body: some View {
        Button { select(nil) } label: { if currentUID == nil { Label(L10n.text("使用しない"), systemImage: "checkmark") } else { Text(L10n.text("使用しない")) } }
        Divider()
        ForEach(devices) { device in
            Button { select(device) } label: {
                if device.uid == currentUID { Label(device.name, systemImage: "checkmark") } else { Text(device.name) }
            }
        }
    }
}

/// Input device choice of a strip.
struct DeviceMenu: View {
    let devices: [AudioDeviceInfo]
    let currentUID: String?
    /// Shown instead of the name while the assigned device is unplugged.
    let disconnected: String?
    let placeholder: String
    var background: Color
    let select: (AudioDeviceInfo?) -> Void
    var body: some View {
        let current = devices.first { $0.uid == currentUID }
        let text = current?.name ?? disconnected ?? placeholder
        VMMenu { DeviceMenuItems(devices: devices, currentUID: currentUID, select: select) } label: {
            VMMenuLabel(text: text, colour: current != nil ? VMTheme.textPrimary : VMTheme.textSecondary, background: background, font: VMTheme.font(10, .medium))
        }
        .help(text)
    }
}

/// L/R physical channel choice. With two channels or fewer there is nothing to choose: it then
/// only shows them, in the same place and size.
struct ChannelPairMenu: View {
    let name: String
    let count: Int
    let left: Int, right: Int
    /// `true` = left.
    let set: (Bool, Int) -> Void
    let setPair: (Int) -> Void
    private var text: String { count == 0 ? "—" : left == right ? "CH \(left + 1)" : "CH \(left + 1)/\(right + 1)" }
    private func title(_ channel: Int) -> String { "\(channel + 1)" }
    var body: some View {
        VMMenu {
            Section(L10n.text("ステレオペア")) {
                ForEach(Array(stride(from: 0, to: max(0, count - 1), by: 2)), id: \.self) { first in
                    Button { setPair(first) } label: { row("\(first + 1) – \(first + 2)", left == first && right == first + 1) }
                }
            }
            Menu(L10n.text("左 L")) { ForEach(0..<count, id: \.self) { channel in Button { set(true, channel) } label: { row(title(channel), left == channel) } } }
            Menu(L10n.text("右 R")) { ForEach(0..<count, id: \.self) { channel in Button { set(false, channel) } label: { row(title(channel), right == channel) } } }
        } label: {
            Text(text).font(VMTheme.font(9.5, .semibold, digits: true)).lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(count > 2 ? VMTheme.textPrimary : VMTheme.textSecondary)
                .padding(.horizontal, 3).frame(maxWidth: .infinity).frame(height: 18)
                .background(VMTheme.grooveDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1)).contentShape(Rectangle())
        }
        .allowsHitTesting(count > 2)
        .accessibilityLabel(L10n.text("{0} の出力チャンネル", [name]))
        .accessibilityValue(left == right ? "\(left + 1)" : "\(left + 1), \(right + 1)")
        .help(L10n.text("このバスの音を出す左右の物理チャンネル。同じチャンネルを選ぶとモノラルに合成します"))
    }
    @ViewBuilder private func row(_ text: String, _ selected: Bool) -> some View {
        if selected { Label(text, systemImage: "checkmark") } else { Text(text) }
    }
}
