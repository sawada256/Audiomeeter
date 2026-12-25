import AppKit

/// Counts the clicks of one control, at the pace chosen in the settings.
@MainActor final class ControlClicks {
    private var sequence = ClickSequence()
    /// Call for every mouse down.
    func count(_ event: NSEvent) -> Int {
        sequence.press(at: event.timestamp, x: event.locationInWindow.x, y: event.locationInWindow.y,
                       systemCount: event.clickCount, interval: AppState.shared.desktopControls.doubleClickSeconds)
    }
    /// Call for every mouse drag: grabbing a control again right after moving it is not a double-click.
    func drag(_ event: NSEvent) { sequence.drag(x: event.locationInWindow.x, y: event.locationInWindow.y) }
}
