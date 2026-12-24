import SwiftUI

/// Input strip. Hardware and virtual inputs share the header, routing, mute/solo and
/// fader; only the tone section differs.
struct ChannelStripView: View {
    let stripID: StripID
    @ObservedObject var appState: AppState
    @Environment(\.mixerLayout) private var layout

    private var settings: StripSettings { appState.strips[stripID] ?? StripSettings() }
    private var target: InsertTarget { .strip(stripID) }

    var body: some View {
        VStack(spacing: 6) {
            StripHeader(title: L10n.text(stripID.name), short: stripID.shortName, colour: stripID.isHardware ? VMTheme.textPrimary : VMTheme.textGold, tape: VMTheme.ledAActive.opacity(stripID.isHardware ? 1 : 0), virtual: stripID.isVirtual)
            DeviceMenu(devices: appState.inputDevices, currentUID: settings.deviceUID,
                       disconnected: appState.disconnectedDeviceLabel(uid: settings.deviceUID, name: settings.deviceName),
                       placeholder: L10n.text("入力デバイスを選択…"), background: stripID.isHardware ? VMTheme.hwHeaderBg : VMTheme.virtualHeaderBg) {
                appState.setStripDevice(strip: stripID, device: $0)
            }
            VStack(spacing: 5) {
                if stripID.isHardware { hardwareTone } else { virtualTone }
                Spacer(minLength: 0)
                InsertKey(appState: appState, target: target)
                if stripID.isVirtual { StereoPanView(appState: appState, strip: stripID) }
            }
            .frame(height: MixerLayout.controlsHeight, alignment: .top)

            RoutingButtonsView(routing: settings.routing, buses: appState.visibleBuses) { appState.toggleRouting(strip: stripID, bus: $0) }
            HStack(spacing: 3) {
                LEDButton(label: L10n.text("Mute"), isActive: settings.isMuted, activeColor: VMTheme.ledMuteActive) { appState.toggleStripMute(strip: stripID) }
                LEDButton(label: L10n.text("Solo"), isActive: settings.isSolo, activeColor: VMTheme.ledSoloActive) { appState.toggleStripSolo(strip: stripID) }
            }
            Spacer(minLength: 0)
            FaderSection(gainDB: Binding(get: { settings.gainDB }, set: { appState.setStripGain(strip: stripID, gainDB: $0) }),
                         meters: appState.meterStore, target: target, height: layout.faderHeight, controls: appState.desktopControls,
                         onMIDILearn: { appState.beginMIDILearn(target: target.id, parameter: .gain) })
        }
        .padding(6).frame(width: layout.stripWidth, height: layout.stripHeight).background(StripPanel())
    }

    private var hardwareTone: some View {
        VStack(spacing: 6) {
            InputPadView(appState: appState, strip: stripID)
            HStack(spacing: 14) {
                RotaryKnobView(title: "COMP", value: Binding(get: { settings.dynamics.compKnob }, set: { appState.setStripDynamics(strip: stripID, comp: $0) }), range: 0...10, tint: VMTheme.ledAActive)
                RotaryKnobView(title: "GATE", value: Binding(get: { settings.dynamics.gateKnob }, set: { appState.setStripDynamics(strip: stripID, gate: $0) }), range: 0...10, tint: VMTheme.ledAActive)
            }
        }
    }

    private func hasEQPreset(_ slot: Int) -> Bool {
        guard let presets = appState.stripEQPresets[stripID.rawValue], presets.indices.contains(slot) else { return false }
        return presets[slot] != nil
    }
    private func tone(_ title: String, _ value: Float, _ set: @escaping (Float) -> Void) -> some View {
        RotaryKnobView(title: title, value: Binding(get: { value }, set: set), range: -12...12, unit: "dB", isDB: true, diameter: layout.stripWidth < 130 ? 28 : 32, showsUnit: layout.stripWidth >= 130)
    }
    private var virtualTone: some View {
        VStack(spacing: 6) {
            VMMenu {
                ForEach(0..<3) { slot in
                    Button(L10n.text("プリセット{0}を呼出", [String(slot + 1)])) { appState.loadStripEQPreset(strip: stripID, slot: slot) }.disabled(!hasEQPreset(slot))
                    Button(L10n.text("現在のEQをプリセット{0}に保存", [String(slot + 1)])) { appState.saveStripEQPreset(strip: stripID, slot: slot) }
                    if slot < 2 { Divider() }
                }
            } label: { VMMenuLabel(text: L10n.text("EQUALIZER"), colour: VMTheme.textSecondary, font: VMTheme.fontLabel, height: 18) }
            .help(L10n.text("3つのEQプリセットを保存・呼出"))
            HStack(spacing: 2) {
                tone(L10n.text("BASS"), settings.eq.lowGainDB) { appState.setStripEQ(strip: stripID, low: $0) }
                tone(L10n.text("MED"), settings.eq.midGainDB) { appState.setStripEQ(strip: stripID, mid: $0) }
                tone(L10n.text("TREBLE"), settings.eq.highGainDB) { appState.setStripEQ(strip: stripID, high: $0) }
            }
            LEDButton(label: "KARAOKE", isActive: settings.isKaraoke, activeColor: VMTheme.ledMuteActive, fontSize: 9) { appState.toggleStripKaraoke(strip: stripID) }
                .help(L10n.text("中央に定位したボーカルを抑えます"))
            LEDButton(label: L10n.text("アプリ別音量"), isActive: false, activeColor: VMTheme.on, fontSize: 9) { DialogCenter.shared.show(.apps(stripID)) }
                .help(L10n.text("この仮想デバイスに出力中のアプリとトリム"))
        }
    }
}

/// Channel name. On the studio desk it is written on a strip of tape.
struct StripHeader: View {
    let title: String
    let short: String
    let colour: Color
    var tape: Color = .clear
    var virtual = false
    var body: some View {
        if VMTheme.p.tape {
            Text(title).font(VMTheme.font(12, .bold)).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(SkinPalette.hex(0x1c1b17))
                .padding(.horizontal, 4).frame(maxWidth: .infinity).frame(height: 20)
                .background(SkinPalette.hex(virtual ? 0xe5c98b : 0xdcd8c8))
                .rotationEffect(.degrees(0)).help(title)
        } else {
            Text(title).font(VMTheme.fontTitle).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(colour).frame(height: 18).help(title)
        }
    }
}

/// Panel behind a strip or bus.
struct StripPanel: View {
    var body: some View {
        LinearGradient(colors: [VMTheme.stripBgTop, VMTheme.stripBgBottom], startPoint: .top, endPoint: .bottom)
            .overlay(Rectangle().strokeBorder(VMTheme.panelBorder.opacity(0.8), lineWidth: 1))
    }
}

/// "INSERT" key of an input strip: click switches the chain, right-click opens the rack.
struct InsertKey: View {
    @ObservedObject var appState: AppState
    let target: InsertTarget
    var body: some View {
        let count = (appState.insertConfigs[target] ?? []).count
        DualActionButton(title: "INSERT · \(count)", isActive: count > 0 && appState.insertChainIsEnabled(target),
                         onLeftClick: { count == 0 ? DialogCenter.shared.show(.inserts(target)) : appState.toggleInsertChain(target) },
                         onRightClick: { DialogCenter.shared.show(.inserts(target)) }, fontSize: 9, tip: L10n.text(count == 0 ? "クリック: エフェクトを追加" : "左クリック: ON/OFF、右クリック: 編集"))
            .frame(height: 20)
    }
}

/// Bus sends: physical A buses on the first row, virtual B buses on the second.
struct RoutingButtonsView: View {
    let routing: RoutingMatrix
    let buses: [BusID]
    let onToggle: (BusID) -> Void
    var body: some View {
        VStack(spacing: 3) {
            row(buses.filter(\.isPhysical)); row(buses.filter(\.isVirtual))
        }
    }
    private func row(_ row: [BusID]) -> some View {
        HStack(spacing: 3) {
            ForEach(row) { bus in LEDButton(label: bus.name, isActive: routing[bus], activeColor: VMTheme.bus(bus), fontSize: row.count > 4 ? 9 : 10) { onToggle(bus) } }
        }
    }
}
