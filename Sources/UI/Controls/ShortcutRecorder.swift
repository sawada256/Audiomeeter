import SwiftUI
import AppKit

/// Field that records a key combination.
struct ShortcutRecorder: NSViewRepresentable {
    @Binding var shortcut: MixerShortcut?
    var clearAllowed = true
    func makeNSView(context: Context) -> RecorderButton { RecorderButton() }
    func updateNSView(_ view: RecorderButton, context: Context) {
        view.current = shortcut; view.changed = { shortcut = $0 }; view.clearAllowed = clearAllowed
        if !view.recording { view.show(shortcut?.displayName ?? L10n.text("キーを設定…")) } else { view.show(view.shown) }
        view.toolTip = clearAllowed ? L10n.text("クリックしてキーを設定。右クリックで解除") : L10n.text("クリックして表示キーを設定")
    }
    final class RecorderButton: NSButton {
        var current: MixerShortcut?, changed: ((MixerShortcut?) -> Void)?
        var clearAllowed = true, recording = false
        private(set) var shown = ""
        init() { super.init(frame: .zero); isBordered = false; wantsLayer = true; layer?.borderWidth = 1; target = self; action = #selector(record) }
        func show(_ text: String) {
            shown = text
            let style = KeyStyle.resolve(active: recording, color: VMTheme.ledSoloActive)
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center; paragraph.lineBreakMode = .byTruncatingTail
            attributedTitle = NSAttributedString(string: text, attributes: [.font: VMTheme.nsFont(11.5, .semibold), .foregroundColor: NSColor(theme: recording ? style.text : VMTheme.textPrimary), .paragraphStyle: paragraph])
            layer?.cornerRadius = VMTheme.corner
            layer?.backgroundColor = NSColor(theme: recording ? style.fill : VMTheme.grooveDark).cgColor
            layer?.borderColor = NSColor(theme: style.border).cgColor
        }
        required init?(coder: NSCoder) { fatalError() }
        override var acceptsFirstResponder: Bool { true }
        @objc private func record() {
            recording = true; show(L10n.text("キーを押してください…"))
            DesktopControlsCoordinator.current?.hotkeys.suspend()
            window?.makeFirstResponder(self)
        }
        private func finish() { recording = false; show(current?.displayName ?? L10n.text("キーを設定…")); DesktopControlsCoordinator.current?.hotkeys.resume() }
        override func keyDown(with event: NSEvent) {
            guard recording else { super.keyDown(with: event); return }
            if event.keyCode == 53 { finish(); return }
            var modifiers: UInt32 = 0
            if event.modifierFlags.contains(.command) { modifiers |= 256 }
            if event.modifierFlags.contains(.shift) { modifiers |= 512 }
            if event.modifierFlags.contains(.option) { modifiers |= 2048 }
            if event.modifierFlags.contains(.control) { modifiers |= 4096 }
            let functionKeys: Set<UInt16> = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
            guard modifiers != 0 || functionKeys.contains(event.keyCode) else { show(L10n.text("修飾キーと一緒に押してください")); return }
            current = MixerShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers); changed?(current); finish()
        }
        override func resignFirstResponder() -> Bool { if recording { finish() }; return super.resignFirstResponder() }
        /// Closing the dialog or switching tabs while waiting for a key removes the button
        /// without resigning first responder. Without this the hotkeys stayed suspended.
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil, recording { finish() }
            super.viewWillMove(toWindow: newWindow)
        }
        override func rightMouseDown(with event: NSEvent) { guard clearAllowed else { return }; current = nil; changed?(nil); finish() }
    }
}
