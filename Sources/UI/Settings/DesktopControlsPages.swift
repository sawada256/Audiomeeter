import SwiftUI
import AppKit

/// Bindings into the desktop-control preferences, shared by the two pages below.
@MainActor private struct DesktopBindings {
    let state: AppState
    var channels: [InsertTarget] { state.visibleStrips.map { .strip($0) } + state.visibleBuses.map { .bus($0) } }
    var channelOptions: [(value: Int, title: String)] { channels.map { ($0.id, $0.name) } }
    func edit(_ change: (inout DesktopControlsPreferences) -> Void) { var value = state.desktopControls; change(&value); state.setDesktopControls(value) }
    func binding<T>(_ key: WritableKeyPath<DesktopControlsPreferences, T>) -> Binding<T> { Binding(get: { state.desktopControls[keyPath: key] }, set: { value in edit { $0[keyPath: key] = value } }) }
    func optional(_ key: WritableKeyPath<DesktopControlsPreferences, Bool?>) -> Binding<Bool> { Binding(get: { state.desktopControls[keyPath: key] ?? true }, set: { value in edit { $0[keyPath: key] = value } }) }
    func channel(_ id: Int, _ key: WritableKeyPath<MiniMixerChannel, Bool>) -> Binding<Bool> {
        Binding(get: { (state.desktopControls.overlayChannels[id] ?? MiniMixerChannel())[keyPath: key] }, set: { value in
            edit { var channel = $0.overlayChannels[id] ?? MiniMixerChannel(); channel[keyPath: key] = value; $0.overlayChannels[id] = channel }
        })
    }
    func hotkey<T>(_ id: UUID, _ key: WritableKeyPath<MixerHotkeyBinding, T>, fallback: T) -> Binding<T> {
        Binding(get: { state.desktopControls.hotkeys.first { $0.id == id }?[keyPath: key] ?? fallback }, set: { value in
            edit { if let index = $0.hotkeys.firstIndex(where: { $0.id == id }) { $0.hotkeys[index][keyPath: key] = value } }
        })
    }
}

struct KeysPage: View {
    @ObservedObject var state: AppState
    private var b: DesktopBindings { DesktopBindings(state: state) }
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("フェーダーのスクロール"), note: L10n.text("メイン画面と常駐ミニミキサーに適用します。滑らかなスクロールを送るマウスはトラックパッド側の設定が適用される場合があります。")) {
                SettingsRow(title: L10n.text("1回のゲイン変動")) { VMValueBox(value: b.binding(\.gainStep), range: 0.1...12, label: L10n.text("1回のゲイン変動"), format: { String(format: "%.1f dB", $0) }) }
                SettingsToggle(L10n.text("トラックパッドのスクロール方向を反転"), isOn: b.optional(\.reverseTrackpadScroll))
                SettingsToggle(L10n.text("マウスホイールの方向を反転"), isOn: b.optional(\.reverseMouseScroll))
            }
            SettingsSection(title: L10n.text("ダブルクリック"), note: L10n.text("フェーダー、つまみ、スライダー、PAD、EQのグラフに効きます。長くすると、ゆっくりしたダブルクリックでも元の値に戻せます。")) {
                SettingsRow(title: L10n.text("2回のクリックの間隔")) {
                    VMPicker(L10n.text("2回のクリックの間隔"), selection: b.binding(\.doubleClickSeconds),
                             options: [(nil, L10n.text("Macの設定に従う（{0} 秒）", [String(format: "%.2f", NSEvent.doubleClickInterval)]))] + [0.2, 0.3, 0.4, 0.5, 0.7].map { (Optional($0), L10n.text("{0} 秒まで", [String(format: "%.1f", $0)])) }, width: 230)
                }
            }
            SettingsSection(title: L10n.text("Macの音量キー")) {
                SettingsToggle(L10n.text("Macの音量キーをフェーダー操作に置き換える"), note: L10n.text("F10のミュート／F11・F12の音量操作を選択した対象に割り当てます。fnで通常のFキーとして送られる場合は、下の個別キー設定を使ってください。"), isOn: b.binding(\.mediaKeysEnabled))
                SettingsRow(title: L10n.text("音量キーの対象")) { VMPicker(L10n.text("音量キーの対象"), selection: b.binding(\.mediaTarget), options: b.channelOptions, width: 150) }
                if state.desktopControls.mediaKeysEnabled {
                    SettingsNote(L10n.text("音量キーの置換には、このアプリのアクセシビリティ許可が必要です。許可後は自動で有効になります。"))
                    HStack {
                        Button(L10n.text("アクセシビリティ設定を開く")) { MixerHotkeys.openAccessibilitySettings() }.buttonStyle(.vm)
                        Button(L10n.text("ホットキーを再接続")) { DesktopControlsCoordinator.current?.hotkeys.resume() }.buttonStyle(.vm)
                    }
                }
                SettingsToggle(L10n.text("VAIO／AUXのOS音量を常に100%・ミュート解除に維持"), note: L10n.text("仮想デバイス側の音量を0にせず、音量調整はフェーダー／アプリ別トリムで行います。物理出力デバイスのOS音量は変更しません。"), isOn: b.binding(\.keepVirtualVolumeAtMaximum))
            }
            SettingsSection(title: L10n.text("ホットキー")) {
                ForEach(state.desktopControls.hotkeys) { row in
                    HStack(spacing: 8) {
                        VMPicker(L10n.text("対象"), selection: b.hotkey(row.id, \.target, fallback: 0), options: b.channelOptions, width: 110)
                        VMPicker(L10n.text("操作"), selection: b.hotkey(row.id, \.action, fallback: .increase), options: MixerHotkeyAction.allCases.map { ($0, $0.name) }, width: 130)
                        ShortcutRecorder(shortcut: b.hotkey(row.id, \.shortcut, fallback: nil)).frame(height: 23)
                        Button { b.edit { $0.hotkeys.removeAll { $0.id == row.id } } } label: { Image(systemName: "trash") }.buttonStyle(.vmDestructive).accessibilityLabel(L10n.text("削除"))
                    }
                }
                HStack {
                    Button(L10n.text("＋ 個別のホットキーを追加")) { b.edit { $0.hotkeys.append(MixerHotkeyBinding()) } }.buttonStyle(.vm).disabled(state.desktopControls.hotkeys.count >= 30)
                    if !state.desktopControlsStatus.isEmpty { SettingsNote(state.desktopControlsStatus) }
                }
            }
        }
    }
}

struct MiniMixerPage: View {
    @ObservedObject var state: AppState
    private var b: DesktopBindings { DesktopBindings(state: state) }
    var body: some View {
        SettingsPageBody {
            SettingsSection(title: L10n.text("常駐ミニミキサー"), note: L10n.text("初期キーは⌃⇧Spaceです。⌃Space／⌃⌥Spaceは入力ソース切替と競合する場合があります。キー欄をクリックして割り当て、Escでキャンセル。通常キーには⌃／⌥／⇧／⌘のいずれかを付けてください。")) {
                SettingsRow(title: L10n.text("表示方法")) { VMSegmented(L10n.text("表示方法"), selection: b.binding(\.overlayMode), options: MiniMixerMode.allCases.map { ($0, $0.name) }).frame(width: 340) }
                SettingsRow(title: L10n.text("表示位置")) { VMSegmented(L10n.text("表示位置"), selection: b.binding(\.overlayCorner), options: MiniMixerCorner.allCases.map { ($0, $0.name) }).frame(width: 340) }
                SettingsRow(title: L10n.text("不透明度")) {
                    let opacity = state.desktopControls.overlayOpacity
                    HStack(spacing: 8) {
                        VMSlider(value: b.binding(\.overlayOpacity), range: 0.15...1, neutral: 1, step: 0.01, label: L10n.text("不透明度"), text: "\(Int(opacity * 100))%").frame(width: 280)
                        Text("\(Int(opacity * 100))%").font(VMTheme.font(11, .semibold, digits: true)).frame(width: 44, alignment: .trailing)
                    }
                }
                SettingsRow(title: L10n.text("押している間の表示キー")) {
                    ShortcutRecorder(shortcut: Binding(get: { state.desktopControls.overlayShortcut }, set: { value in if let value { b.edit { $0.overlayShortcut = value } } }), clearAllowed: false).frame(width: 180, height: 23)
                }
            }
            SettingsSection(title: L10n.text("表示するチャンネル")) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible())], spacing: 7) {
                    ForEach(b.channels) { channel in
                        HStack(spacing: 6) {
                            Text(channel.name).font(VMTheme.font(12, .bold)).frame(maxWidth: .infinity, alignment: .leading)
                            Toggle(L10n.text("フェーダー"), isOn: b.channel(channel.id, \.fader)).accessibilityLabel(L10n.text("{0} フェーダー", [channel.name]))
                            Toggle(L10n.text("メーター"), isOn: b.channel(channel.id, \.meter)).accessibilityLabel(L10n.text("{0} メーター", [channel.name]))
                        }
                    }
                }
            }
            SettingsSection(title: L10n.text("アプリ別トリム"), note: L10n.text("OSの出力先に追従: AudiomeeterならVAIO、Audiomeeter AUXならAUX。専用ドライバーから現在出力中のアプリ一覧を取得します。")) {
                SettingsToggle(L10n.text("アプリ別トリムを表示"), isOn: b.binding(\.showAppTrims))
                SettingsRow(title: L10n.text("アプリ別トリムの対象")) { VMPicker(L10n.text("アプリ別トリムの対象"), selection: b.binding(\.appTrimSource), options: MiniMixerAppSource.choices(virtualChannels: state.virtualChannelCount).map { ($0, $0.name) }, width: 190) }
            }
        }
    }
}
