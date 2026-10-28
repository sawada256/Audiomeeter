import AppKit

@main struct MediaCaptureLifecycleTests {
    static func main() {
        let capture = MediaKeyCapture { _ in }
        // The UI thread intentionally does not pump its run loop.
        for _ in 0..<100 {
            if capture.status != .starting { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        precondition(capture.status != .starting, "Capture startup must not wait for the UI run loop")
        let start = Date()
        capture.stop(); capture.stop()
        precondition(Date().timeIntervalSince(start) < 0.05, "Capture stop must not wait for an event-tap thread")
        precondition(capture.status == .stopped)
        for _ in 0..<10 { let pending = MediaKeyCapture { _ in }; pending.stop() }
        // The tap reads system-defined fields without NSEvent; they must match AppKit's view.
        for (subtype, data1) in [(Int16(8), 0x0a00), (8, (1 << 16) | 0x0b00), (8, (7 << 16) | 0x0a01), (7, 0x12340a55)] {
            let ns = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: subtype, data1: data1, data2: -1)!
            let fields = MediaKeyCapture.systemDefinedFields(ns.cgEvent!)
            precondition(fields.subtype == subtype && fields.data1 == data1, "\(fields)")
        }
        print("Capture starts without the UI run loop; shutdown is nonblocking and idempotent; system-defined fields read without NSEvent")
    }
}
