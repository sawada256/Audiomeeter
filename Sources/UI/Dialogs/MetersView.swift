import SwiftUI

/// Chooses where all meters of the app measure.
struct MeterPointPicker: View {
    @ObservedObject var appState: AppState
    var width: CGFloat = 150
    var body: some View {
        VMPicker(L10n.text("測定位置"), selection: Binding(get: { appState.meterPoint }, set: appState.setMeterPoint),
                 options: MeterPoint.ordered(appState.busProcessingOrder).map { ($0, $0.title) }, width: width)
    }
    static var note: String { L10n.text("すべてのチャンネルのメーター、VU、メーター画面に共通です。並びは出力バスの処理順です。フェーダーより前では、フェーダーやMuteに関係なく振れます。入力チャンネルでは「EQ後」にPADとCOMP／GATEを含み、「LIMIT後」は「フェーダー後」と同じです。録音元のメーターは常に録音される音を示します。") }
}

/// All meters of one bus, measured at the common measuring point.
struct MetersView: View {
    @ObservedObject var appState: AppState
    let bus: BusID
    @ObservedObject private var preferences = MeterPreferences.shared
    @State private var feed = MeterFeed()
    @State private var paused = false
    @State private var showsSpectrumSettings = false
    @AppStorage("spectrumSize") private var size = 8192
    @AppStorage("spectrumWindow") private var window = "Hann"
    @AppStorage("spectrumAverage") private var average = 0.3
    @AppStorage("spectrumSlope") private var slope = 3.0103
    @AppStorage("spectrumSmoothing") private var smoothing = 1.0/6

    private var configuration: BusAnalysisConfiguration {
        BusAnalysisConfiguration(modules: .all, framesPerSecond: max(30, Int(appState.meterRefreshRate)), vu: preferences.vu(bus), levels: preferences.levels, stereo: preferences.stereo,
                                 spectrum: SpectrumModuleConfiguration(size: size, window: SpectrumWindow(rawValue: window) ?? .hann, averageSeconds: Float(average), slope: Float(slope), smoothing: Float(smoothing)))
    }

    var body: some View {
        DialogFrame(title: L10n.text("メーター"), subtitle: "\(bus.name) · \(appState.outputDevice(bus)?.name ?? L10n.text("未使用"))", width: 1000, height: 730, accessory: {
            field(L10n.text("測定位置")) { MeterPointPicker(appState: appState, width: 138) }.help(MeterPointPicker.note)
            VMSegmented(L10n.text("バス"), selection: Binding(get: { bus }, set: { DialogCenter.shared.replaceTop(with: .meters($0)) }), options: appState.visibleBuses.map { ($0, $0.name) }, height: 21, fontSize: 10.5)
                .frame(width: CGFloat(appState.visibleBuses.count) * 34)
        }) {
            GeometryReader { area in
                let gap: CGFloat = 10, width = area.size.width - 24, height = area.size.height - 24 - gap * 2 - 58 - (showsSpectrumSettings ? 46 : 0)
                VStack(spacing: gap) {
                    HStack(spacing: gap) {
                        vu.frame(width: (width - gap) * 0.60)
                        loudness
                    }.frame(height: height * 0.45)
                    HStack(spacing: gap) {
                        levels.frame(width: 206)
                        stereo.frame(width: (width - 206 - gap * 2) * 0.40)
                        spectrum
                    }.frame(height: height * 0.55)
                    Readout<MusicReadout>(feed: feed, skin: VMTheme.skin) { $0.reset = { [weak feed] in feed?.session?.resetMusic() }; $0.toolTip = L10n.text("テンポとキーは約5秒の音楽から推定します。チューナーは単音に反応します（A4 = 440 Hz）。クリックで測り直し") }
                        .frame(height: 58).clipShape(VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
                    if showsSpectrumSettings { SpectrumControls(model: feed.spectrum, showsRate: false).frame(height: 36) }
                }.padding(12)
            }
        }
        .onWindowVisibility { visible in
            if visible { feed.start(appState.busAnalyzer, bus: bus, configuration: configuration); if paused { feed.session?.setLoudnessPaused(true) } } else { feed.stop() }
        }
        // Loudness and maxima of two places must not be mixed.
        .onChange(of: appState.meterPoint) { feed.session?.resetLoudness(); feed.session?.resetPeaks() }
        .onChange(of: configuration) { _, next in feed.session?.update(next) }
    }

    private var vu: some View {
        MeterPanel(title: "VU") {
            field("0 VU") { VMPicker(L10n.text("0 VUの基準"), selection: $preferences.reference, options: [-24.0, -20, -18, -16, -14, -12, -10, -8].map { ($0, "\(Int($0)) dBFS") }, width: 84, compact: true) }
                .help(L10n.text("この音量の正弦波で針が0 VUを指します"))
            field("PAD") {
                VMValueBox(value: Binding(get: { preferences.pad(bus) }, set: { preferences.setPad($0, bus) }), range: -24...24, step: 0.5, label: "PAD", format: { $0 == 0 ? "0 dB" : String(format: "%+.1f dB", $0) }, width: 62)
                    .contextMenu { Button("0 dB") { preferences.setPad(0, bus) } }
            }.help(L10n.text("針の感度だけを変えます。音量は変わりません"))
            field(L10n.text("動き")) { VMPicker(L10n.text("針の動き"), selection: $preferences.ballistics, options: MeterPreferences.Ballistics.allCases.map { ($0, $0.title) }, width: 104, compact: true) }
        } content: {
            Readout<VUPairReadout>(feed: feed, skin: VMTheme.skin) { $0.label = "0 VU = \(Int(preferences.reference)) dBFS" }
        }
    }
    private var loudness: some View {
        MeterPanel(title: L10n.text("ラウドネス")) {
            field(L10n.text("目標")) {
                VMPicker(L10n.text("目標ラウドネス"), selection: $preferences.loudnessTarget, options: [(-14.0, L10n.text("−14 配信")), (-16.0, "−16 Podcast"), (-23.0, "−23 EBU R128"), (-24.0, L10n.text("−24 放送")), (-9.0, "−9 Club"), (-11.0, "−11")], width: 104, compact: true)
            }
            Button { paused.toggle(); feed.session?.setLoudnessPaused(paused) } label: { Image(systemName: paused ? "play.fill" : "pause.fill") }.buttonStyle(.vmCompact)
                .help(paused ? L10n.text("測定を再開") : L10n.text("測定を一時停止")).accessibilityLabel(paused ? L10n.text("測定を再開") : L10n.text("測定を一時停止"))
            Button(L10n.text("リセット")) { feed.session?.resetLoudness() }.buttonStyle(.vmCompact).help(L10n.text("統合ラウドネスを最初から測り直す"))
        } content: {
            Readout<LoudnessReadout>(feed: feed, skin: VMTheme.skin) { $0.target = Float(preferences.loudnessTarget) }
        }
    }
    private var levels: some View {
        MeterPanel(title: L10n.text("レベル")) {
            VMPicker(L10n.text("戻る速さ"), selection: $preferences.decay, options: [6.0, 12, 20, 40, 80].map { ($0, "\(Int($0)) dB/s") }, width: 70, compact: true).help(L10n.text("戻る速さ"))
            VMPicker(L10n.text("ピークホールド"), selection: $preferences.hold, options: [(0.5, "0.5 s"), (1.5, "1.5 s"), (3.0, "3 s"), (10.0, "10 s"), (0.0, "∞")], width: 54, compact: true).help(L10n.text("ピークホールド"))
        } content: {
            Readout<LevelReadout>(feed: feed, skin: VMTheme.skin) { $0.reset = { [weak feed] in feed?.session?.resetPeaks() }; $0.toolTip = L10n.text("明るい棒はRMS、淡い棒はピーク。クリックで最大値とクリップ数をリセット") }
        }
    }
    private var stereo: some View {
        MeterPanel(title: L10n.text("ステレオ")) {
            VMPicker(L10n.text("表示"), selection: $preferences.scopeMode, options: [(.polarLevel, L10n.text("広がり")), (.polarSample, L10n.text("広がり（点）")), (.midSide, L10n.text("ベクトルスコープ")), (.lissajous, L10n.text("リサージュ"))], width: 122, compact: true)
            Toggle("Auto", isOn: $preferences.scopeAutoGain).toggleStyle(.vm).font(VMTheme.fontLabel).fixedSize().help(L10n.text("小さい音でも見えるように表示を拡大する"))
        } content: {
            Readout<StereoReadout>(feed: feed, skin: VMTheme.skin) { $0.mode = preferences.scopeMode; $0.toolTip = L10n.text("位相相関の縦線は、明るい順に低域・中域・高域") }
        }
    }
    private var spectrum: some View {
        MeterPanel(title: L10n.text("スペクトラム")) {
            Button { showsSpectrumSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }.buttonStyle(.vmCompact).help(L10n.text("スペクトラムの表示設定")).accessibilityLabel(L10n.text("スペクトラムの表示設定"))
        } content: {
            ZStack {
                VMTheme.display
                SpectrumFrequencyGrid().padding(EdgeInsets(top: 8, leading: 8, bottom: 0, trailing: 34))
                SpectrumFrames(model: feed.spectrum).padding(EdgeInsets(top: 8, leading: 8, bottom: 18, trailing: 34))
                SpectrumAxis().frame(width: 34).padding(.top, 8).padding(.bottom, 18).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
    private func field<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 4) { Text(title).font(VMTheme.fontLabel).foregroundStyle(VMTheme.textSecondary).fixedSize(); content() }
    }
}

/// Titled meter with its few settings in the title row.
private struct MeterPanel<Controls: View, Content: View>: View {
    let title: String
    @ViewBuilder var controls: () -> Controls
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).font(VMTheme.font(11, .bold)).foregroundStyle(VMTheme.textPrimary).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                controls()
            }.padding(.leading, 8).padding(.trailing, 5).frame(height: 28).background(VMTheme.panelBackgroundDark)
            Rectangle().fill(VMTheme.panelBorder).frame(height: 1)
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }
}
