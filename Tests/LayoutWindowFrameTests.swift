// The window grows with the channels and returns to where the user had it.
import CoreGraphics

@main struct LayoutWindowFrameTests {
    static let screen = CGRect(x: 0, y: 0, width: 2048, height: 1200)
    static func main() {
        let start = CGRect(x: 700, y: 100, width: 1260, height: 812)
        var state = LayoutWindowFrame()
        // 5 + 5 -> 8 + 8 -> 5 + 5: same size and place, also after being pushed left to fit.
        let wide = state.adjusted(start, needed: 1636, grows: true, screen: screen)
        precondition(wide.width == 1636 && wide.maxX == screen.maxX && wide.minY == start.minY)
        precondition(state.adjusted(wide, needed: 1030, grows: false, screen: screen) == start)
        // In steps, up and down.
        let seven = state.adjusted(start, needed: 1434, grows: true, screen: screen), eight = state.adjusted(seven, needed: 1636, grows: true, screen: screen)
        precondition(seven.width == 1434 && eight.width == 1636)
        let back = state.adjusted(eight, needed: 1434, grows: false, screen: screen)
        precondition(back.width == 1434)
        precondition(state.adjusted(back, needed: 1030, grows: false, screen: screen) == start)
        // Moved meanwhile: the width returns, the window stays where it was put.
        var moved = state.adjusted(start, needed: 1636, grows: true, screen: screen); moved.origin = CGPoint(x: 50, y: 40)
        precondition(state.adjusted(moved, needed: 1030, grows: false, screen: screen) == CGRect(x: 50, y: 40, width: 1260, height: 812))
        // Made narrower by hand: still returns. Made wider by hand: the user's choice stays.
        var narrowed = state.adjusted(start, needed: 1636, grows: true, screen: screen); narrowed.size.width = 1500
        precondition(state.adjusted(narrowed, needed: 1030, grows: false, screen: screen).width == 1260)
        var enlarged = state.adjusted(start, needed: 1636, grows: true, screen: screen); enlarged.size.width = 1900
        precondition(state.adjusted(enlarged, needed: 1030, grows: false, screen: screen).width == 1900)
        // Nothing to widen, nothing to give back.
        let big = CGRect(x: 0, y: 0, width: 1800, height: 900)
        precondition(state.adjusted(big, needed: 1636, grows: true, screen: screen) == big && state.adjusted(big, needed: 1030, grows: false, screen: screen) == big)
        // Removing channels never widens a small window.
        let small = CGRect(x: 0, y: 0, width: 1100, height: 800)
        precondition(state.adjusted(small, needed: 1434, grows: false, screen: screen) == small)
        // A screen narrower than the mixer.
        let laptop = CGRect(x: 0, y: 0, width: 1470, height: 900), fitted = state.adjusted(CGRect(x: 100, y: 0, width: 1260, height: 800), needed: 1636, grows: true, screen: laptop)
        precondition(fitted.minX == 0 && fitted.width == 1470)
        precondition(state.adjusted(fitted, needed: 1030, grows: false, screen: laptop) == CGRect(x: 100, y: 0, width: 1260, height: 800))
        print("Layout window frame passed: widening is undone, the user's own size is kept")
    }
}
