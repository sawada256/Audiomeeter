import SwiftUI
import AppKit

/// Main mixing console: top bar, recorder deck, input strips and master section.
public struct MainView: View {
    @ObservedObject private var localization = LocalizationStore.shared
    @ObservedObject private var theme = ThemeStore.shared
    @StateObject private var appState = AppState.shared
    @AppStorage("showRecorderDeck") private var showRecorder = true
    @AppStorage("vuStrip") private var showsVU = true
    @ObservedObject private var dialogs = DialogCenter.shared

    public init() {}

    public var body: some View {
        ZStack {
            VStack(spacing: 0) {
                TopBar(appState: appState)
                if showRecorder || appState.recorderPlayer.isRecording {
                    TapeRecorderView(appState: appState).disabled(appState.isStartingAudio)
                }
                console
                statusBar
            }.accessibilityHidden(!dialogs.stack.isEmpty)
            DialogOverlay(appState: appState)
        }
        // Text, colours and AppKit-drawn controls are all rebuilt; open dialogs live in
        // DialogCenter and stay open.
        .id("\(localization.language)-\(theme.skin.rawValue)")
        // Everything of a strip with recorder, VU and channel row fits above this height.
        .frame(minWidth: 1040, minHeight: 690)
        .background(VMTheme.consoleBg)
        .preferredColorScheme(VMTheme.colorScheme)
    }

    private var console: some View {
        GeometryReader { area in
            let strips = appState.visibleStrips, buses = appState.visibleBuses
            // Scroll bars that are always shown take their height from the strips.
            let scrolls = NSScroller.preferredScrollerStyle == .legacy && area.size.width < MixerLayout.minimumWidth(strips: strips.count, buses: buses.count, compact: true)
            let room = CGSize(width: area.size.width, height: area.size.height - (scrolls ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0))
            let layout = MixerLayout.fit(room, strips: strips.count, buses: buses.count,
                                         // One bus with selectable channels gives every bus the row, so they stay level.
                                         channelRow: buses.contains { (appState.outputDevice($0)?.outChannels ?? 0) > 2 }, vuRow: showsVU)
            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                HStack(alignment: .top, spacing: MixerLayout.spacing) {
                    ForEach(strips.filter(\.isHardware) + strips.filter(\.isVirtual)) { strip in ChannelStripView(stripID: strip, appState: appState) }
                    MasterSectionView(appState: appState)
                }
                .padding(6).frame(minWidth: area.size.width, minHeight: room.height, alignment: .top)
            }
            .environment(\.mixerLayout, layout)
        }
        .disabled(appState.isStartingAudio)
    }

    private var statusBar: some View {
        HStack {
            Text(L10n.text("ARM64 • A1がマスタークロック • クロックずれを自動補正"))
            Spacer()
            Text("Audiomeeter for Mac")
        }
        .font(VMTheme.fontSmall).foregroundStyle(VMTheme.textSecondary)
        .padding(.horizontal, 12).frame(height: 20)
        .background(VMTheme.panelBackgroundDark)
    }
}

private struct TopBar: View {
    @ObservedObject var appState: AppState
    @AppStorage("showRecorderDeck") private var showRecorder = true
    private var statusColour: Color { appState.isEngineRunning ? (VMTheme.p.isLight ? VMTheme.textPrimary : VMTheme.ledAActive) : VMTheme.danger }

    var body: some View {
        HStack(spacing: 10) {
            Text("AUDIOMEETER").font(VMTheme.skin == .console ? .system(size: 16, weight: .black, design: .monospaced) : VMTheme.font(17, .black))
                .foregroundStyle(VMTheme.textPrimary).fixedSize()
            Spacer(minLength: 8)
            if appState.midiLearnMappingID != nil { learnBadge }
            SystemOutputControl(appState: appState)
            badge {
                HStack(spacing: 5) {
                    Circle().fill(appState.isEngineRunning ? VMTheme.ledAActive : VMTheme.ledMuteActive).frame(width: 8, height: 8)
                    Text(appState.isStartingAudio ? L10n.text("ENGINE STARTING") : appState.isEngineRunning ? L10n.text("ENGINE LIVE") : L10n.text("ENGINE STOPPED")).foregroundStyle(statusColour)
                }
            }
            Button { DialogCenter.shared.show(.settings) } label: {
                badge {
                    Text(String(format: "%.1f kHz  %d smp  %.1f ms", appState.engineSampleRate / 1000, appState.engineBufferSize, Double(appState.engineBufferSize) / max(1, appState.engineSampleRate) * 1000))
                        .foregroundStyle(VMTheme.textPrimary)
                }
            }.buttonStyle(.plain).help(L10n.text("サンプルレートとバッファ。クリックで設定を開きます"))
            lowLatencySwitch
            menu
        }
        .padding(.horizontal, 12).frame(height: 40)
        .background(VMTheme.panelBackgroundDark)
        .overlay(Rectangle().frame(height: 1).foregroundStyle(VMTheme.panelBorder), alignment: .bottom)
    }

    private var lowLatencySwitch: some View {
        let on = appState.lowLatencyEnabled
        return Button { appState.setLowLatency(!on) } label: {
            HStack(spacing: 4) { Image(systemName: "bolt.fill").font(.system(size: 9)); Text(L10n.text("低遅延")) }
                .font(VMTheme.fontDigit).lineLimit(1).fixedSize().padding(.horizontal, 7).frame(height: 22)
                .foregroundStyle(on ? VMTheme.onText : VMTheme.textSecondary)
                .background(on ? VMTheme.on : VMTheme.grooveDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
        }
        .buttonStyle(.plain).disabled(appState.isStartingAudio || appState.recorderPlayer.isRecording)
        .accessibilityLabel(L10n.text("低遅延モード")).accessibilityAddTraits(on ? .isSelected : [])
        .help(L10n.text("低遅延モード。切り替え時に音が一瞬途切れます。バッファは設定の「オーディオ」で選べます"))
    }

    private func badge<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().font(VMTheme.fontDigit).lineLimit(1).fixedSize().padding(.horizontal, 7).frame(height: 22)
            .background(VMTheme.grooveDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }

    private var learnBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "pianokeys")
            Text(L10n.text("MIDI LEARN: 割り当てる操作子を動かしてください"))
            Button(L10n.text("中止")) { appState.cancelMIDILearn() }.buttonStyle(.plain).underline()
        }
        .font(VMTheme.fontSmallBold).foregroundStyle(VMTheme.onText).lineLimit(1)
        .padding(.horizontal, 8).frame(height: 22).background(VMTheme.ledSoloActive, in: VMTheme.shape)
    }

    private var menu: some View {
        VMMenu {
            Button(L10n.text("設定…")) { DialogCenter.shared.show(.settings) }
            Button(L10n.text("マクロボタンとシーン…")) { AuxiliaryWindows.show(.macros) }
            Button(L10n.text("ルーティングマトリクス…")) { AuxiliaryWindows.show(.routing) }
            Button(L10n.text("診断…")) { AuxiliaryWindows.show(.diagnostics) }
            Divider()
            Picker(L10n.text("きせかえ"), selection: Binding(get: { ThemeStore.shared.skin }, set: { ThemeStore.shared.select($0) })) {
                ForEach(AppSkin.allCases) { Text($0.title).tag($0) }
            }
            Toggle(L10n.text("レコーダーを表示"), isOn: $showRecorder)
            Divider()
            Button(L10n.text("エンジンを再起動")) { appState.restartAudioEngine() }
            Button(L10n.text("デバイスを再検索")) { appState.rescanDevices() }
            Divider()
            Button(L10n.text("使い方ガイド…")) { DialogCenter.shared.show(.guide) }
        } label: { VMMenuLabel(text: L10n.text("メニュー"), systemImage: "slider.horizontal.3", font: VMTheme.font(11, .semibold)) }
        .frame(width: 96).disabled(appState.isStartingAudio)
    }
}

/// Setup guide.
struct InfoSheetView: View {
    private func chapter(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(VMTheme.font(12.5, .bold)).foregroundStyle(VMTheme.textPrimary)
            Text(text).font(VMTheme.font(12, .regular)).foregroundStyle(VMTheme.textPrimary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }
    var body: some View {
        DialogFrame(title: L10n.text("Audiomeeter for Mac - セットアップと使用法"), width: 640, height: 520) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    chapter(L10n.text("1. 基本構成とルーティング"), L10n.text("• 入力ストリップの「A1」などを押すと、指定した物理出力（スピーカー/ヘッドホン）から音が出ます。\n• 「B1」などを押すと、仮想出力（OBSやDiscordへ送る音声）へルーティングされます。\n• チャンネル数は「設定」→「チャンネル構成」で、入力8・出力8まで増やせます。"))
                    chapter(L10n.text("2. 仮想入力（VAIO / AUX）のMac側設定"), L10n.text("• システム音声（YouTubeやiTunes等）: Macの「システム設定」→「サウンド」→「出力」で「Audiomeeter」を選択し、ソフト上の「AUDIOMEETER VAIO」の入力にAudiomeeterを割り当てます。\n• 通話音声（DiscordやZoom）: 通話アプリの出力先を「Audiomeeter AUX」に設定し、ソフト上の「AUDIOMEETER AUX」で受信します。"))
                    chapter(L10n.text("3. 仮想出力（B1 / B2）でDiscordやOBSに声を届ける"), L10n.text("• Master Sectionの「B1」の出力先を「Audiomeeter B1」に設定します。\n• DiscordやOBS側のマイク（入力）デバイスで同じ「Audiomeeter B1」を選択することで、マイク音声＋PC音声を自在にミックスした音を配信や通話に流せます。"))
                    chapter(L10n.text("4. 高度な最適化（クロックドリフト補正）"), L10n.text("• 独立したデバイス間のクロックずれを適応型補正で軽減します。安定性はデバイスやバッファ設定にも依存するため、実際の構成で確認してください。"))
                    chapter(L10n.text("5. DAWで使う"), L10n.text("Cubase: 更新済みのAudiomeeterを1つ選択すると、再生はVAIO、録音はB1になります。Audiomeeter AUXを選ぶと再生はAUX、録音はB2になります。DAWモニターはVAIO → A1、PC音声の録音はAUX → B1。VAIO → B1は録音ループになるためOFFにしてください。"))
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
