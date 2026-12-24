import SwiftUI
import AppKit

/// Plugin chain of one strip or bus.
struct InsertRackView: View {
    @ObservedObject var appState: AppState
    let target: InsertTarget

    private func latencyText(_ samples: Int) -> String {
        String(format: "%d smp (%.2f ms)", samples, Double(samples) / max(1, appState.engineSampleRate) * 1000)
    }
    var body: some View {
        DialogFrame(title: "INSERT", subtitle: target.name, width: 760, height: 580, accessory: {
            Toggle("ON", isOn: Binding(get: { appState.insertChainIsEnabled(target) }, set: { _ in appState.toggleInsertChain(target) })).fixedSize()
        }) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(InsertPosition.allCases, id: \.self) { position in section(position) }
                        SettingsNote(L10n.text("PRE → EQ／ダイナミクス／フェーダー → POST → 遅延補正") + "\n" + L10n.text("サイドチェイン: 入力はPREインサート前、バスはインサート・フェーダー・追加ディレイ後／最終出力の自動補正前。循環接続のみ前のブロックを使用します。各プラグインのプロセス通信には別途1ブロックの遅延があります。"))
                    }.padding(18)
                }
                Rectangle().fill(VMTheme.panelBorder).frame(height: 1)
                Text(L10n.text("プラグイン遅延: {0} / 同期ディレイ: {1} / 経路補正: {2}", [latencyText(appState.insertLatencies[target] ?? 0), latencyText(appState.sidechainAlignmentSamples(target: target)), latencyText(appState.compensationSamples(target: target))]))
                    .font(VMTheme.font(11, .medium, digits: true)).foregroundStyle(VMTheme.textSecondary).lineLimit(1)
                    .padding(.horizontal, 18).frame(maxWidth: .infinity, alignment: .leading).frame(height: 30).background(VMTheme.panelBackgroundDark)
            }
        }
        .onDisappear { appState.capturePluginStates() }
    }

    private func section(_ position: InsertPosition) -> some View {
        let slots = (appState.insertConfigs[target] ?? []).filter { $0.position == position }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(position.rawValue) FADER").font(VMTheme.font(12.5, .bold))
                Spacer()
                Button(L10n.text("＋ VST3を挿入")) { DialogCenter.shared.show(.pluginPicker(target, position)) }.buttonStyle(.vm).disabled(!appState.pluginHostingAvailable)
            }
            if slots.isEmpty { SettingsNote(L10n.text("インサートなし")) }
            ForEach(slots) { card($0) }
        }
    }

    private func icon(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }.buttonStyle(.vmCompact).help(label).accessibilityLabel(label)
    }

    private func card(_ slot: InsertConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                VMSegmented(L10n.text("バイパス"), selection: Binding(get: { slot.effectiveBypass?.rawValue ?? "on" }, set: { appState.setInsertBypass(target: target, id: slot.id, mode: InsertBypassMode(rawValue: $0)) }),
                            options: [("on", L10n.text("有効")), (InsertBypassMode.latency.rawValue, L10n.text("簡易")), (InsertBypassMode.full.rawValue, L10n.text("完全"))], height: 21, fontSize: 10.5)
                    .frame(width: 156).help(InsertBypassUI.help(slot))
                Text(slot.name).font(VMTheme.font(13, .bold)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(slot.bypassed ? VMTheme.textSecondary : VMTheme.textPrimary).opacity(slot.isFullyBypassed ? 0.6 : 1)
                Button(L10n.text("編集")) { appState.editInsert(target: target, id: slot.id) }.buttonStyle(.vmCompact)
                icon("arrow.up", L10n.text("上へ移動")) { appState.changeInsert(target: target, id: slot.id, move: -1) }
                icon("arrow.down", L10n.text("下へ移動")) { appState.changeInsert(target: target, id: slot.id, move: 1) }
                Button { appState.changeInsert(target: target, id: slot.id, remove: true) } label: { Image(systemName: "trash") }.buttonStyle(.vmDestructive).accessibilityLabel(L10n.text("削除"))
            }
            HStack(spacing: 8) {
                caption(L10n.text("MIDI入力"))
                VMPicker(L10n.text("MIDI入力"), selection: Binding(get: { slot.midiInput ?? -1 }, set: { appState.setInsertMIDIInput(target: target, id: slot.id, channel: $0 < 0 ? nil : $0) }),
                         options: [(-1, "OFF"), (0, L10n.text("全チャンネル"))] + (1...16).map { ($0, "CH \($0)") }, width: 120, compact: true)
                Button(L10n.text("パラメーターをMIDIに割り当て")) { appState.beginPluginParameterLearn(insert: slot.id, parameter: nil) }.buttonStyle(.vmCompact)
                    .help(L10n.text("Learnを開始します。設定の「MIDI」で「最後に操作したパラメーター」を選ぶか、一覧から選んでください。"))
                if slot.isSoftBypassed && appState.insertHasBypassParameter[slot.id] == false { SettingsNote(L10n.text("プラグインにバイパス機能がないため、遅延を合わせた原音を出力中")) }
            }
            if (appState.insertSideChannels[slot.id] ?? 0) > 0 { sidechain(slot) }
            if let parts = appState.insertPartNames[slot.id], !parts.isEmpty { partRoutes(slot, parts) }
            if let status = appState.insertStatus[slot.id], !status.isEmpty {
                HStack { SettingsNote(status); Spacer(); Button(L10n.text("再読込")) { appState.retryInsert(target: target, id: slot.id) }.buttonStyle(.vmCompact) }
            }
        }
        .padding(10).background(VMTheme.panelBackgroundDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }
    private func caption(_ text: String) -> some View { Text(text).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary) }

    private func sidechain(_ slot: InsertConfig) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                caption(L10n.text("サイドチェイン"))
                VMPicker(L10n.text("サイドチェイン"), selection: Binding<Int>(get: { slot.sidechainBus.map { 100 + $0.rawValue } ?? slot.sidechain?.rawValue ?? -1 }, set: { source in
                    appState.setInsertSidechain(target: target, id: slot.id, strip: source >= 0 && source < 100 ? StripID(rawValue: source) : nil, bus: source >= 100 ? BusID(rawValue: source - 100) : nil)
                }), options: [(-1, L10n.text("未設定（無音）"))] + appState.visibleStrips.map { ($0.rawValue, $0.shortName) } + appState.visibleBuses.map { (100 + $0.rawValue, $0.name) }, width: 170, compact: true)
                if let bus = slot.sidechainBus {
                    SettingsNote(appState.sidechainUsesPreviousBlock(target: target, bus: bus) ? L10n.text("循環接続: 1ブロック前（{0}）・同期対象外", [latencyText(Int(appState.engineBufferSize))]) : L10n.text("同じブロックのバス出力を使用"))
                }
            }
            if appState.sidechainAlignmentEnabled && !slot.bypassed { SettingsNote(L10n.text("本線への同期ディレイ: {0}", [latencyText(appState.insertAlignmentDelays[slot.id] ?? 0)])) }
        }
    }

    /// Para-out. One row per part the plugin publishes, each with its own destination.
    /// Sends are pre-fader, so a part still reaches its bus when it is muted in the plugin.
    private func partRoutes(_ slot: InsertConfig, _ parts: [String]) -> some View {
        // Values are graph nodes: input strips, then buses. An insert cannot send to the
        // strip or bus it sits on.
        let options: [(value: Int, title: String)] = [(-1, L10n.text("送らない"))]
            + appState.visibleBuses.filter { target != .bus($0) }.map { (MixerTopology.node($0), $0.name) }
            + appState.visibleStrips.filter { target != .strip($0) }.map { (MixerTopology.node($0), L10n.text("入力: {0}", [$0.name])) }
        return VStack(alignment: .leading, spacing: 5) {
            Text(L10n.text("パラアウト（送り先）")).font(VMTheme.font(11, .bold)).foregroundStyle(VMTheme.textSecondary)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], spacing: 5) {
                ForEach(Array(parts.enumerated()), id: \.offset) { index, name in
                    HStack {
                        Text(name).font(VMTheme.fontBody).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        VMPicker(name, selection: Binding<Int>(get: { slot.partRoute(index).map(MixerTopology.node) ?? -1 }, set: { node in
                            let destination: PartDestination? = node < 0 ? nil : node < MixerTopology.strips
                                ? StripID(rawValue: node).map { .strip($0) } : BusID(rawValue: node - MixerTopology.strips).map { .bus($0) }
                            appState.setInsertPartRoute(target: target, id: slot.id, part: index, destination: destination)
                        }), options: options, width: 180, compact: true)
                    }
                }
            }
            SettingsNote(L10n.text("送りはフェーダー前です。プラグイン側でミュートしても送り先には届きます。入力ストリップへ送ると、そのストリップの入力に加わり、EQ・インサート・ルーティングを通ります。"))
        }
    }
}

/// Per-application trims of one virtual input.
struct AppTrimView: View {
    @ObservedObject var appState: AppState
    let strip: StripID
    private var items: [AppVolumeItem] { appState.appVolumes[strip] ?? [] }
    var body: some View {
        DialogFrame(title: L10n.text("アプリ別音量"), subtitle: strip.shortName, width: 600, height: 380) {
            VStack(alignment: .leading, spacing: 12) {
                if appState.appTrimSupported[strip] != true {
                    SettingsNote(appState.appTrimErrors[strip] ?? L10n.text("アプリ別トリムを確認中です。")); Spacer()
                } else if items.isEmpty {
                    SettingsNote(L10n.text("このデバイスに出力中のアプリがありません。")); Spacer()
                } else {
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(items) { item in
                                let value = Binding(get: { Double(item.volume > 0 ? 20 * log10(item.volume) : -60) }, set: { appState.setAppTrim(strip: strip, pid: item.pid, gain: $0 <= -60 ? 0 : pow(10, Float($0) / 20)) })
                                HStack(spacing: 8) {
                                    Text(item.name).font(VMTheme.fontBody).lineLimit(1).frame(width: 160, alignment: .leading)
                                    VMSlider(value: value, range: -60...6, neutral: 0, origin: 0, step: 0.1, label: item.name, text: String(format: "%+.1f dB", value.wrappedValue))
                                    VMValueBox(value: value, range: -60...6, label: item.name, format: { $0 <= -60 ? L10n.text("Mute") : String(format: "%+.1f dB", $0) }, width: 76)
                                }
                            }
                        }
                    }
                }
                SettingsNote(L10n.text("混合前のアプリ音声に適用 • −60 dBでミュート • 一覧は1秒ごとに更新\nブラウザ等の複数タブはCore Audioに接続しているプロセス単位で表示されます。"))
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
    }
}
