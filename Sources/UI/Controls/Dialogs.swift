import SwiftUI
import AppKit

/// Everything that opens on top of the mixer. One enum, so a dialog survives a language
/// or skin change (the views are rebuilt, the stack is not) and never opens twice.
enum MixerDialog: Hashable, Identifiable {
    case eq(BusID), limiter(BusID), meters(BusID)
    case inserts(InsertTarget), pluginPicker(InsertTarget, InsertPosition)
    case apps(StripID)
    case signalOrder, settings, guide
    var id: Self { self }
}

@MainActor final class DialogCenter: ObservableObject {
    static let shared = DialogCenter()
    /// Bottom to top. Only the top one is interactive.
    @Published private(set) var stack: [MixerDialog] = []
    func show(_ dialog: MixerDialog) { if !stack.contains(dialog) { stack.append(dialog) } }
    func close() { if !stack.isEmpty { stack.removeLast() } }
    func close(_ dialog: MixerDialog) { stack.removeAll { $0 == dialog } }
    func replaceTop(with dialog: MixerDialog) { if !stack.isEmpty { stack.removeLast() }; show(dialog) }
}

/// Dims the mixer and shows the open dialogs. Clicking the dimmed mixer, Esc, or the
/// close button closes the top dialog.
///
/// These used to be sheets. A sheet is a separate window: AppKit swallows clicks on the
/// parent, so clicking beside it could never close it, and each one drew its own frame.
struct DialogOverlay: View {
    @ObservedObject var center = DialogCenter.shared
    @ObservedObject var appState: AppState
    var body: some View {
        GeometryReader { area in
            ZStack {
                ForEach(center.stack) { dialog in
                    let top = dialog == center.stack.last && appState.audioError == nil
                    DialogBackdrop(interactive: top) { center.close(dialog) }
                        .background(Color.black.opacity(VMTheme.p.isLight ? 0.42 : 0.55))
                    content(dialog)
                        .environment(\.dialogArea, CGSize(width: area.size.width - 32, height: area.size.height - 32))
                        .allowsHitTesting(top)
                }
                if let error = appState.audioError {
                    DialogBackdrop(interactive: true) { appState.audioError = nil }.background(Color.black.opacity(VMTheme.p.isLight ? 0.42 : 0.55))
                    DialogFrame(title: L10n.text("オーディオ"), width: 460, close: { appState.audioError = nil }) {
                        VStack(alignment: .trailing, spacing: 14) {
                            Text(error).font(VMTheme.fontBody).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            Button("OK") { appState.audioError = nil }.buttonStyle(.vmPrimary).keyboardShortcut(.defaultAction)
                        }.padding(18)
                    }.environment(\.dialogArea, CGSize(width: area.size.width - 32, height: area.size.height - 32))
                }
            }
            .frame(width: area.size.width, height: area.size.height)
        }
        .allowsHitTesting(!center.stack.isEmpty || appState.audioError != nil)
    }
    @ViewBuilder private func content(_ dialog: MixerDialog) -> some View {
        switch dialog {
        case .eq(let bus): EQWindowView(appState: appState, bus: bus)
        case .limiter(let bus): LimiterSettingsView(appState: appState, bus: bus)
        case .meters(let bus): MetersView(appState: appState, bus: bus).id(bus)
        case .inserts(let target): InsertRackView(appState: appState, target: target)
        case .pluginPicker(let target, let position): PluginPickerView(appState: appState, target: target, position: position)
        case .apps(let strip): AppTrimView(appState: appState, strip: strip)
        case .signalOrder: BusOrderSettingsView(appState: appState)
        case .settings: SettingsView(appState: appState)
        case .guide: InfoSheetView()
        }
    }
}

private struct DialogAreaKey: EnvironmentKey { static let defaultValue = CGSize(width: 1000, height: 600) }
extension EnvironmentValues {
    /// Room a dialog may use inside the window.
    var dialogArea: CGSize {
        get { self[DialogAreaKey.self] }
        set { self[DialogAreaKey.self] = newValue }
    }
}

/// AppKit view, not a tap gesture: it also has to stop wheel and right-click events from
/// reaching the faders and pads underneath, which are AppKit views themselves.
private struct DialogBackdrop: NSViewRepresentable {
    let interactive: Bool
    let close: () -> Void
    func makeNSView(context: Context) -> Backdrop { Backdrop() }
    func updateNSView(_ view: Backdrop, context: Context) { view.close = close; view.interactive = interactive }
    static func dismantleNSView(_ view: Backdrop, coordinator: ()) { view.stopMonitoring() }
    final class Backdrop: NSView {
        var close: (() -> Void)?
        var interactive = false
        private var monitor: Any?
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(L10n.text("ダイアログを閉じる"))
        }
        required init?(coder: NSCoder) { fatalError() }
        /// The click that merely activates the window must not close the dialog.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { if interactive { window?.makeFirstResponder(nil); close?() } }
        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
        override func magnify(with event: NSEvent) {}
        override func accessibilityPerformPress() -> Bool { close?(); return true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.interactive, event.window === self.window, event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return event }
                // Esc first cancels what is being typed or recorded.
                if let text = self.window?.firstResponder as? NSTextView {
                    if text.hasMarkedText() { return event }
                    NotificationCenter.default.post(name: .vmCancelEditing, object: nil)
                    self.window?.makeFirstResponder(nil); return nil
                }
                if let recorder = self.window?.firstResponder as? ShortcutRecorder.RecorderButton, recorder.recording { return event }
                self.close?(); return nil
            }
        }
        func stopMonitoring() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}

/// Clicks on empty parts of a dialog end here instead of reaching the backdrop.
private struct ClickShield: NSViewRepresentable {
    func makeNSView(context: Context) -> Shield { Shield() }
    func updateNSView(_ view: Shield, context: Context) {}
    final class Shield: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(nil) }
        override func rightMouseDown(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
    }
}

/// Frame of every dialog: title row with the close button, then the content.
struct DialogFrame<Accessory: View, Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var width: CGFloat
    /// nil: as tall as the content.
    var height: CGFloat? = nil
    var close: () -> Void = { MainActor.assumeIsolated { DialogCenter.shared.close() } }
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content
    @Environment(\.dialogArea) private var area
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(VMTheme.fontHeading).foregroundStyle(VMTheme.textPrimary).lineLimit(1)
                if let subtitle { Text(subtitle).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary).lineLimit(1) }
                Spacer(minLength: 8)
                accessory()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.vm).help(L10n.text("閉じる（Esc、またはダイアログの外をクリック）")).accessibilityLabel(L10n.text("閉じる"))
            }
            .padding(.leading, 16).padding(.trailing, 10).frame(height: 44)
            .background(VMTheme.panelBackgroundDark)
            Rectangle().fill(VMTheme.panelBorder).frame(height: 1)
            content()
        }
        .frame(width: min(width, area.width))
        // A fixed height must not also get a maximum: that frame would fill the window.
        .frame(height: height.map { min($0, area.height) })
        .fixedSize(horizontal: false, vertical: height == nil)
        .background(VMTheme.panelBackground)
        .background(ClickShield())
        .clipShape(RoundedRectangle(cornerRadius: VMTheme.panelCorner))
        .overlay(RoundedRectangle(cornerRadius: VMTheme.panelCorner).strokeBorder(VMTheme.panelBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 18, y: 6)
        .foregroundStyle(VMTheme.textPrimary)
        .toggleStyle(.vm)
    }
}
extension DialogFrame where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, width: CGFloat, height: CGFloat? = nil, close: @escaping () -> Void = { MainActor.assumeIsolated { DialogCenter.shared.close() } }, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, width: width, height: height, close: close, accessory: { EmptyView() }, content: content)
    }
}

// MARK: - Form rows

/// Titled group of settings.
struct SettingsSection<Content: View>: View {
    let title: String
    var note: String? = nil
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(VMTheme.font(12.5, .bold)).foregroundStyle(VMTheme.textPrimary).padding(.bottom, 7)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(VMTheme.panelBackgroundDark, in: RoundedRectangle(cornerRadius: VMTheme.panelCorner))
                .overlay(RoundedRectangle(cornerRadius: VMTheme.panelCorner).strokeBorder(VMTheme.panelBorder, lineWidth: 1))
            if let note { SettingsNote(note).padding(.top, 6) }
        }
    }
}
struct SettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary).fixedSize(horizontal: false, vertical: true) }
}
/// Name on the left, control on the right, explanation underneath.
struct SettingsRow<Control: View>: View {
    let title: String
    var note: String? = nil
    @ViewBuilder var control: () -> Control
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(VMTheme.fontBody).foregroundStyle(VMTheme.textPrimary)
                if let note { SettingsNote(note) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
    }
}
struct SettingsToggle: View {
    let title: String
    var note: String? = nil
    @Binding var isOn: Bool
    init(_ title: String, note: String? = nil, isOn: Binding<Bool>) { self.title = title; self.note = note; self._isOn = isOn }
    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).multilineTextAlignment(.leading)
                if let note { SettingsNote(note).multilineTextAlignment(.leading) }
            }
        }.toggleStyle(.vmTrailing)
    }
}
