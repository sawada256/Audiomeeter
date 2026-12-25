import SwiftUI
import AppKit

/// Whether the keyboard moves the focus at the moment. With "Keyboard navigation" on in macOS,
/// SwiftUI focuses the first control as soon as the window opens and draws a ring around it, on
/// top of everything, open dialogs included. The ring is only wanted after Tab, until a click.
@MainActor final class KeyboardFocus: ObservableObject {
    static let shared = KeyboardFocus()
    @Published private(set) var isVisible = false
    private var monitor: Any?

    func start(in window: NSWindow) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self, weak window] event in
            guard let self, event.window === window else { return event }
            if event.type != .keyDown { if self.isVisible { self.isVisible = false }; return event }
            guard !self.isVisible, event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
            // The ring has to be allowed before the focus moves, or the first stop has none.
            self.isVisible = true
            DispatchQueue.main.async { NSApp.postEvent(event, atStart: true) }
            return nil
        }
        // Nothing is chosen until the user does so; otherwise Space would press the first control.
        DispatchQueue.main.async { window.makeFirstResponder(nil) }
    }
}
