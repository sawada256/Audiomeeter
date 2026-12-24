import SwiftUI

/// MIDI controller assignment table (Voicemeeter "MIDI Mapping" / DAW "MIDI Learn").
struct MIDISettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var monitor: MIDIMonitor
    private var targets: [Int] {
        state.visibleStrips.map { InsertTarget.strip($0).id } + state.visibleBuses.map { InsertTarget.bus($0).id }
            + [midiRecorderTarget, midiPluginTarget, midiMacroTarget, midiSceneTarget]
    }

    private func mappingBinding<T>(_ id: UUID, _ key: WritableKeyPath<MIDIMapping, T>, fallback: T) -> Binding<T> {
        Binding(get: { state.midiMappings.first { $0.id == id }?[keyPath: key] ?? fallback },
                set: { value in state.updateMIDIMapping(id) { $0[keyPath: key] = value } })
    }

    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("MIDIコントローラー")) {
                SettingsToggle(L10n.text("MIDIコントローラーで操作する"), isOn: Binding(get: { state.midiEnabled }, set: state.setMIDIEnabled))
                SettingsNote(monitor.sources.isEmpty ? L10n.text("MIDI入力: 接続されたデバイスはありません") : L10n.text("MIDI入力: {0}", [monitor.sources.joined(separator: ", ")]))
                SettingsNote(L10n.text("最後に受信: {0}", [monitor.lastMessage.isEmpty ? "—" : monitor.lastMessage]))
            }
            SettingsSection(title: L10n.text("割り当て"), note: L10n.text("「Learn」を押してからつまみ・フェーダー・ボタンを動かすと割り当てます。フェーダーの右クリックからも登録できます。ピックアップON: 絶対値のつまみが現在値に到達するまで反映せず、値の飛びを防ぎます。")) {
                ForEach(state.midiMappings) { mapping in row(mapping) }
                HStack {
                    Button(L10n.text("＋ 割り当てを追加")) { _ = state.addMIDIMapping() }.buttonStyle(.vm).disabled(state.midiMappings.count >= 256)
                    Spacer()
                    if state.midiLearnMappingID != nil { Button(L10n.text("Learnを中止")) { state.cancelMIDILearn() }.buttonStyle(.vm) }
                }
            }
        }
    }

    private func row(_ mapping: MIDIMapping) -> some View {
        let learning = state.midiLearnMappingID == mapping.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                VMPicker(L10n.text("対象"), selection: mappingBinding(mapping.id, \.target, fallback: 100), options: targets.map { ($0, state.midiTargetName($0)) }, width: 110)
                targetDetail(mapping)
                Button { state.beginMIDILearn(mapping: mapping.id) } label: {
                    Text(learning ? L10n.text("操作子を動かしてください…") : (mapping.trigger?.displayName ?? L10n.text("未割り当て"))).font(VMTheme.font(11, .semibold)).padding(.horizontal, 6)
                }
                .buttonStyle(KeyButtonStyle(active: learning, color: VMTheme.ledSoloActive, height: 23))
                .help(L10n.text("クリックしてLearn。もう一度クリックで中止"))
                Button { state.removeMIDIMapping(mapping.id) } label: { Image(systemName: "trash") }.buttonStyle(.vmDestructive).accessibilityLabel(L10n.text("削除"))
            }
            HStack(spacing: 10) {
                if mapping.parameter.isButton {
                    if mapping.parameter != .macroButton && mapping.parameter != .recallScene {
                        Text(L10n.text("ボタン動作")).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
                        VMPicker(L10n.text("ボタン動作"), selection: mappingBinding(mapping.id, \.button, fallback: .toggle), options: MIDIButtonMode.allCases.map { ($0, $0.name) }, width: 190)
                    }
                } else {
                    Text(L10n.text("値の形式")).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
                    VMPicker(L10n.text("値の形式"), selection: mappingBinding(mapping.id, \.mode, fallback: .absolute), options: MIDIValueMode.allCases.map { ($0, $0.name) }, width: 190)
                    Toggle(L10n.text("ピックアップ"), isOn: mappingBinding(mapping.id, \.pickup, fallback: true)).disabled(mapping.mode != .absolute)
                }
                if mapping.target == midiPluginTarget {
                    Button(L10n.text("最後に操作したパラメーター")) { state.useLastTouchedParameter(mapping.id) }.buttonStyle(.vmCompact)
                        .help(L10n.text("プラグインの画面で動かしたパラメーターを割り当てます"))
                }
            }
        }
        .padding(8)
        .background(learning ? VMTheme.ledSoloActive.opacity(0.25) : VMTheme.panelBackground, in: VMTheme.shape)
        .overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }

    @ViewBuilder private func targetDetail(_ mapping: MIDIMapping) -> some View {
        switch mapping.target {
        case midiPluginTarget:
            VMPicker<UUID?>(L10n.text("プラグインを選択"), selection: Binding(get: { mapping.pluginInsertID }, set: { value in state.updateMIDIMapping(mapping.id) { $0.pluginInsertID = value; $0.pluginParameter = nil } }),
                            options: [(nil, L10n.text("プラグインを選択"))] + state.midiPluginChoices.map { (Optional($0.id), $0.label) }, width: 150)
            VMPicker(L10n.text("パラメーター"), selection: Binding(get: { mapping.pluginParameter ?? -1 }, set: { value in state.updateMIDIMapping(mapping.id) { $0.pluginParameter = value < 0 ? nil : value } }),
                     options: [(-1, L10n.text("パラメーター"))] + state.pluginParameters(mapping.pluginInsertID).map { ($0.index, $0.name.isEmpty ? "#\($0.index)" : $0.name) }, width: 150)
        case midiMacroTarget:
            VMPicker<UUID?>(L10n.text("ボタンを選択"), selection: Binding(get: { mapping.macroID }, set: { value in state.updateMIDIMapping(mapping.id) { $0.macroID = value } }),
                            options: [(nil, L10n.text("ボタンを選択"))] + state.macroButtons.map { (Optional($0.id), $0.name) }, width: 200)
        case midiSceneTarget:
            VMPicker<UUID?>(L10n.text("シーンを選択"), selection: Binding(get: { mapping.sceneID }, set: { value in state.updateMIDIMapping(mapping.id) { $0.sceneID = value } }),
                            options: [(nil, L10n.text("シーンを選択"))] + state.scenes.map { (Optional($0.id), $0.name) }, width: 200)
        default:
            VMPicker(L10n.text("操作"), selection: mappingBinding(mapping.id, \.parameter, fallback: .gain),
                     options: MIDIControlParameter.available(for: mapping.target).filter { $0.routedBus.map(state.visibleBuses.contains) ?? true }.map { ($0, $0.name) }, width: 150)
        }
    }
}
