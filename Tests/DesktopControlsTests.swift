import Foundation
@main struct DesktopControlsTests {
    static func testClicks() {
        var clicks = ClickSequence()
        func press(_ time: Double, _ x: Double = 0, system: Int = 1, _ interval: Double? = 0.4) -> Int { clicks.press(at: time, x: x, y: 0, systemCount: system, interval: interval) }
        precondition(press(1) == 1 && press(1.39) == 2 && press(1.5) == 3, "clicks within the interval belong together")
        precondition(press(2) == 1 && press(2.41) == 1, "a later click starts again")
        precondition(press(3) == 1 && press(3.1, 6) == 1 && press(3.2, 4) == 2, "both clicks must hit the same place")
        precondition(press(4, system: 2) == 1, "the Mac's count is not used with an interval of our own")
        _ = press(5); clicks.drag(x: 20, y: 0)
        precondition(press(5.2) == 1, "grabbing again after a drag is not a double-click")
        _ = press(6); clicks.drag(x: 3, y: 0)
        precondition(press(6.2) == 2, "a trembling hand does not end the double-click")
        precondition(press(7, system: 2, nil) == 2 && press(7.1, system: 1, nil) == 1, "nil follows the Mac")
        precondition(press(7.2) == 1, "changing the setting starts afresh")
    }
    static func main() throws {
        precondition(MixerMediaKey.action(0x0a00) == .increase)
        precondition(MixerMediaKey.action((1 << 16) | 0x0a00) == .decrease)
        precondition(MixerMediaKey.action((7 << 16) | 0x0a00) == .mute)
        precondition(MixerMediaKey.action((7 << 16) | 0x0a01) == nil)
        precondition(MixerMediaKey.action(0x0b00) == nil)
        precondition(MixerMediaKey.isVolumeKey(0x0b00))
        precondition(!MixerMediaKey.isVolumeKey((16 << 16) | 0x0a00))
        for eventType: UInt32 in [1, 2, 3, 4, 5, 6, 7, 22, 25, 26, 27] {
            precondition(!MixerMediaKey.shouldConsume(eventType: eventType, subtype: 8, data: 0x0a00))
        }
        precondition(!MixerMediaKey.shouldConsume(eventType: 14, subtype: 7, data: 0x0a00))
        precondition(MixerMediaKey.shouldConsume(eventType: 14, subtype: 8, data: 0x0a00))
        precondition(MixerMediaKey.shouldConsume(eventType: 14, subtype: 8, data: 0x0b00))
        var prefs = DesktopControlsPreferences()
        prefs.gainStep = .nan; prefs.overlayOpacity = 0; prefs.mediaTarget = 999
        prefs.hotkeys = [MixerHotkeyBinding(target: 104, action: .decrease, shortcut: MixerShortcut(keyCode: 80, modifiers: 4096)), MixerHotkeyBinding(target: 999)]
        prefs.normalize()
        precondition(prefs.gainStep == 1 && prefs.overlayOpacity == 0.15 && prefs.mediaTarget == 0 && prefs.hotkeys.count == 1)
        prefs.mediaTarget = 107
        prefs.hotkeys += [7, 107, 8, 108].map { MixerHotkeyBinding(target: $0) }
        prefs.normalize()
        precondition(prefs.mediaTarget == 107 && prefs.hotkeys.map(\.target) == [104, 7, 107], "B3 and AUX2 are valid targets; unknown ids are not")
        precondition(!MiniMixerAppSource.choices(virtualChannels: 2).contains(.aux2) && MiniMixerAppSource.choices(virtualChannels: 3) == MiniMixerAppSource.allCases)
        prefs.gainStep = 0.5; prefs.overlayMode = .held; prefs.overlayCorner = .bottomLeft
        prefs.showAppTrims = true; prefs.appTrimSource = .aux2
        prefs.overlayChannels[104] = MiniMixerChannel(fader: true, meter: false)
        prefs.reverseTrackpadScroll = false; prefs.reverseMouseScroll = true
        let restored = try JSONDecoder().decode(DesktopControlsPreferences.self, from: JSONEncoder().encode(prefs))
        precondition(restored == prefs)
        var oldJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as! [String: Any]
        oldJSON.removeValue(forKey: "reverseTrackpadScroll"); oldJSON.removeValue(forKey: "reverseMouseScroll")
        var migrated = try JSONDecoder().decode(DesktopControlsPreferences.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        migrated.normalize()
        precondition(migrated.reverseTrackpadScroll == true && migrated.reverseMouseScroll == true)
        precondition(migrated.hotkeys == prefs.hotkeys && migrated.overlayChannels == prefs.overlayChannels)
        precondition(MixerShortcut.overlayDefault.displayName == "⌃⇧Space")
        precondition(migrated.doubleClickSeconds == nil, "settings without an interval follow the Mac")
        migrated.doubleClickSeconds = 0.01; migrated.normalize(); precondition(migrated.doubleClickSeconds == 0.1)
        migrated.doubleClickSeconds = .nan; migrated.normalize(); precondition(migrated.doubleClickSeconds == nil)
        testClicks()
        print("Media key down/up/repeat isolation, preference bounds, channel selection and shortcut persistence passed")
    }
}
