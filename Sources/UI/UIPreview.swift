import SwiftUI
import AppKit

/// Developer options of the UI preview (`--ui-preview`), which never starts the engine or
/// saves settings:
///   --skin console|studio|live   --size 1260x780
///   --show eq|limiter|meters|inserts|picker|apps|order|settings:<page>|guide|macros|routing|diagnostics
///   --layout 5,5,3                hardware inputs, A buses, virtual pairs
///   --demo                        sample levels and names instead of silence
///   --devices                     sample outputs: stereo, 8 and 18 channels, one unplugged, one unused; two insert chains on
///   --moving                      with --demo: levels that change with every frame, to measure the cost of drawing
///   --check-dialogs               clicks inside and outside every dialog, prints the result and quits
///   --check-eq                    drags, adds, deletes and undoes EQ points with real events, then quits
///   --check-layout                adds and removes channels and prints the window's frame, then quits
///   --settle 1000                 with --check-dialogs: milliseconds between steps, for a busy Mac
///   --snapshot file.png           writes the window (no screen-recording permission) and quits
@MainActor enum UIPreview {
    static let isActive = ProcessInfo.processInfo.arguments.contains("--ui-preview")
    static let isDemo = isActive && ProcessInfo.processInfo.arguments.contains("--demo")
    private static func value(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
    static func run(_ window: NSWindow) {
        guard isActive else { return }
        if let size = value("--size")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 { window.setContentSize(NSSize(width: size[0], height: size[1])) }
        if isDemo { Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { demo() } } }
        if let layout = value("--layout")?.split(separator: ",").compactMap({ Int($0) }), layout.count == 3 { AppState.shared.setLayout(hardwareInputs: layout[0], physicalBuses: layout[1], virtualChannels: layout[2]) }
        if ProcessInfo.processInfo.arguments.contains("--devices") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { sampleDevices() } } // After the real ones are listed.
        var target = window
        if ProcessInfo.processInfo.arguments.contains("--low-latency") { AppState.shared.setLowLatency(true) }
        if let name = value("--show") {
            if let kind = AuxiliaryWindows.Kind(rawValue: name) { AuxiliaryWindows.show(kind); target = NSApp.windows.last { $0 !== window && $0.isVisible } ?? window }
            else { show(name) }
        }
        if ProcessInfo.processInfo.arguments.contains("--check-dialogs") { Task { await checkDialogs(window) }; return }
        if ProcessInfo.processInfo.arguments.contains("--check-eq") { Task { await checkEQ(window) }; return }
        if ProcessInfo.processInfo.arguments.contains("--check-layout") { Task { await checkLayout(window) }; return }
        guard let path = value("--snapshot") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (value("--wait").flatMap(Double.init) ?? 1.5)) {
            write(target, to: path)
            exit(0)
        }
    }
    private static func sampleDevices() {
        let state = AppState.shared
        func device(_ id: UInt32, _ name: String, _ channels: Int) -> AudioDeviceInfo { AudioDeviceInfo(id: id, name: name, uid: "sample\(id)", inChannels: 0, outChannels: channels, sampleRate: 48000) }
        let devices = [device(1, "MacBook Airのスピーカー", 2), device(2, "Audio 8 DJ", 8), device(3, "UMC1820 with a very long device name", 18), device(4, "Audiomeeter B1", 2)]
        state.outputDevices = devices
        for (bus, index) in [(BusID.A1, 0), (.A2, 1), (.A3, 2), (.B1, 3)] { state.buses[bus]?.deviceUID = devices[index].uid; state.buses[bus]?.deviceName = devices[index].name; state.buses[bus]?.channelOffset = 0 }
        state.buses[.A2]?.leftChannel = 4; state.buses[.A2]?.rightChannel = 4; state.buses[.A2]?.mode = .mono
        state.buses[.A3]?.leftChannel = 16; state.buses[.A3]?.rightChannel = 17
        state.insertConfigs[.bus(.A2)] = [InsertConfig(path: "", name: "Sample plugin", position: .pre), InsertConfig(path: "", name: "Post", position: .post)]
        for bus in [BusID.A1, .A2] where !state.insertChainIsEnabled(.bus(bus)) { state.insertChainEnabled[bus.rawValue] = true }
        state.buses[.A4]?.deviceUID = nil; state.buses[.A4]?.deviceName = nil
        state.buses[.A5]?.deviceUID = "unplugged"; state.buses[.A5]?.deviceName = "USB DAC"
    }
    private static func show(_ name: String) {
        let parts = name.split(separator: ":").map(String.init), center = DialogCenter.shared
        switch parts[0] {
        case "eq":
            if ProcessInfo.processInfo.arguments.contains("--demo") { AppState.shared.setBusEQConfig(bus: .A1, config: sampleEQ) }
            center.show(.eq(.A1))
            if parts.count > 1, let layer = EQLayer(rawValue: parts[1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if let graph = find(EQGraph.GraphView.self) { graph.editor.layer = layer; graph.editor.selection = 1 } }
            }
        case "limiter": center.show(.limiter(.A1))
        case "meters": center.show(.meters(.A1))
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
    private static var sampleEQ: MasterEQConfig {
        var config = MasterEQConfig(isEnabled: true)
        config.bands[0].type = .highPass; config.bands[0].freqHz = 35; config.bands[0].slope = 2
        config.bands[1].gainDB = -3.5; config.bands[2].gainDB = 2; config.bands[3].gainDB = 4.5; config.bands[3].q = 1.6; config.bands[5].gainDB = 3
        config.midBands = [EQBandConfig(id: 0, type: .peaking, freqHz: 180, gainDB: 3, q: 0.8), EQBandConfig(id: 1, type: .peaking, freqHz: 2800, gainDB: -4, q: 1.4)]
        config.sideBands = [EQBandConfig(id: 0, type: .highPass, freqHz: 110, gainDB: 0, q: 0.707), EQBandConfig(id: 1, type: .highShelf, freqHz: 7000, gainDB: 5, q: 0.707)]
        return config
    }
    private static func find<View: NSView>(_ type: View.Type) -> View? {
        func search(_ view: NSView) -> View? {
            if let match = view as? View { return match }
            for child in view.subviews { if let match = search(child) { return match } }
            return nil
        }
        for window in NSApp.windows { if let content = window.contentView, let match = search(content) { return match } }
        return nil
    }
    private static func checkLayout(_ window: NSWindow) async {
        let state = AppState.shared, start = window.frame
        var failures = 0
        let five = ChannelLayout(), seven = ChannelLayout(hardwareInputs: 5, physicalBuses: 5), eight = ChannelLayout(hardwareInputs: 5, physicalBuses: 5, virtualChannels: 3)
        state.applyLayout(five); try? await Task.sleep(nanoseconds: 300_000_000)
        for (name, steps) in [("expanded and back", [eight, five]), ("in steps", [seven, eight, seven, five]), ("one channel at a time", [ChannelLayout(hardwareInputs: 4), ChannelLayout(hardwareInputs: 5, physicalBuses: 4), eight, ChannelLayout(hardwareInputs: 3, physicalBuses: 5), five])] {
            for step in steps { state.applyLayout(step); try? await Task.sleep(nanoseconds: 300_000_000); print("    \(step.strips.count) + \(step.buses.count):", window.frame) }
            if window.frame != start { failures += 1 }
            print(window.frame == start ? "ok  " : "FAIL", name)
        }
        exit(failures == 0 ? 0 : 1)
    }
    private static func checkEQ(_ window: NSWindow) async {
        let state = AppState.shared
        func settle(_ milliseconds: UInt64 = 200) async { try? await Task.sleep(nanoseconds: milliseconds * 1_000_000) }
        var failures = 0
        func check(_ name: String, _ passed: Bool) { if !passed { failures += 1 }; print(passed ? "ok  " : "FAIL", name) }
        state.setBusEQConfig(bus: .A1, config: MasterEQConfig(isEnabled: true))
        window.makeKeyAndOrderFront(nil); show("eq"); await settle(500)
        guard let graph = find(EQGraph.GraphView.self) else { print("FAIL no graph"); exit(1) }
        func plot() -> EQPlot { EQPlot(size: graph.bounds.size, range: graph.range) }
        func send(_ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
            if let event = NSEvent.mouseEvent(with: type, location: graph.convert(point, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) { window.sendEvent(event) }
        }
        func drag(_ from: NSPoint, _ to: NSPoint, flags: NSEvent.ModifierFlags = []) async {
            send(.leftMouseDown, from, flags: flags)
            for step in 1...12 { let t = CGFloat(step) / 12; send(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), flags: flags) }
            send(.leftMouseUp, to, flags: flags); await settle()
        }
        func key(_ code: UInt16, _ text: String) { for type in [NSEvent.EventType.keyDown, .keyUp] { if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) { window.sendEvent(event) } } }
        func saved() -> MasterEQConfig { state.buses[.A1]!.eqConfig }
        func position(_ index: Int) -> NSPoint { let band = graph.editor.bands[index]; return NSPoint(x: plot().x(band.freqHz), y: plot().y(band.handleDB)) }

        await drag(position(2), NSPoint(x: plot().x(1000), y: -400))
        check("dragging far above the graph stops at its upper edge (\(saved().bands[2].gainDB) dB)", saved().bands[2].gainDB == graph.range && plot().rect.insetBy(dx: -1, dy: -1).contains(position(2)))
        check("frequency follows the mouse (\(saved().bands[2].freqHz) Hz)", abs(saved().bands[2].freqHz - 1000) < 15)
        await drag(position(2), NSPoint(x: 5000, y: 5000))
        check("dragging out at the lower right stays inside", saved().bands[2].gainDB == -graph.range && saved().bands[2].freqHz == 20000 && plot().rect.insetBy(dx: -1, dy: -1).contains(position(2)))
        graph.editor.undo(); graph.editor.undo(); await settle()
        check("two undos restore the start", saved() == MasterEQConfig(isEnabled: true))
        graph.editor.redo(); await settle()
        check("redo", saved().bands[2].gainDB == graph.range)
        let grip = position(1)
        await drag(NSPoint(x: grip.x + 5, y: grip.y - 4), NSPoint(x: grip.x + 5, y: grip.y - 4.5))
        check("grabbing a point beside its centre does not move it", saved().bands[1].freqHz == 250 && saved().bands[1].gainDB == 0)
        await drag(position(1), NSPoint(x: position(1).x, y: position(1).y - 60), flags: .option)
        check("Option-drag changes Q only (Q \(saved().bands[1].q))", saved().bands[1].q > 2 && saved().bands[1].freqHz == 250 && saved().bands[1].gainDB == 0)
        let empty = NSPoint(x: plot().x(60), y: plot().y(6))
        send(.leftMouseDown, empty); send(.leftMouseUp, empty); send(.leftMouseDown, empty, clicks: 2); send(.leftMouseUp, empty, clicks: 2); await settle()
        check("double-click adds a point", saved().bands.count == 7 && abs(saved().bands[6].gainDB - 6) < 0.2)
        key(51, "\u{7f}"); await settle()
        check("Delete removes it", saved().bands.count == 6)
        let stereo = saved().bands
        graph.editor.layer = .mid; await settle()
        await drag(position(3), NSPoint(x: position(3).x, y: plot().y(-6)))
        graph.editor.layer = .side; await settle()
        await drag(position(4), NSPoint(x: position(4).x, y: plot().y(6)))
        check("mid and side are edited separately", saved().bands == stereo && abs((saved().midBands?[3].gainDB ?? 0) + 6) < 0.2 && abs((saved().sideBands?[4].gainDB ?? 0) - 6) < 0.2 && saved().midBands?[4].gainDB == 0)
        // Speed: preview and redraw for one mouse move.
        graph.editor.layer = .stereo; await settle()
        send(.leftMouseDown, position(0)); let origin = position(0)
        let start = ProcessInfo.processInfo.systemUptime
        for step in 0..<200 { send(.leftMouseDragged, NSPoint(x: origin.x + CGFloat(step), y: origin.y + 40 * sin(CGFloat(step) / 9))); graph.display(); RunLoop.main.run(until: Date()) }
        let each = (ProcessInfo.processInfo.systemUptime - start) / 200 * 1000
        send(.leftMouseUp, origin)
        check(String(format: "one drag step takes %.2f ms", each), each < 8)
        let snapshot = state.buses[.A1]!
        DialogCenter.shared.close(); await settle()
        check("closing keeps the result", state.buses[.A1]! == snapshot)
        exit(failures == 0 ? 0 : 1)
    }
    /// Real mouse and key events through the window, because closing depends on AppKit hit
    /// testing between the dialog, the backdrop and the mixer controls underneath.
    private static func checkDialogs(_ window: NSWindow) async {
        let center = DialogCenter.shared, state = AppState.shared
        let pause = value("--settle").flatMap(UInt64.init) ?? 250
        func settle() async { try? await Task.sleep(nanoseconds: pause * 1_000_000) }
        func click(_ point: NSPoint, count: Int = 1, _ down: NSEvent.EventType = .leftMouseDown, _ up: NSEvent.EventType = .leftMouseUp) {
            for type in [down, up] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) { window.sendEvent(event) }
            }
        }
        func escape() {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { NSApp.postEvent(event, atStart: false) }
        }
        var failures = 0
        // AppKit swallows the first click into a window that is not active, so using another app meanwhile fails the clicks.
        func check(_ name: String, _ passed: Bool) { if !passed { failures += 1 }; print(passed ? "ok  " : window.isKeyWindow ? "FAIL" : "FAIL (window not active)", name) }
        window.makeKeyAndOrderFront(nil); await settle()
        let size = window.contentView?.bounds.size ?? .zero
        // Over a mixer key at the far left; it must not react while a dialog is open.
        let outside = NSPoint(x: 40, y: size.height / 2 - 20), title = { (height: CGFloat) in NSPoint(x: size.width / 2, y: size.height / 2 + height / 2 - 22) }
        let gain = state.strips[.hardware1]
        for name in ["eq", "limiter", "meters", "inserts", "apps", "order", "guide", "settings"] {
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
        // A number being typed: Esc drops it and leaves the dialog open, Return applies it.
        show("limiter"); await settle()
        for (key, code, expected) in [("\u{1b}", UInt16(53), Float(0)), ("\r", 36, -3)] {
            state.setLimiterValues(bus: .A1, threshold: -1, ceiling: 0); await settle()
            var boxes: [DragSurface.Surface] = []
            func collect(_ view: NSView) { if let box = view as? DragSurface.Surface { boxes.append(box) }; view.subviews.forEach(collect) }
            if let content = window.contentView { collect(content) }
            guard let box = boxes.last(where: { $0.accessibilityLabel()?.localizedCaseInsensitiveContains("ceiling") == true && $0.bounds.height < 40 }) else { check("ceiling box found (\(boxes.compactMap { $0.accessibilityLabel() }))", false); break }
            let centre = box.convert(NSPoint(x: box.bounds.midX, y: box.bounds.midY), to: nil)
            click(centre); click(centre, count: 2); await settle()
            let editor = window.firstResponder as? NSTextView
            editor?.selectAll(nil); editor?.insertText("-3", replacementRange: NSRange(location: NSNotFound, length: 0)); await settle()
            for type in [NSEvent.EventType.keyDown, .keyUp] { if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) { NSApp.sendEvent(event) } }
            await settle()
            check("typed number, \(code == 53 ? "Esc" : "Return"): ceiling \(state.buses[.A1]!.limiterCeilingDB ?? 0)", editor != nil && state.buses[.A1]!.limiterCeilingDB == expected && center.stack.count == 1)
        }
        center.close(); await settle()
        check("mixer behind the dialogs unchanged", state.strips[.hardware1]?.gainDB == gain?.gainDB && state.strips[.hardware1]?.routing.a1 == gain?.routing.a1)
        // Meters: captured while shown, nothing left running once hidden.
        let analyzer = state.busAnalyzer, saved = MeterPreferences.shared.showsStripVU
        MeterPreferences.shared.showsStripVU = true; await settle()
        check("one VU session per visible bus", analyzer.sessionCount == state.visibleBuses.count)
        show("meters"); await settle()
        check("the meter dialog adds one session", analyzer.sessionCount == state.visibleBuses.count + 1)
        center.close(); await settle()
        check("closing it ends its session", analyzer.sessionCount == state.visibleBuses.count)
        MeterPreferences.shared.showsStripVU = false; await settle()
        check("hidden VU meters: no session, no timer, no captured bus", analyzer.sessionCount == 0 && !analyzer.isRunning && !analyzer.tap.isActive)
        MeterPreferences.shared.showsStripVU = saved
        exit(failures == 0 ? 0 : 1)
    }
    private static var noise = (0..<960).map { _ in Float(0) }, brown: Float = 0
    private static var musicFrame = 0, demoTick = 0
    private static let isMoving = ProcessInfo.processInfo.arguments.contains("--moving")
    private static func demo() {
        for i in 0..<480 { let white = Float.random(in: -0.4...0.4); brown = brown * 0.97 + white * 0.12; noise[i * 2] = brown + white * 0.05; noise[i * 2 + 1] = brown * 0.8 - white * 0.05 }
        if ProcessInfo.processInfo.arguments.contains("--music") { // A minor at 124 BPM, or one note with --note.
            let single = ProcessInfo.processInfo.arguments.contains("--note"), notes = single ? [221.0] : [110.0, 220, 261.63, 329.63]
            for i in 0..<480 {
                let time = Double(musicFrame) / 48000, beat = (time * 124 / 60).truncatingRemainder(dividingBy: 1); musicFrame += 1
                var value = notes.reduce(0) { $0 + sin(2 * .pi * $1 * time) * 0.08 }
                if !single { value += sin(2 * .pi * 55 * time) * 0.4 * exp(-beat * 9) }
                noise[i * 2] = Float(value) + noise[i * 2] * (single ? 0 : Float(0.3 * exp(-beat * 12))); noise[i * 2 + 1] = Float(value * 0.9) + noise[i * 2 + 1] * (single ? 0 : 0.1)
            }
        }
        AppState.shared.spectrumCapture.write(bus: .A1, buffer: noise, frames: 480, sampleRate: 48000)
        let state = AppState.shared
        // Every bus gets the same noise at its own level.
        for (index, bus) in state.visibleBuses.enumerated() {
            let gain = [Float(0.9), 0.3, 0, 0.6, 0.12, 1.3, 0.45, 0.2][index % 8]
            state.engine.busAnalysisTap.write(bus: bus, noise.map { $0 * gain }, frames: 480)
        }
        demoTick += 1
        let swing: Float = isMoving ? 9 * sin(Float(demoTick) * 0.07) : 0
        func level(_ rms: Float) -> MeterLevel {
            var value = MeterLevel()
            let rms = rms + swing
            value.leftRMSDB = rms; value.rightRMSDB = rms - 1.5; value.leftPeakDB = rms + 7; value.rightPeakDB = rms + 5
            return value
        }
        var frame = state.meterStore.frame
        for (index, strip) in StripID.allCases.enumerated() { frame.strips[strip] = level([-18, -32, -60, -9, -24, -40, -14, -20][index % 8]) }
        for (index, bus) in BusID.allCases.enumerated() { frame.buses[bus] = level([-8, -20, -60, -15, -28, -12, -33, -18][index % 8]) }
        frame.recorder = frame.level(.channel(state.recorderPlayer.recordingSource.target))
        state.meterStore.frame = frame
    }
    private static func write(_ window: NSWindow, to path: String) {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
