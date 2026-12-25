import SwiftUI
import AppKit
import ServiceManagement

enum SettingsPage: String, CaseIterable, Identifiable {
    case appearance, general, audio, channels, assignment, latency, plugins, keys, miniMixer, midi
    var id: String { rawValue }
    var title: String {
        switch self {
        case .appearance: return L10n.text("表示")
        case .general: return L10n.text("一般")
        case .audio: return L10n.text("オーディオ")
        case .channels: return L10n.text("チャンネル構成")
        case .assignment: return L10n.text("チャンネル割り当て")
        case .latency: return L10n.text("遅延補正")
        case .plugins: return L10n.text("プラグイン")
        case .keys: return L10n.text("キーとスクロール")
        case .miniMixer: return L10n.text("ミニミキサー")
        case .midi: return "MIDI"
        }
    }
    var symbol: String {
        switch self {
        case .appearance: return "paintpalette"
        case .general: return "gearshape"
        case .audio: return "waveform"
        case .channels: return "slider.vertical.3"
        case .assignment: return "point.3.connected.trianglepath.dotted"
        case .latency: return "clock.arrow.2.circlepath"
        case .plugins: return "puzzlepiece.extension"
        case .keys: return "keyboard"
        case .miniMixer: return "macwindow.on.rectangle"
        case .midi: return "pianokeys"
        }
    }
    static let groups: [(String, [SettingsPage])] = [("Audiomeeter", [.appearance, .general]), ("", [.audio, .channels, .assignment, .latency, .plugins]), ("", [.keys, .miniMixer, .midi])]
}

/// Settings: categories on the left, one scrolling page on the right.
struct SettingsView: View {
    @ObservedObject var appState: AppState
    // Outlives the view: changing the language or skin rebuilds everything on screen.
    @AppStorage("settingsPage") private var storedPage = SettingsPage.appearance.rawValue
    private var page: SettingsPage { SettingsPage(rawValue: storedPage) ?? .appearance }

    var body: some View {
        DialogFrame(title: L10n.text("設定"), subtitle: page.title, width: 860, height: 640) {
            HStack(spacing: 0) {
                sidebar
                Rectangle().fill(VMTheme.panelBorder).frame(width: 1)
                ScrollView {
                    content.padding(20).frame(maxWidth: .infinity, alignment: .leading)
                }.id(page)
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsPage.groups.indices, id: \.self) { group in
                if group > 0 { Rectangle().fill(VMTheme.panelBorder.opacity(0.7)).frame(height: 1).padding(.vertical, 6).padding(.horizontal, 4) }
                ForEach(SettingsPage.groups[group].1) { item in
                    let selected = item == page
                    Button { storedPage = item.rawValue } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.symbol).font(.system(size: 12)).frame(width: 18)
                            Text(item.title).font(VMTheme.font(12, selected ? .bold : .medium))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(selected ? VMTheme.onText : VMTheme.textPrimary)
                        .padding(.horizontal, 8).frame(height: 28)
                        .background(selected ? VMTheme.on : .clear, in: VMTheme.shape).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Spacer(minLength: 0)
        }.padding(10).frame(width: 178).background(VMTheme.panelBackgroundDark)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .appearance: AppearancePage(appState: appState)
        case .general: GeneralPage(appState: appState)
        case .audio: AudioPage(appState: appState)
        case .channels: ChannelsPage(appState: appState)
        case .assignment: AssignmentPage(appState: appState)
        case .latency: LatencyPage(appState: appState)
        case .plugins: PluginsPage(appState: appState)
        case .keys: KeysPage(state: appState)
        case .miniMixer: MiniMixerPage(state: appState)
        case .midi: MIDISettingsView(state: appState, monitor: appState.midiMonitor)
        }
    }
}

/// Vertical stack used by every page, so section gaps are the same.
struct SettingsPageBody<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { VStack(alignment: .leading, spacing: 22) { content() } }
}

// MARK: - Appearance

private struct AppearancePage: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var theme = ThemeStore.shared
    @AppStorage("showRecorderDeck") private var showRecorder = true
    @AppStorage("vuStrip") private var showsVU = true
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("きせかえ")) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(AppSkin.allCases) { skin in card(skin) }
                }
            }
            SettingsSection(title: L10n.text("画面")) {
                SettingsToggle(L10n.text("レコーダーを表示"), note: L10n.text("隠すとフェーダーが長くなります。録音中は常に表示します。"), isOn: $showRecorder)
            }
            SettingsSection(title: L10n.text("メーター"), note: L10n.text("VUメーターをクリックすると、ラウドネス・位相・ステレオ像などをまとめて見られます。0 VUの基準やPADもそこで設定します。")) {
                SettingsToggle(L10n.text("出力バスにVUメーターを表示"), note: L10n.text("LIMITとフェーダーの間に表示します。隠している間は計算もしません。"), isOn: $showsVU)
                SettingsRow(title: L10n.text("測定位置"), note: MeterPointPicker.note) { MeterPointPicker(appState: appState, width: 170) }
                SettingsRow(title: L10n.text("メーター更新頻度"), note: L10n.text("低くするとCPU負荷が下がります。")) {
                    VMSegmented(L10n.text("メーター更新頻度"), selection: Binding(get: { Int(appState.meterRefreshRate) }, set: { appState.setMeterRefreshRate(Double($0)) }),
                                options: [15, 30, 60].map { ($0, "\($0) fps") }).frame(width: 210)
                }
            }
        }
    }
    private func card(_ skin: AppSkin) -> some View {
        let selected = theme.skin == skin
        return Button { theme.select(skin) } label: {
            VStack(alignment: .leading, spacing: 6) {
                SkinPreview(palette: .make(skin)).frame(height: 118)
                    .overlay(Rectangle().strokeBorder(selected ? VMTheme.textAccent : VMTheme.panelBorder, lineWidth: selected ? 3 : 1))
                HStack(spacing: 5) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.system(size: 11))
                    Text(skin.title).font(VMTheme.font(12, .bold))
                }.foregroundStyle(VMTheme.textPrimary)
                Text(skin.summary).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .topLeading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Miniature of two strips drawn with the skin's real palette.
private struct SkinPreview: View {
    let palette: SkinPalette
    var body: some View {
        Canvas { context, size in
            let p = palette
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ colour: Color, _ corner: CGFloat = 0) { context.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: corner), with: .color(colour)) }
            box(0, 0, size.width, size.height, p.background)
            let width = (size.width - 16) / 3
            for index in 0..<3 {
                let x = 4 + CGFloat(index) * (width + 4), right = x + width
                box(x, 4, width, size.height - 8, p.stripTop)
                box(x + 4, 8, width - 8, 7, p.tape ? SkinPalette.hex(0xdcd8c8) : p.hardwareHeader)
                for key in 0..<3 {
                    let w = (width - 12) / 3, on = key <= index
                    box(x + 4 + CGFloat(key) * (w + 2), 20, w, 7, on ? (p.button == .lit ? (key < 2 ? p.busA : p.busB).opacity(0.45) : (key < 2 ? p.busA : p.busB)) : p.off, p.corner)
                }
                box(x + 4, 30, width - 8, 7, index == 1 ? p.mute.opacity(p.button == .lit ? 0.5 : 1) : p.off, p.corner)
                let top: CGFloat = 44, bottom = size.height - 10, slot = x + width * 0.38
                box(slot - 1.5, top, 3, bottom - top, p.track)
                let level: CGFloat = [0.35, 0.5, 0.22][index], y = top + (bottom - top) * level
                switch p.fader {
                case .neon: box(slot - 8, y - 5, 16, 10, p.capBottom, 2); box(slot - 6, y - 0.75, 12, 1.5, p.capLine)
                case .cap: box(slot - 7, y - 7, 14, 14, p.capTop, 1); box(slot - 7, y - 0.75, 14, 1.5, p.capLine)
                case .flat: box(slot - 8, y - 4, 16, 8, p.capTop); box(slot - 6, y - 0.75, 12, 1.5, p.capLine)
                }
                let meter = top + (bottom - top) * [0.3, 0.62, 0.18][index]
                box(right - 13, top, 8, bottom - top, p.meterTrack)
                box(right - 12, max(meter, top + 16), 6, bottom - max(meter, top + 16), p.meterLow)
                if meter < top + 16 { box(right - 12, meter, 6, top + 16 - meter, p.meterMid) }
                if p.meter == .segments { for line in stride(from: top, to: bottom, by: 3) { box(right - 12, line, 6, 0.8, p.meterTrack) } }
            }
        }.accessibilityHidden(true)
    }
}

// MARK: - General

private struct GeneralPage: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var localization = LocalizationStore.shared
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: "言語 / Language") {
                VMSegmented("Language", selection: Binding(get: { localization.language }, set: localization.select), options: [("ja", "日本語"), ("en", "English")]).frame(width: 240)
            }
            SettingsSection(title: L10n.text("起動と復旧")) {
                SettingsToggle(L10n.text("Macログイン時に自動起動"), isOn: Binding(get: { appState.launchAtLogin || appState.loginApprovalRequired }, set: appState.setLaunchAtLogin))
                if appState.loginApprovalRequired {
                    Button(L10n.text("システム設定でログイン項目を許可")) { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.vm)
                }
                SettingsToggle(L10n.text("デバイス切断・音声停止時に自動復旧"), isOn: Binding(get: { appState.automaticDeviceRestart }, set: appState.setAutomaticDeviceRestart))
            }
            SettingsSection(title: L10n.text("ツール")) {
                HStack {
                    Button(L10n.text("診断…")) { AuxiliaryWindows.show(.diagnostics) }.buttonStyle(.vm)
                    Button(L10n.text("ルーティングマトリクス…")) { AuxiliaryWindows.show(.routing) }.buttonStyle(.vm)
                    Button(L10n.text("マクロボタンとシーン…")) { AuxiliaryWindows.show(.macros) }.buttonStyle(.vm)
                }
            }
        }
    }
}

// MARK: - Audio

private struct AudioPage: View {
    @ObservedObject var appState: AppState
    @State private var rate: Double = 48000
    @State private var buffer: UInt32 = 256
    private var changed: Bool { rate != appState.engineSampleRate || !appState.lowLatencyEnabled && buffer != appState.engineBufferSize }
    var body: some View {
        SettingsPageBody {
            LowLatencySection(appState: appState)
            SettingsSection(title: L10n.text("マスタークロック（A1）"), note: L10n.text("設定はA1のデバイスへ適用されます。対応値はデバイスにより異なり、適用中は音声が一時停止します。低遅延モード中は、上で選んだバッファを使います。")) {
                SettingsRow(title: L10n.text("デバイス")) { Text(L10n.text(appState.masterA1DeviceName)).font(VMTheme.fontBody).lineLimit(1) }
                SettingsRow(title: L10n.text("サンプルレート")) {
                    VMPicker(L10n.text("サンプルレート"), selection: $rate, options: [44100.0, 48000, 88200, 96000, 176400, 192000].map { ($0, "\(Int($0)) Hz") }, width: 170, placeholder: "\(Int(rate)) Hz")
                }
                SettingsRow(title: L10n.text("バッファサイズ")) {
                    VMPicker(L10n.text("バッファサイズ"), selection: $buffer, options: [UInt32(16), 32, 64, 128, 256, 512, 1024, 2048, 4096].map { ($0, "\($0) samples") }, width: 170, placeholder: "\(buffer) samples").disabled(appState.lowLatencyEnabled)
                }
                HStack(spacing: 10) {
                    Text(L10n.text("1ブロック: {0} ms", [String(format: "%.2f", Double(buffer) / max(1, rate) * 1000)])).font(VMTheme.font(11, .medium, digits: true)).foregroundStyle(VMTheme.textSecondary)
                    Spacer()
                    Button(L10n.text("適用")) { appState.applyAudioSettings(rate: rate, frames: appState.lowLatencyEnabled ? appState.preferredBuffer : buffer, meters: appState.meterRefreshRate) }.buttonStyle(.vmPrimary)
                        .disabled(!changed || appState.recorderPlayer.isRecording || appState.isStartingAudio)
                }
            }
            SettingsSection(title: L10n.text("デバイスの再接続")) {
                HStack {
                    Button(L10n.text("デバイスを再検索")) { appState.rescanDevices() }.buttonStyle(.vm)
                    Button(L10n.text("エンジンを再起動")) { appState.restartAudioEngine() }.buttonStyle(.vm)
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: appState.engineSampleRate) { load() }
        .onChange(of: appState.engineBufferSize) { load() }
    }
    private func load() { rate = appState.engineSampleRate; buffer = appState.engineBufferSize }
}

// MARK: - Channels

private struct ChannelsPage: View {
    @ObservedObject var appState: AppState
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("ミキサーの規模"), note: L10n.text("減らしたチャンネルはデバイスを解放します。割り当ては保存され、増やすと元に戻ります。")) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Self.sizes.indices, id: \.self) { index in size(Self.sizes[index]) }
                }
                Rectangle().fill(VMTheme.panelBorder).frame(height: 1)
                SettingsRow(title: L10n.text("ハードウェア入力")) {
                    VMSegmented(L10n.text("ハードウェア入力"), selection: Binding(get: { appState.hardwareInputCount }, set: { appState.applyLayout(ChannelLayout(hardwareInputs: $0, physicalBuses: appState.physicalBusCount, virtualChannels: appState.virtualChannelCount)) }), options: (3...5).map { ($0, "\($0)") }).frame(width: 180)
                }
                SettingsRow(title: L10n.text("物理出力バス")) {
                    VMSegmented(L10n.text("物理出力バス"), selection: Binding(get: { appState.physicalBusCount }, set: { appState.applyLayout(ChannelLayout(hardwareInputs: appState.hardwareInputCount, physicalBuses: $0, virtualChannels: appState.virtualChannelCount)) }), options: (3...5).map { ($0, "A1–A\($0)") }).frame(width: 220)
                }
                SettingsRow(title: L10n.text("仮想入出力"), note: L10n.text("3組にすると、仮想入力AUX2と仮想出力B3が増えます。")) {
                    VMSegmented(L10n.text("仮想入出力"), selection: Binding(get: { appState.virtualChannelCount }, set: { appState.setVirtualChannels($0) }), options: (2...3).map { ($0, L10n.text("{0}組", [String($0)])) }).frame(width: 180)
                }
            }.disabled(appState.isStartingAudio || appState.recorderPlayer.isRecording)
            if appState.virtualChannelCount > 2 { expansionDevices }
            SettingsSection(title: L10n.text("信号順序"), note: L10n.text("INSERTの後とLIMITの前は同じ位置です。EQはINSERT群の途中には入りません。変更時は音声が一時停止します。")) {
                SignalOrderEditor(appState: appState)
            }
        }
    }
}

private extension ChannelsPage {
    struct Size { let title, detail: String; let layout: ChannelLayout }
    static var sizes: [Size] {
        [Size(title: L10n.text("標準"), detail: L10n.text("入力5・出力5"), layout: ChannelLayout()),
         Size(title: L10n.text("ラージ"), detail: L10n.text("入力7・出力7"), layout: ChannelLayout(hardwareInputs: 5, physicalBuses: 5)),
         Size(title: L10n.text("拡張"), detail: L10n.text("入力8・出力8（AUX2 / B3を追加）"), layout: ChannelLayout(hardwareInputs: 5, physicalBuses: 5, virtualChannels: 3))]
    }
    func size(_ size: Size) -> some View {
        let selected = appState.layout == size.layout
        return Button { appState.applyLayout(size.layout) } label: {
            VStack(alignment: .leading, spacing: 6) {
                LayoutPicture(layout: size.layout).frame(height: 54)
                HStack(spacing: 5) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.system(size: 11))
                    Text(size.title).font(VMTheme.font(12, .bold))
                }.foregroundStyle(VMTheme.textPrimary)
                Text(size.detail).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary).multilineTextAlignment(.leading).lineLimit(2, reservesSpace: true)
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .topLeading).background(VMTheme.panelBackground, in: VMTheme.shape)
            .overlay(VMTheme.shape.strokeBorder(selected ? VMTheme.textAccent : VMTheme.panelBorder, lineWidth: selected ? 2 : 1)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    var expansionDevices: some View {
        SettingsSection(title: L10n.text("追加の仮想デバイス"), note: L10n.text("このモードの間だけmacOSに現れます。ほかの仮想デバイスと同じように、アプリの出力先やマイクとして選べます。")) {
            ForEach(VirtualDevicePublisher.Device.allCases, id: \.self) { device in
                let state = appState.expansionStates[device] ?? .missingDriver
                HStack(spacing: 8) {
                    Circle().fill(state == .ready ? VMTheme.ledAActive : state == .starting ? VMTheme.ledSoloActive : VMTheme.ledInactive).overlay(Circle().strokeBorder(VMTheme.panelBorder, lineWidth: 1)).frame(width: 9, height: 9)
                    Text(device.name).font(VMTheme.fontBody)
                    Spacer()
                    Text(state == .ready ? L10n.text("使用できます") : state == .starting ? L10n.text("準備中…") : state == .off ? L10n.text("停止中") : L10n.text("ドライバ未インストール")).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
                }
            }
            if appState.expansionStates.values.contains(.missingDriver) || appState.expansionStates.isEmpty {
                SettingsNote(L10n.text("最新のAudiomeeterドライバインストーラーを一度実行すると使えます（管理者の許可が必要です）。以後は切り替えに許可も再起動も要りません。未インストールでも、AUX2とB3のチャンネルにはほかのデバイスを自由に割り当てられます。"))
                Button(L10n.text("もう一度確認")) { appState.rescanDevices(); appState.publishExpansionDevices() }.buttonStyle(.vm)
            }
        }.onAppear { appState.refreshExpansionState() }
    }
}

/// Faders of a mixer size: hardware, virtual | A, B.
private struct LayoutPicture: View {
    let layout: ChannelLayout
    var body: some View {
        Canvas { context, size in
            let p = VMTheme.p, inputs = layout.strips.sorted { $0.isHardware && !$1.isHardware }, count = CGFloat(ChannelLayout.hardwareRange.upperBound + ChannelLayout.virtualRange.upperBound)
            let slot = (size.width - 14) / (count * 2)
            func fader(_ index: Int, _ offset: CGFloat, _ colour: Color) {
                let x = 2 + offset + slot * CGFloat(index)
                context.fill(Path(roundedRect: CGRect(x: x + 1, y: 2, width: slot - 2, height: size.height - 4), cornerRadius: p.corner), with: .color(p.raised))
                context.fill(Path(CGRect(x: x + 1, y: 2, width: slot - 2, height: 4)), with: .color(colour))
                context.fill(Path(CGRect(x: x + slot / 2 - 0.75, y: 12, width: 1.5, height: size.height - 20)), with: .color(p.track))
                context.fill(Path(roundedRect: CGRect(x: x + 3, y: size.height * 0.42, width: slot - 6, height: 5), cornerRadius: 1), with: .color(p.capTop))
            }
            for (index, strip) in inputs.enumerated() { fader(index, 0, strip.isHardware ? p.textDim : p.virtualText == p.text ? p.busB : p.virtualText) }
            for (index, bus) in layout.buses.enumerated() { fader(index, slot * count + 10, VMTheme.bus(bus)) }
        }.accessibilityHidden(true)
    }
}

private struct AssignmentPage: View {
    @ObservedObject var appState: AppState
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("入力チャンネル")) {
                ForEach(appState.visibleStrips) { strip in
                    let device = appState.inputDevices.first { $0.uid == appState.strips[strip]?.deviceUID }, settings = appState.strips[strip]
                    row(strip.shortName, device?.name, device?.inChannels ?? 0, left: settings?.leftChannel ?? settings?.channelOffset ?? 0,
                        right: settings?.rightChannel ?? min((settings?.channelOffset ?? 0) + 1, max(0, (device?.inChannels ?? 1) - 1))) { appState.setStripChannel(strip: strip, left: $0, channel: $1) }
                }
            }
            SettingsSection(title: L10n.text("出力チャンネル"), note: L10n.text("左右の物理チャンネルを個別に選択できます。変更はすぐ反映されます。同じ出力チャンネルに左右を割り当てるとモノラルに合成します。")) {
                ForEach(appState.visibleBuses) { bus in
                    let device = appState.outputDevices.first { $0.uid == appState.buses[bus]?.deviceUID }, settings = appState.buses[bus]
                    row(bus.name, device?.name, device?.outChannels ?? 0, left: settings?.leftChannel ?? settings?.channelOffset ?? 0,
                        right: settings?.rightChannel ?? min((settings?.channelOffset ?? 0) + 1, max(0, (device?.outChannels ?? 1) - 1))) { appState.setBusChannel(bus: bus, left: $0, channel: $1) }
                }
            }
        }
    }
    private func row(_ name: String, _ device: String?, _ count: Int, left: Int, right: Int, set: @escaping (Bool, Int) -> Void) -> some View {
        let options = (0..<max(1, count)).map { ($0, "CH \($0 + 1)") }
        return HStack(spacing: 10) {
            Text(name).font(VMTheme.font(12, .bold)).frame(width: 44, alignment: .leading)
            Text(device.map { "\($0) · \(count) ch" } ?? L10n.text("デバイス未選択")).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(L10n.text("左 L")).font(VMTheme.fontNote)
            VMPicker(L10n.text("左 L"), selection: Binding(get: { left }, set: { set(true, $0) }), options: options, width: 84)
            Text(L10n.text("右 R")).font(VMTheme.fontNote)
            VMPicker(L10n.text("右 R"), selection: Binding(get: { right }, set: { set(false, $0) }), options: options, width: 84)
        }.disabled(count == 0 || appState.isStartingAudio)
    }
}

// MARK: - Latency

private struct LatencyPage: View {
    @ObservedObject var appState: AppState
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("自動補正")) {
                SettingsToggle(L10n.text("同じバスに混ぜる入力のプラグイン遅延を自動補正"), isOn: Binding(get: { appState.latencyCompensationEnabled }, set: appState.setLatencyCompensation))
                SettingsToggle(L10n.text("出力バス同士のプラグイン遅延を揃える"), note: L10n.text("ON: 全出力バスを最も遅い経路に揃えます。OFF: 無関係なバスのプラグインによる追加ディレイを止めます。同じバスに混ぜる入力の補正とサイドチェイン同期は、それぞれの設定に従います。低遅延モード中は常にOFFとして動きます。"),
                               isOn: Binding(get: { appState.outputBusAlignmentEnabled }, set: appState.setOutputBusAlignment))
                SettingsToggle(L10n.text("サイドチェインと本線の時刻を揃える"), note: L10n.text("ON: 遅い経路に合わせて本線またはサイドチェインにディレイを追加。OFF: 本線には同期用ディレイを追加しません。循環接続は1ブロック前の信号を使い、同期の対象外になります。"),
                               isOn: Binding(get: { appState.sidechainAlignmentEnabled }, set: appState.setSidechainAlignment))
            }
            SettingsSection(title: L10n.text("バスごとの追加ディレイ"), note: L10n.text("補正にはプラグイン＋プロセス通信の遅延が含まれます。機器固有の遅延は、各バスに追加ディレイを設定して調整してください。")) {
                ForEach(appState.visibleBuses) { bus in
                    let value = Binding(get: { appState.buses[bus]?.delayMilliseconds ?? 0 }, set: { appState.setBusDelay(bus: bus, milliseconds: $0) })
                    HStack(spacing: 10) {
                        Text(bus.name).font(VMTheme.font(12, .bold)).frame(width: 30, alignment: .leading)
                        VMSlider(value: value, range: 0...500, neutral: 0, step: 0.1, label: "\(bus.name) delay", text: String(format: "%.1f ms", value.wrappedValue))
                        VMValueBox(value: value, range: 0...500, label: "\(bus.name) delay", format: { String(format: "%.1f ms", $0) }, width: 80)
                    }
                }
            }
        }
    }
}

// MARK: - Plugins

private struct PluginsPage: View {
    @ObservedObject var appState: AppState
    private let modes: [(value: InsertBypassMode, title: String)] = [(.latency, L10n.text("簡易（遅延を維持）")), (.full, L10n.text("完全（経路から外す）"))]
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("バイパス")) {
                SettingsRow(title: L10n.text("インサートのバイパス（クリック時）"), note: L10n.text("⌥クリックでもう一方のバイパスになります。簡易はプラグイン自身のバイパスを使い（無い場合は遅延を合わせた原音）、PDCは変わりません。完全はプラグインを経路から外し、遅延補正も減ります。")) {
                    VMPicker(L10n.text("インサートのバイパス（クリック時）"), selection: Binding(get: { appState.defaultBypassMode }, set: appState.setDefaultBypassMode), options: modes, width: 190)
                }
                SettingsRow(title: L10n.text("INSERT見出しでチェーン全体をOFFにしたとき"), note: L10n.text("どちらもプラグインは読み込んだまま待機し、ONに戻すとすぐ再開します。完全はプラグインの処理が止まり、そのチェーンの遅延が補正から外れます。簡易は各プラグインが自身のバイパスで動き続け、遅延は変わりません。個々のバイパス設定は保持されます。")) {
                    VMPicker(L10n.text("INSERT見出しでチェーン全体をOFFにしたとき"), selection: Binding(get: { appState.chainBypassMode }, set: appState.setChainBypassMode), options: modes, width: 190)
                }
            }
            SettingsSection(title: L10n.text("省電力")) {
                SettingsToggle(L10n.text("無音のプラグインを休ませる"), note: L10n.text("入力も出力も10秒以上無音なら、処理を1秒に1回程度に減らします。音・MIDI・パラメータの変更が届くか編集画面を開くと、すぐ元に戻ります。残響の長さや遅延補正は変わりません。低遅延モードの「同じブロックで処理」では休ませません。"),
                               isOn: Binding(get: { appState.pluginsRestInSilence }, set: appState.setPluginsRestInSilence))
            }
            SettingsSection(title: L10n.text("安定性")) {
                SettingsToggle(L10n.text("停止・遅延したプラグインを自動で再起動（続けて3回まで）"), isOn: Binding(get: { appState.automaticPluginRestart }, set: appState.setAutomaticPluginRestart))
            }
        }
    }
}
