import SwiftUI
import AppKit

/// Developer options of the UI preview (`--ui-preview`), which never starts the engine or
/// saves settings:
///   --skin console|studio|live   --size 1260x780
///   --show eq|limiter|inserts|picker|apps|order|settings:<page>|guide|macros|routing|diagnostics
///   --demo                        sample levels and names instead of silence
///   --check-dialogs               clicks inside and outside every dialog, prints the result and quits
///   --snapshot file.png           writes the window (no screen-recording permission) and quits
@MainActor enum UIPreview {
    static let isActive = ProcessInfo.processInfo.arguments.contains("--ui-preview")
    private static func value(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
    static func run(_ window: NSWindow) {
        guard isActive else { return }
        if let size = value("--size")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 { window.setContentSize(NSSize(width: size[0], height: size[1])) }
        if ProcessInfo.processInfo.arguments.contains("--demo") { Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { demo() } } }
        var target = window
        if let name = value("--show") {
            if let kind = AuxiliaryWindows.Kind(rawValue: name) { AuxiliaryWindows.show(kind); target = NSApp.windows.last { $0 !== window && $0.isVisible } ?? window }
            else { show(name) }
        }
        if ProcessInfo.processInfo.arguments.contains("--check-dialogs") { Task { await checkDialogs(window) }; return }
        guard let path = value("--snapshot") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            write(target, to: path)
            exit(0)
        }
    }
    private static func show(_ name: String) {
        let parts = name.split(separator: ":").map(String.init), center = DialogCenter.shared
        switch parts[0] {
        case "eq": center.show(.eq(.A1))
        case "limiter": center.show(.limiter(.A1))
        case "inserts": center.show(.inserts(.bus(.A1)))
        case "picker": center.show(.inserts(.bus(.A1))); center.show(.pluginPicker(.bus(.A1), .pre))
        case "apps": center.show(.apps(.virtualVAIO))
        case "order": center.show(.signalOrder)
        case "guide": center.show(.guide)
        case "error": AppState.shared.audioError = "Sample error message"
        case "settings":
            if parts.count > 1 { UserDefaults.standard.set(parts[1], forKey: "settingsPage") }
            center.show(.settings)
        default: break
        }
    }
    /// Real mouse and key events through the window, because closing depends on AppKit hit
    /// testing between the dialog, the backdrop and the mixer controls underneath.
    private static func checkDialogs(_ window: NSWindow) async {
        let center = DialogCenter.shared, state = AppState.shared
        func settle() async { try? await Task.sleep(nanoseconds: 250_000_000) }
        func click(_ point: NSPoint, _ down: NSEvent.EventType = .leftMouseDown, _ up: NSEvent.EventType = .leftMouseUp) {
            for type in [down, up] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { window.sendEvent(event) }
            }
        }
        func escape() {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { NSApp.postEvent(event, atStart: false) }
        }
        var failures = 0
        func check(_ name: String, _ passed: Bool) { if !passed { failures += 1 }; print(passed ? "ok  " : "FAIL", name) }
        window.makeKeyAndOrderFront(nil); await settle()
        let size = window.contentView?.bounds.size ?? .zero
        // Over a mixer key at the far left; it must not react while a dialog is open.
        let outside = NSPoint(x: 40, y: size.height / 2 - 20), title = { (height: CGFloat) in NSPoint(x: size.width / 2, y: size.height / 2 + height / 2 - 22) }
        let gain = state.strips[.hardware1]
        for name in ["eq", "limiter", "inserts", "apps", "order", "guide", "settings"] {
            show(name); await settle()
            click(NSPoint(x: size.width / 2, y: size.height / 2)); await settle()
            check("\(name): click inside keeps it open", center.stack.count == 1)
            click(outside); await settle()
            check("\(name): click outside closes it", center.stack.isEmpty)
            show(name); await settle(); escape(); await settle()
            check("\(name): Esc closes it", center.stack.isEmpty)
            while !center.stack.isEmpty { center.close() }
        }
        show("picker"); await settle(); click(outside); await settle()
        check("picker: click outside closes only the top dialog", center.stack == [.inserts(.bus(.A1))])
        click(outside); await settle()
        check("inserts under picker: second click closes it", center.stack.isEmpty)
        state.audioError = "test"; await settle(); click(title(100)); click(outside); await settle()
        check("error: click outside closes it", state.audioError == nil)
        check("mixer behind the dialogs unchanged", state.strips[.hardware1]?.gainDB == gain?.gainDB && state.strips[.hardware1]?.routing.a1 == gain?.routing.a1)
        exit(failures == 0 ? 0 : 1)
    }
    private static func demo() {
        let state = AppState.shared
        func level(_ rms: Float) -> MeterLevel {
            var value = MeterLevel()
            value.leftRMSDB = rms; value.rightRMSDB = rms - 1.5; value.leftPeakDB = rms + 7; value.rightPeakDB = rms + 5
            return value
        }
        for (index, strip) in StripID.allCases.enumerated() { state.stripMeters[strip] = level([-18, -32, -60, -9, -24, -40, -14, -20][index % 8]) }
        for (index, bus) in BusID.allCases.enumerated() { state.busMeters[bus] = level([-8, -20, -60, -15, -28, -12, -33, -18][index % 8]) }
    }
    private static func write(_ window: NSWindow, to path: String) {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
