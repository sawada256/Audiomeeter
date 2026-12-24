import Foundation
@main struct MacroScriptTests {
    static func main() throws {
        // Voicemeeter-style statements, separators, comments and both index brackets.
        let script = """
        Strip[0].A1 = 1; Strip(3).Mute = toggle   // comment
        Bus[1].Gain -= 3.5
        # full-line comment
        Scene = "配信; 夜"
        Recorder.Record = 1; Button[2].State = 0
        bus[0].eq.on = 1
        """
        let parsed = MacroScript.parse(script)
        precondition(parsed.errors.isEmpty, "\(parsed.errors)")
        precondition(parsed.commands == [
            MacroCommand(object: .strip(0), property: .a1, operation: .set, value: .number(1)),
            MacroCommand(object: .strip(3), property: .mute, operation: .set, value: .toggle),
            MacroCommand(object: .bus(1), property: .gain, operation: .subtract, value: .number(3.5)),
            MacroCommand(object: .scene, property: nil, operation: .set, value: .text("配信; 夜")),
            MacroCommand(object: .recorder, property: .record, operation: .set, value: .number(1)),
            MacroCommand(object: .button(2), property: .state, operation: .set, value: .number(0)),
            MacroCommand(object: .bus(0), property: .eqon, operation: .set, value: .number(1)),
        ], "\(parsed.commands)")

        // Errors carry line numbers; invalid combinations are rejected.
        let bad = MacroScript.parse("Strip[0].A1 = 1\nBus[0].Solo = 1\nStrip[x].Mute = 1\nStrip[0].Mute += 1\nFoo = 2\nStrip[0].Gain = loud")
        precondition(bad.commands.count == 1 && bad.errors.map(\.line) == [2, 3, 4, 5, 6], "\(bad.errors)")

        // '#', '//', '+=' and '-=' inside a quoted scene name are text, not syntax.
        let quoted = MacroScript.parse("Scene = \"Live #2\" # comment\nScene = \"A//B\"; Scene = \"a+=b\" // c\nScene = \"x-=1\"\nBus[0].Gain=-3;Bus[0].Gain-=3")
        precondition(quoted.errors.isEmpty, "\(quoted.errors)")
        precondition(quoted.commands.map(\.value) == [.text("Live #2"), .text("A//B"), .text("a+=b"), .text("x-=1"), .number(-3), .number(3)], "\(quoted.commands)")
        precondition(quoted.commands.map(\.operation) == [.set, .set, .set, .set, .set, .subtract])

        // A numeric scene index that an Int cannot hold is ignored instead of trapping.
        precondition(MacroScript.parse("Scene = 1e30").commands == [MacroCommand(object: .scene, property: nil, operation: .set, value: .number(1e30))])
        precondition(MacroScript.index(1e30) == nil && MacroScript.index(-1e30) == nil && MacroScript.index(2.9) == 2 && MacroScript.index(0) == 0)

        let expansion = MacroScript.parse("Strip[7].B3 = toggle; Bus[7].Gain = -6")
        precondition(expansion.errors.isEmpty && expansion.commands == [
            MacroCommand(object: .strip(7), property: .b3, operation: .set, value: .toggle),
            MacroCommand(object: .bus(7), property: .gain, operation: .set, value: .number(-6))], "\(expansion)")
        precondition(MacroProperty.b3.bus == .B3 && Set(MacroProperty.allCases.compactMap(\.bus)) == Set(BusID.allCases))

        // Value helpers.
        precondition(MacroScript.number(current: 0, operation: .subtract, value: .number(70), range: -60...12) == -60)
        precondition(MacroScript.number(current: -6, operation: .add, value: .number(3), range: -60...12) == -3)
        precondition(MacroScript.number(current: 0, operation: .set, value: .toggle, range: -60...12) == nil)
        precondition(MacroScript.flag(current: true, value: .toggle) == false && MacroScript.flag(current: false, value: .number(2)) == true)

        // Scenes recall only their scope and never devices or channels.
        var saved = StripSettings(deviceUID: "saved-device", gainDB: -12, isMuted: true, routing: RoutingMatrix(a1: false, b2: true))
        saved.pan = 0.5; saved.leftChannel = 4; saved.eq.lowGainDB = 6
        var current = StripSettings(deviceUID: "live-device", gainDB: 0, routing: RoutingMatrix(a1: true))
        current.leftChannel = 0
        var scope = SceneScope(); scope.eq = false
        let merged = MixerScene.merge(saved, into: current, scope: scope)
        precondition(merged.deviceUID == "live-device" && merged.leftChannel == 0, "Devices and channels are never recalled")
        precondition(merged.gainDB == -12 && merged.pan == 0.5 && merged.isMuted && merged.routing == RoutingMatrix(b2: true))
        precondition(merged.eq.lowGainDB == 0, "Out-of-scope EQ must be kept")
        var bus = BusSettings(gainDB: -3, isMuted: true); bus.limiterThresholdDB = -6; bus.deviceUID = "a"
        var live = BusSettings(); live.deviceUID = "b"
        scope = SceneScope(); scope.mutes = false
        let mergedBus = MixerScene.merge(bus, into: live, scope: scope)
        precondition(mergedBus.gainDB == -3 && !mergedBus.isMuted && mergedBus.limiterThresholdDB == -6 && mergedBus.deviceUID == "b")

        // Library round trip, including legacy routing without A4/A5 keys.
        var scene = MixerScene(name: "Live"); scene.strips[0] = saved; scene.insertBypass[UUID()] = .latency; scene.insertBypass[UUID()] = .some(nil)
        var button = MacroButton(); button.mode = .toggle; button.group = 2; button.onScript = "Scene = \"Live\""
        let library = MacroLibrary(buttons: [button], scenes: [scene])
        let decoded = try JSONDecoder().decode(MacroLibrary.self, from: JSONEncoder().encode(library))
        precondition(decoded.buttons == [button] && decoded.scenes == [scene])
        let legacy = try JSONDecoder().decode(RoutingMatrix.self, from: Data(#"{"a1":true,"a2":false,"a3":false,"b1":true,"b2":false}"#.utf8))
        precondition(legacy == RoutingMatrix(a1: true, b1: true) && legacy[.A5] == false)
        precondition(legacy[.B3] == false && legacy == RoutingMatrix(a1: true, b1: true, b3: false), "A missing B3 key means not routed")
        let routed = try JSONDecoder().decode(RoutingMatrix.self, from: JSONEncoder().encode(RoutingMatrix(b3: true)))
        precondition(routed[.B3] && routed != RoutingMatrix())
        // Raw values are the keys of saved strips, buses, inserts and MIDI targets.
        precondition(StripID.allCases.map(\.rawValue) == [0, 1, 2, 5, 6, 3, 4, 7] && BusID.allCases.map(\.rawValue) == [0, 1, 2, 5, 6, 3, 4, 7])
        precondition(InsertTarget.strip(.virtualAUX2).id == 107 && InsertTarget.bus(.B3).id == 7)
        for target in InsertTarget.all { precondition(InsertTarget.from(target.id) == target) }
        // Settings saved before the color pad rename still load (key and mode value).
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(StripSettings())) as! [String: Any]
        let pad = old.removeValue(forKey: "intellipan")
        precondition(pad != nil, "The color pad keeps its original settings key")
        old["intellipan"] = ["x": 0.25, "y": -0.5]; old["padMode"] = "INTELLIPAN"
        let migrated = try JSONDecoder().decode(StripSettings.self, from: JSONSerialization.data(withJSONObject: old))
        precondition(migrated.padMode == .colorPan && migrated.colorPad == PadState(x: 0.25, y: -0.5))
        // The name of an unplugged strip device survives a relaunch; older files have no key.
        precondition(migrated.deviceName == nil)
        var named = StripSettings(deviceUID: "usb-mic"); named.deviceName = "USB Mic"
        let restoredName = try JSONDecoder().decode(StripSettings.self, from: JSONEncoder().encode(named)).deviceName
        precondition(restoredName == "USB Mic", "A strip's device name must be saved like a bus's")
        let renamed = try JSONDecoder().decode(InputPadMode.self, from: Data(#""COLOR PAN""#.utf8))
        precondition(renamed == .colorPan)
        precondition(DedicatedDevice.returnBus("AudiomeeterB2_UID") == .B2 && DedicatedDevice.returnBus(nil) == nil)
        precondition(DedicatedDevice.returnBus("AudiomeeterB3_UID") == .B3 && DedicatedDevice.returns.contains("AudiomeeterB3_UID"))
        precondition(DedicatedDevice.playbackStrip("AudiomeeterAUX2_UID") == .virtualAUX2 && DedicatedDevice.playbackStrip("AudiomeeterAUX_UID") == .virtualAUX && DedicatedDevice.playbackStrip("AudiomeeterB3_UID") == nil)

        // Layout: the older 3+2 default, the full 5+3 expansion, order, and bad saved counts.
        let small = ChannelLayout(), large = ChannelLayout(hardwareInputs: 5, physicalBuses: 5, virtualChannels: 3)
        precondition(small.strips == [.hardware1, .hardware2, .hardware3, .virtualVAIO, .virtualAUX] && small.buses == [.A1, .A2, .A3, .B1, .B2])
        precondition(large.strips.map(\.shortName) == ["IN 1", "IN 2", "IN 3", "IN 4", "IN 5", "VAIO", "AUX", "AUX2"])
        precondition(large.buses.map(\.name) == ["A1", "A2", "A3", "A4", "A5", "B1", "B2", "B3"] && large.hiddenTargets.isEmpty)
        precondition(small.hiddenTargets == [.strip(.hardware4), .strip(.hardware5), .strip(.virtualAUX2), .bus(.A4), .bus(.A5), .bus(.B3)])
        precondition(ChannelLayout(virtualChannels: 3).strips.last == .virtualAUX2 && ChannelLayout(virtualChannels: 3).buses.last == .B3)
        precondition(ChannelLayout(hardwareInputs: 99, physicalBuses: -1, virtualChannels: 0) == ChannelLayout(hardwareInputs: 5, physicalBuses: 3, virtualChannels: 2))
        print("Macro scripts passed: parsing, errors, value helpers, scoped scene merge, library and legacy routing decode")
    }
}
