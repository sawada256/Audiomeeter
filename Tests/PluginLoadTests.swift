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
    /// Focus and window order belong to whoever uses the Mac. VM_TEST_SKIP_FOCUS=1 leaves
    /// those checks out where the tests share a session, or have none.
    static let checksFocus = ProcessInfo.processInfo.environment["VM_TEST_SKIP_FOCUS"] == nil
    static func pass(_ text: String) { print(text); fflush(stdout) }

    @MainActor static func main() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        setenv("AM_TEST_LOG", log.path, 1); setenv("AM_TEST_COMMAND", command.path, 1)
        try editorNeverShowsADockIcon()
        try loadFailuresAreNamedAndNotRestarted()
        try slowLoads()
        try identifiers()
        try asynchronousState()
        try editorDuringSlowLoadAndDialogs()
        try quitRequests()
        try scanning()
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
            precondition(!checksFocus || wait(3) { report().contains("active=1 key=1") }, "The editor must take keyboard focus: \(report())")
            precondition(report().contains("miniaturizable=0"), "An app without a Dock tile must not offer to minimise its window")
            // Native text fields get Cmd-A/C/V only through the application's Edit menu.
            if checksFocus { send("focus"); send("cmd-a") }
            precondition(!checksFocus || wait(3) { report().hasSuffix("selected=9") }, "Cmd-A must reach a text field: \(report())")
            // A plugin that asks for a Dock icon itself does not keep it.
            if round == 2 { send("regular"); precondition(wait(3) { app.activationPolicy == .accessory }) }
            if !checksFocus { app.terminate() } // Hides the editor, too, without the keyboard.
            else if round == 1 { send("cmd-q") } else { send("cmd-w") }
            precondition(wait(5) { windowCount(pid) == 0 }, "Cmd-W and Cmd-Q must hide the editor")
            precondition(wait(3) { app.activationPolicy == .accessory }, "After closing: \(app.activationPolicy.rawValue)")
            precondition(!app.isTerminated && slot.status.isEmpty && slot.workerProcessID == pid, "Closing the editor must keep the plugin running")
        }
        with(["AM_TEST_LOAD_REGULAR": "1"]) {
            let eager = try! insert(); settle(eager)
            precondition(eager.isLoaded && wait(3) { NSRunningApplication(processIdentifier: eager.workerProcessID!)?.activationPolicy == .accessory }, "A plugin asking for a Dock icon while loading must not keep it")
            eager.shutdown()
        }
        if checksFocus {
            // Asking again raises an editor that ended up behind other windows.
            let other = try insert(artefacts + "VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3")
            precondition(wait(15) { other.refresh(); return other.isLoaded })
            slot.showEditor(); precondition(wait(10) { frontmostWorkerWindow() == pid })
            other.showEditor(); precondition(wait(10) { frontmostWorkerWindow() == other.workerProcessID! }, "A newly opened editor is in front")
            slot.showEditor(); precondition(wait(10) { frontmostWorkerWindow() == pid && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }, "Opening an editor again must bring it to the front")
            other.shutdown()
        }
        slot.shutdown()
        pass("Worker has no Dock icon before, while and after its editor is open; the editor takes focus and closes with Cmd-W/Cmd-Q")
    }

    /// Refreshes like the app does until the slot settles, and past the worker's exit.
    static func settle(_ slot: HostedInsert, seconds: Double = 15) {
        _ = wait(seconds) { slot.refresh(); return slot.isLoaded || slot.faultCode != 0 }
        for _ in 0..<5 { usleep(100_000); slot.refresh() }
    }

    // Fault 1 (cannot load) is final; 2 (crash) and 3 (late) are restarted by the app.
    static func loadFailuresAreNamedAndNotRestarted() throws {
        let missing = try insert("/nonexistent/Gone.vst3"); settle(missing)
        precondition(missing.faultCode == 1 && missing.status.contains("Gone.vst3") && missing.workerProcessID == nil, "\(missing.faultCode) \(missing.status)")
        // An empty bundle, an Intel-only bundle and one whose executable is not a plugin.
        func bundle(_ name: String, _ executable: (URL) throws -> Void) throws -> String {
            let root = folder.appendingPathComponent("\(name).vst3"), binary = root.appendingPathComponent("Contents/MacOS/\(name)")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": name, "CFBundleIdentifier": "local.audiomeeter.test.\(name)", "CFBundlePackageType": "BNDL"], format: .xml, options: 0)
                .write(to: root.appendingPathComponent("Contents/Info.plist"))
            try executable(binary); return root.path
        }
        func compile(_ binary: URL, _ architecture: String) throws {
            let source = folder.appendingPathComponent("empty.c"); try Data("int nothing(void) { return 0; }".utf8).write(to: source)
            let clang = Process(); clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
            clang.arguments = ["-arch", architecture, "-bundle", source.path, "-o", binary.path]
            try clang.run(); clang.waitUntilExit(); precondition(clang.terminationStatus == 0)
        }
        let intel = try insert(bundle("Intel") { try compile($0, "x86_64") }); settle(intel)
        precondition(intel.faultCode == 1 && intel.status.contains("Intel") && intel.workerProcessID == nil, intel.status)
        let hollow = try insert(bundle("Hollow") { try compile($0, "arm64") }); settle(hollow)
        precondition(hollow.faultCode == 1 && hollow.status.contains("読み込めませんでした"), "\(hollow.faultCode) \(hollow.status)")
        let broken = try insert(bundle("Broken") { try Data("not a program".utf8).write(to: $0) }); settle(broken)
        precondition(broken.faultCode == 1 && !broken.status.isEmpty, "\(broken.faultCode) \(broken.status)")
        print("  ", broken.status)
        let renamed = try insert(identifier: "VST3-Something else-1234-5678"); settle(renamed)
        precondition(renamed.faultCode == 1 && renamed.status.contains("一覧から選び直してください"), "\(renamed.faultCode) \(renamed.status)")
        try with(["AM_TEST_LOAD_CRASH": "1"]) {
            let crash = try insert(); settle(crash)
            precondition(crash.faultCode == 2 && crash.status == "読込中にプラグインが終了しました", "\(crash.faultCode) \(crash.status)")
        }
        pass("Missing, Intel-only, broken and replaced plugins say so and are not relaunched as crashes")
    }

    static func slowLoads() throws {
        try with(["AM_TEST_LOAD_SECONDS": "17"]) {
            let slow = try insert(); var notes = Set<String>()
            precondition(wait(30) { slow.refresh(); notes.insert(slow.status); return slow.isLoaded || slow.faultCode != 0 })
            precondition(slow.isLoaded && slow.faultCode == 0 && slow.status.isEmpty, "A 17 s load must complete: \(slow.status)")
            precondition(notes.contains("読込に時間がかかっています…"), "\(notes)")
            slow.shutdown()
        }
        HostedInsert.loadLimit = 1
        try with(["AM_TEST_LOAD_SECONDS": "60"]) {
            let stuck = try insert(); let pid = stuck.workerProcessID!; settle(stuck)
            precondition(stuck.faultCode == 1 && stuck.status == "プラグインの読込がタイムアウトしました" && kill(pid, 0) != 0, "\(stuck.faultCode) \(stuck.status)")
        }
        // A dialog shown while loading waits for the user, however long that takes.
        try with(["AM_TEST_LOAD_DIALOG": "4"]) {
            let dialog = try insert(); var notes = Set<String>(); let pid = dialog.workerProcessID!
            precondition(wait(3) { windowCount(pid) == 1 }, "The dialog must be visible")
            dialog.showEditor() // The edit button while loading.
            precondition(!checksFocus || wait(2) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }, "The edit button must raise the dialog")
            precondition(wait(12) { dialog.refresh(); notes.insert(dialog.status); return dialog.isLoaded || dialog.faultCode != 0 })
            precondition(dialog.isLoaded, "A plugin waiting in a dialog must not be killed: \(dialog.status)")
            precondition(notes.contains { $0.contains("応答を待っています") }, "\(notes)")
            dialog.shutdown()
        }
        HostedInsert.loadLimit = 180
        pass("Slow loads and dialogs while loading are waited for; a stuck load ends without a relaunch")
    }

    static func identifiers() throws {
        try? FileManager.default.removeItem(at: log)
        let first = try insert(state: Data("saved".utf8).base64EncodedString()); settle(first)
        let identifier = first.config.identifier ?? ""
        precondition(identifier.hasPrefix("VST3-Audiomeeter Test Behaviour-"), identifier)
        let second = try insert(identifier: identifier); settle(second)
        precondition(second.isLoaded && second.config.identifier == identifier, second.status)
        // Same class id under another name: the plugin was renamed by an update.
        let renamed = identifier.replacingOccurrences(of: "Test Behaviour", with: "Old Name")
        let third = try insert(identifier: renamed); settle(third)
        precondition(third.isLoaded && third.config.identifier == identifier, "\(third.status) \(third.config.identifier ?? "")")
        for slot in [first, second, third] { slot.shutdown() }
        pass("The loaded class is remembered, found directly, and still found after a rename")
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

    /// Scans private copies of the test plugins with a private cache; the user's plugin
    /// folders and catalog are not touched. Without moduleinfo.json the scanner has to load
    /// and create the plugin, as it does for most real ones.
    @MainActor static func scanning() throws {
        let manager = FileManager.default, cache = folder.appendingPathComponent("catalog.json")
        func library(_ name: String, _ plugins: [(String, String)]) throws -> URL {
            let root = folder.appendingPathComponent(name)
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            for (source, target) in plugins {
                let copy = root.appendingPathComponent(target + ".vst3")
                try manager.copyItem(atPath: source, toPath: copy.path)
                try? manager.removeItem(at: copy.appendingPathComponent("Contents/Resources/moduleinfo.json"))
            }
            return root.resolvingSymlinksInPath()
        }
        func scan(_ catalog: PluginCatalog, force: Bool = false) -> Double {
            let start = Date(); catalog.scan(force: force)
            precondition(wait(60) { !catalog.scanning }); return Date().timeIntervalSince(start)
        }
        let gain = artefacts + "VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3"
        let root = try library("scan", [(behaviour, "Behaviour"), (gain, "Gain")])
        try manager.createDirectory(at: root.appendingPathComponent("Nothing.vst3/Contents"), withIntermediateDirectories: true)

        // A crash costs only that plugin, is retried by later scans, and is forgotten once it works.
        try? manager.removeItem(at: log)
        with(["AM_TEST_LOAD_CRASH": "1"]) {
            let catalog = PluginCatalog(roots: [root], cacheURL: cache)
            _ = scan(catalog)
            precondition(catalog.entries.map(\.name) == ["Audiomeeter Test Gain"], "\(catalog.entries)")
            precondition(catalog.failures.count == 2 && catalog.failures[0].contains("異常終了") && catalog.failures[1].contains("macOS用"), "\(catalog.failures)")
        }
        let again = PluginCatalog(roots: [root], cacheURL: cache)
        with(["AM_TEST_EXIT_CRASH": "1"]) { _ = scan(again) } // Some plugins crash while unloading.
        precondition(again.entries.count == 2 && again.failures.count == 1, "\(again.failures)")
        let created = lines().filter { $0 == "create" }.count
        _ = scan(again)
        precondition(lines().filter { $0 == "create" }.count == created, "An unchanged library must not be scanned again")
        // A forced rescan that times out keeps the entry of an unchanged plugin.
        with(["AM_TEST_LOAD_SECONDS": "30"]) {
            let slow = PluginCatalog(roots: [root], cacheURL: cache, scanLimit: 2)
            precondition(scan(slow, force: true) < 10, "The time limit must end a hung scan")
            precondition(slow.entries.count == 2 && slow.failures.contains { $0.contains("タイムアウト") }, "\(slow.entries.count) \(slow.failures)")
        }
        // Caches from before the worker did the scanning recorded load errors as "no effects".
        let old = PluginScanRecord(fingerprint: "a", entries: [], error: nil, scanner: nil)
        precondition(PluginScanRecord.needsScan(old, fingerprint: "a") && !PluginScanRecord.needsScan(PluginScanRecord(fingerprint: "a", entries: [], error: nil), fingerprint: "a"))
        var failing = PluginScanRecord(fingerprint: "a", entries: [], error: "x", attempts: 1)
        for _ in 0..<2 { precondition(PluginScanRecord.needsScan(failing, fingerprint: "a")); failing = .merge(PluginScanRecord(fingerprint: "a", entries: [], error: "x", attempts: 1), previous: failing) }
        precondition(!PluginScanRecord.needsScan(failing, fingerprint: "a") && PluginScanRecord.needsScan(failing, fingerprint: "b"), "Three failures are final until the plugin changes")

        // Several at a time, and a cancelled scan ends its processes at once.
        let many = try library("many", (1...PluginCatalog.parallelScans).map { (behaviour, "Copy \($0)") })
        with(["AM_TEST_LOAD_SECONDS": "2"]) {
            let elapsed = scan(PluginCatalog(roots: [many], cacheURL: folder.appendingPathComponent("many.json")))
            if PluginCatalog.parallelScans > 1 { precondition(elapsed < 2 * Double(PluginCatalog.parallelScans), "Scans must overlap: \(elapsed) s") }
        }
        with(["AM_TEST_LOAD_SECONDS": "30"]) {
            let catalog = PluginCatalog(roots: [many], cacheURL: folder.appendingPathComponent("cancelled.json"))
            catalog.scan(); _ = wait(2) { false }; catalog.cancel()
            precondition(wait(3) { !catalog.scanning } && catalog.failures.isEmpty, "Cancelling must stop running scans and record nothing")
        }
        pass("Scanning isolates and retries crashes, explains broken bundles, runs in parallel and cancels at once")
    }
}
