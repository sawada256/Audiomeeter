import SwiftUI

/// Top-bar selector for the Mac's default output (what apps play to), with a one-tap
/// switch to Audiomeeter VAIO and back to the previous device.
struct SystemOutputControl: View {
    @ObservedObject var appState: AppState
    var body: some View {
        let current = appState.outputDevices.first { $0.id == appState.systemOutputDeviceID }
        HStack(spacing: 4) {
            VMMenu {
                ForEach(appState.systemOutputChoices) { device in
                    Button { appState.setSystemOutput(device) } label: {
                        if device.id == appState.systemOutputDeviceID { Label(device.name, systemImage: "checkmark") } else { Text(device.name) }
                    }
                }
            } label: {
                // Long device names truncate instead of pushing the VAIO button onto two lines.
                VMMenuLabel(text: L10n.text("Mac出力: {0}", [current?.name ?? "—"]), systemImage: "speaker.wave.2.fill", font: VMTheme.font(11, .semibold))
            }
            .frame(minWidth: 120, idealWidth: 230, maxWidth: 230)
            .help(L10n.text("アプリの音の出力先（コントロールセンターの「サウンド」と同じ設定）"))
            LEDButton(label: "→ VAIO", isActive: appState.systemOutputIsVAIO, activeColor: VMTheme.on, height: 22) { appState.toggleSystemOutputVAIO() }.frame(width: 62)
                .help(appState.systemOutputIsVAIO ? L10n.text("もう一度押すと直前の出力先に戻します") : L10n.text("Macの出力先をAudiomeeter VAIOにします"))
        }
    }
}

/// The macOS volume of the device on a physical bus. That volume is applied by the device
/// after Audiomeeter's mix, so this bar shows and adjusts the final trim.
struct DeviceVolumeBar: View {
    @ObservedObject var appState: AppState
    let bus: BusID
    private func note(_ text: String, _ help: String) -> some View {
        Text(text).font(VMTheme.font(8.5)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(VMTheme.textSecondary).help(help)
    }
    var body: some View {
        if bus.isPhysical, let state = appState.busDeviceVolumes[bus] {
            // A driver may report anything; Int(_:) traps on NaN and infinity.
            if let volume = state.volume.map({ $0.isFinite ? $0 : 0 }) {
                let silent = state.muted == true || volume < 0.01
                HStack(spacing: 1) {
                    Button { appState.toggleBusDeviceMute(bus) } label: {
                        Image(systemName: state.muted == true ? "speaker.slash.fill" : volume < 0.01 ? "speaker.fill" : "speaker.wave.1.fill")
                            .font(.system(size: 9)).foregroundStyle(silent ? VMTheme.danger : VMTheme.textSecondary).frame(width: 13, height: 18).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(state.muted == nil).accessibilityLabel(L10n.text("デバイスのミュート"))
                    VMSlider(value: Binding(get: { Double(volume) }, set: { appState.setBusDeviceVolume(bus, Float($0)) }), range: 0...1, neutral: 1, step: 0.01,
                             label: L10n.text("デバイス音量"), text: "\(Int((volume * 100).rounded()))%", tint: silent ? VMTheme.textSecondary : nil)
                    Text("\(Int((volume * 100).rounded()))").font(VMTheme.font(8.5, .semibold, digits: true)).foregroundStyle(VMTheme.textSecondary).frame(width: 18, alignment: .trailing)
                }
                .help(L10n.text("Macの出力音量（このデバイスでの最終的な音量）。0%やミュートだとAudiomeeterの音も聞こえません。"))
            } else {
                note(L10n.text("OS音量なし"), L10n.text("このデバイスにはmacOSの音量コントロールがありません。音量はフェーダーで調整します。"))
            }
        } else if bus.isVirtual {
            note(L10n.text("フェーダーで調整"), L10n.text("仮想出力（B）のOS音量は仮想入力（VAIO/AUX）と共通の設定で、通常は100%に維持されます。音量はBバスのフェーダーで調整してください。"))
        } else {
            Color.clear
        }
    }
}
