import CoreGraphics

/// Window frame that follows the number of channels: wider when channels are added, and back
/// to where the user had it when they are removed.
struct LayoutWindowFrame {
    /// Before the app widened the window, and what it made of it.
    private var original: CGRect?, widened: CGRect?

    /// `needed`: width at which all channels have their normal size.
    mutating func adjusted(_ current: CGRect, needed: CGFloat, grows: Bool, screen: CGRect) -> CGRect {
        // A window the user has since made wider still is theirs.
        if let widened, current.width > widened.width + 1 { original = nil; self.widened = nil }
        let needed = min(screen.width, needed)
        var frame = current
        if grows {
            guard current.width < needed else { return current }
            if original == nil { original = current }
            frame.size.width = needed
        } else {
            guard let original, let widened else { return current }
            frame.size.width = min(current.width, max(original.width, needed))
            if abs(current.minX - widened.minX) < 1 { frame.origin.x = original.minX } // Not moved meanwhile.
        }
        frame.origin.x = max(screen.minX, min(frame.origin.x, screen.maxX - frame.width))
        if let original, frame.width > original.width + 1 { widened = frame } else { original = nil; widened = nil }
        return frame
    }
}
