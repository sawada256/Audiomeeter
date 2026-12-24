// Loading, scanning and editor behaviour of the real worker with a plugin that misbehaves on
// request (Tests/TestBehaviourPlugin.mm). Opens small editor windows for a few seconds.
import AppKit
import Darwin
import VMNative

enum AudioConfigurationError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }

@main struct PluginLoadTests {
    static let artefacts = FileManager.default.currentDirectoryPath + "/.build/plugin-host/"
    static let behaviour = artefacts + "VMTestBehaviour_artefacts/Release/VST3/Audiomeeter Test Behaviour.vst3"
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("am-load-tests-\(getpid())")
    static var log: URL { folder.appendingPathComponent("log") }
    static var command: URL { folder.appendingPathComponent("command") }

    static func lines() -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    static func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }
    static func send(_ text: String) {
        try! Data(text.utf8).write(to: command, options: .atomic)
        precondition(wait(5) { !FileManager.default.fileExists(atPath: command.path) }, "The editor must take the command \(text)")
    }
    static func report() -> String {
        let before = lines().count; send("report")
        precondition(wait(5) { lines().count > before }); return lines().last!
    }
    static func with(_ environment: [String: String], _ body: () throws -> Void) rethrows {
        for (key, value) in environment { setenv(key, value, 1) }
        defer { for key in environment.keys { unsetenv(key) } }
        try body()
    }
    static func insert(_ path: String = behaviour, state: String = "", identifier: String? = nil) throws -> HostedInsert {
        var config = InsertConfig(path: path, name: "Test", position: .pre); config.state = state; config.identifier = identifier
        return try HostedInsert(config: config, rate: 48000, block: 512)
    }
    /// Windows the worker has on screen (no permission needed: owner and layer only).
    static func windowCount(_ pid: Int32) -> Int {
        ((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [])
            .filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }.count
    }
    static func frontmostWorkerWindow() -> Int32? {
        ((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [])
            .first { ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowOwnerPID as String] as? Int32
    }
    static func pass(_ text: String) { print(text); fflush(stdout) }

    static func main() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        setenv("AM_TEST_LOG", log.path, 1); setenv("AM_TEST_COMMAND", command.path, 1)
        try editorNeverShowsADockIcon()
        try asynchronousState()
        try editorDuringSlowLoadAndDialogs()
        try quitRequests()
    }

    static func editorNeverShowsADockIcon() throws {
        let slot = try insert()
        precondition(wait(15) { slot.refresh(); return slot.isLoaded }, slot.status)
        let pid = slot.workerProcessID!
        guard let app = NSRunningApplication(processIdentifier: pid) else { preconditionFailure("The worker must be registered as an application") }
        precondition(app.localizedName == "AM Plugin Worker", "Name: \(app.localizedName ?? "nil")")
        precondition(app.activationPolicy == .accessory, "Before the editor opens: \(app.activationPolicy.rawValue)")
        for round in 0..<3 {
            slot.showEditor()
            precondition(wait(10) { windowCount(pid) == 1 }, "The editor window must open")
            precondition(app.activationPolicy == .accessory, "While the editor is open: \(app.activationPolicy.rawValue)")
            precondition(wait(3) { report().contains("active=1 key=1") }, "The editor must take keyboard focus: \(report())")
            precondition(report().contains("miniaturizable=0"), "An app without a Dock tile must not offer to minimise its window")
            // Native text fields get Cmd-A/C/V only through the application's Edit menu.
            send("focus"); send("cmd-a")
            precondition(wait(3) { report().hasSuffix("selected=9") }, "Cmd-A must reach a text field: \(report())")
            // A plugin that asks for a Dock icon itself does not keep it after closing.
            if round == 2 { send("regular"); precondition(wait(3) { app.activationPolicy == .regular }) }
            if round == 1 { send("cmd-q") } else { send("cmd-w") }
            precondition(wait(5) { windowCount(pid) == 0 }, "Cmd-W and Cmd-Q must hide the editor")
            precondition(wait(3) { app.activationPolicy == .accessory }, "After closing: \(app.activationPolicy.rawValue)")
            precondition(!app.isTerminated && slot.status.isEmpty && slot.workerProcessID == pid, "Closing the editor must keep the plugin running")
        }
        // Asking again raises an editor that ended up behind other windows.
        let other = try insert(artefacts + "VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3")
        precondition(wait(15) { other.refresh(); return other.isLoaded })
        slot.showEditor(); precondition(wait(10) { frontmostWorkerWindow() == pid })
        other.showEditor(); precondition(wait(10) { frontmostWorkerWindow() == other.workerProcessID! }, "A newly opened editor is in front")
        slot.showEditor(); precondition(wait(10) { frontmostWorkerWindow() == pid && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }, "Opening an editor again must bring it to the front")
        other.shutdown(); slot.shutdown()
        pass("Worker has no Dock icon before, while and after its editor is open; the editor takes focus and closes with Cmd-W/Cmd-Q")
    }

    /// Refreshes like the app does until the slot settles, and past the worker's exit.
    static func settle(_ slot: HostedInsert, seconds: Double = 15) {
        _ = wait(seconds) { slot.refresh(); return slot.isLoaded || slot.faultCode != 0 }
        for _ in 0..<5 { usleep(100_000); slot.refresh() }
    }

    static func asynchronousState() throws {
        func snapshot(_ slot: HostedInsert) -> String {
            slot.requestSnapshot(); precondition(wait(5) { slot.snapshotReady }); return slot.snapshot().state
        }
        var saved = "", initial = ""
        try with(["AM_TEST_VALUE": "saved"]) { let slot = try insert(); settle(slot); saved = snapshot(slot); slot.shutdown() }
        do { let slot = try insert(); settle(slot); initial = slot.config.state; slot.shutdown() }
        precondition(!saved.isEmpty && !initial.isEmpty && saved != initial, "A new insert reports its first state")
        try with(["AM_TEST_ASYNC_STATE": "1"]) {
            let slot = try insert(state: saved)
            precondition(wait(15) { slot.refresh(); return slot.isLoaded }); slot.refresh()
            precondition(slot.config.state == saved, "Loading must not overwrite the saved settings with the plugin's defaults")
            _ = wait(0.8) { false }
            precondition(snapshot(slot) == saved, "The restored state is what later snapshots return")
            slot.shutdown()
        }
        pass("Saved settings survive a plugin that restores them asynchronously")
    }

    static func editorDuringSlowLoadAndDialogs() throws {
        try with(["AM_TEST_LOAD_SECONDS": "7"]) {
            let slot = try insert(); slot.showEditor(); let pid = slot.workerProcessID!
            var recovery = false
            precondition(wait(20) { recovery = recovery || slot.needsEditorRecovery; slot.refresh(); return windowCount(pid) == 1 }, slot.status)
            _ = wait(1) { recovery = recovery || slot.needsEditorRecovery; slot.refresh(); return false }
            precondition(!recovery, "An editor requested during a long load must not restart the worker")
            slot.shutdown()
        }
        try with(["AM_TEST_EDITOR_DIALOG": "7"]) {
            try? FileManager.default.removeItem(at: log)
            let slot = try insert(); settle(slot); slot.showEditor()
            var recovery = false
            _ = wait(2) { slot.refresh(); return false }
            slot.showEditor() // Impatient second click while the dialog is up.
            precondition(wait(15) { recovery = recovery || slot.needsEditorRecovery; slot.refresh(); return lines().contains("editor") && NSRunningApplication(processIdentifier: slot.workerProcessID!) != nil && editorReady() })
            precondition(!recovery, "A dialog shown by the editor must not restart the worker")
            precondition(lines().filter { $0 == "editor" }.count == 1, "One editor per plugin: \(lines())")
            slot.shutdown()
        }
        pass("Editors opened during a long load or with a dialog are built once and not restarted")
    }
    /// The finished editor polls for commands; a dialog in its constructor does not.
    static func editorReady() -> Bool {
        if !FileManager.default.fileExists(atPath: command.path) {
            if lines().contains(where: { $0.hasPrefix("report") }) { return true }
            try? Data("report".utf8).write(to: command, options: .atomic)
        }
        return false
    }

    static func quitRequests() throws {
        let slot = try insert(); settle(slot); let pid = slot.workerProcessID!
        slot.showEditor(); precondition(wait(10) { windowCount(pid) == 1 })
        precondition(NSRunningApplication(processIdentifier: pid)!.terminate())
        precondition(wait(5) { windowCount(pid) == 0 })
        slot.refresh(); precondition(slot.faultCode == 0, "A quit request for the worker only hides its editor")
        slot.showEditor(); precondition(wait(10) { windowCount(pid) == 1 })
        send("logout")
        precondition(wait(5) { kill(pid, 0) != 0 }, "The worker must not hold up a logout")
        pass("A quit request hides the editor; logout, restart and shutdown are not refused")
    }
}
