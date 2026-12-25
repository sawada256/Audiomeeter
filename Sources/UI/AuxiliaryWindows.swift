import SwiftUI
import AppKit

/// Non-modal tool windows that stay open beside the mixer.
@MainActor
enum AuxiliaryWindows {
    enum Kind: String { case macros, routing, diagnostics }
    private static var windows: [Kind: NSWindow] = [:]
    /// Where each window was when closed, so reopening it keeps its place.
    private static var frames: [Kind: NSRect] = [:]
    private static var closeObservers: [Kind: NSObjectProtocol] = [:]

    static func show(_ kind: Kind) {
        if let window = windows[kind] { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let state = AppState.shared
        let (size, view): (NSSize, AnyView) = {
            switch kind {
            case .macros: return (NSSize(width: 1020, height: 640), AnyView(MacroButtonsView(state: state)))
            case .routing: return (NSSize(width: 640, height: 420), AnyView(RoutingMatrixView(state: state)))
            case .diagnostics: return (NSSize(width: 760, height: 560), AnyView(DiagnosticsView(state: state)))
            }
        }()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title(kind)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SkinnedWindow(content: view))
        if let frame = frames[kind] { window.setFrame(frame, display: false) } else { window.center() }
        windows[kind] = window
        // A closed window used to keep its SwiftUI tree alive: it kept observing
        // AppState, and the diagnostics view kept polling the engine and the HAL
        // twice a second for the rest of the session. Closing now tears it down.
        closeObservers[kind] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { release(kind) }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    private static func release(_ kind: Kind) {
        guard let window = windows.removeValue(forKey: kind) else { return }
        frames[kind] = window.frame
        if let observer = closeObservers.removeValue(forKey: kind) { NotificationCenter.default.removeObserver(observer) }
        // After the close has finished, so AppKit is done with the content view.
        DispatchQueue.main.async { window.contentView = nil }
    }
    private static func title(_ kind: Kind) -> String {
        switch kind {
        case .macros: return L10n.text("マクロボタンとシーン")
        case .routing: return L10n.text("ルーティングマトリクス")
        case .diagnostics: return L10n.text("診断")
        }
    }
    fileprivate static func updateTitles() { for (kind, window) in windows { window.title = title(kind) } }
}

/// Rebuilds a tool window when the skin or language changes.
private struct SkinnedWindow: View {
    let content: AnyView
    @ObservedObject private var theme = ThemeStore.shared
    @ObservedObject private var localization = LocalizationStore.shared
    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .font(VMTheme.fontBody).foregroundStyle(VMTheme.textPrimary).toggleStyle(.vm).buttonStyle(.vm)
            .background(VMTheme.panelBackground).preferredColorScheme(VMTheme.colorScheme)
            .id("\(theme.skin.rawValue)-\(localization.language)")
            .onChange(of: localization.language) { AuxiliaryWindows.updateTitles() }
    }
}

enum InsertBypassUI {
    static func help(_ slot: InsertConfig) -> String {
        let state: String
        switch slot.effectiveBypass {
        case nil: state = L10n.text("有効")
        case .latency: state = L10n.text("簡易バイパス（遅延維持）")
        case .full: state = L10n.text("完全バイパス（経路から除外）")
        }
        return "\(slot.position.rawValue) · \(slot.name) · \(state)\n" + L10n.text("クリック: 既定のバイパス、⌥クリック: もう一方のバイパス、右クリック: 編集")
    }
}

extension MacroColor {
    var name: String {
        switch self {
        case .blue: return L10n.text("青"); case .green: return L10n.text("緑"); case .orange: return L10n.text("橙")
        case .red: return L10n.text("赤"); case .purple: return L10n.text("紫"); case .gray: return L10n.text("灰")
        }
    }
}

// MARK: - Routing matrix

struct RoutingMatrixView: View {
    @ObservedObject var state: AppState
    var body: some View {
        let buses = state.visibleBuses
        ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .center, horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Text(L10n.text("入力 ＼ 出力")).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary).gridColumnAlignment(.leading)
                    ForEach(buses) { bus in
                        VStack(spacing: 1) {
                            Text(bus.name).font(VMTheme.font(12, .bold))
                            Text(state.outputDevices.first { $0.uid == state.buses[bus]?.deviceUID }?.name ?? "—").font(VMTheme.font(9.5)).lineLimit(1).frame(width: 64)
                        }.foregroundStyle(VMTheme.busText(bus))
                    }
                    Text("Mute").font(VMTheme.fontNote)
                }
                ForEach(state.visibleStrips) { strip in
                    GridRow {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(strip.shortName).font(VMTheme.font(12, .bold))
                            Text(state.inputDevices.first { $0.uid == state.strips[strip]?.deviceUID }?.name ?? "—").font(VMTheme.font(9.5)).lineLimit(1).frame(width: 110, alignment: .leading)
                        }
                        ForEach(buses) { bus in
                            let on = state.strips[strip]?.routing[bus] ?? false
                            LEDButton(label: on ? "●" : "", isActive: on, activeColor: VMTheme.bus(bus), name: "\(strip.shortName) → \(bus.name)") {
                                state.toggleRouting(strip: strip, bus: bus)
                            }.frame(width: 44)
                        }
                        LEDButton(label: "M", isActive: state.strips[strip]?.isMuted ?? false, activeColor: VMTheme.ledMuteActive, name: "\(strip.shortName) Mute") { state.toggleStripMute(strip: strip) }.frame(width: 34)
                    }
                }
                GridRow {
                    Text(L10n.text("レコーダー再生")).font(VMTheme.font(12, .bold))
                    ForEach(buses) { bus in
                        let on = state.recorderPlayer.playbackRouting[bus] ?? false
                        LEDButton(label: on ? "●" : "", isActive: on, activeColor: VMTheme.on, name: "\(L10n.text("レコーダー再生")) → \(bus.name)") { state.recorderPlayer.playbackRouting[bus] = !on }.frame(width: 44)
                    }
                    Text("")
                }
            }.padding(16)
        }
    }
}

// MARK: - Diagnostics

struct DiagnosticsView: View {
    @ObservedObject var state: AppState
    @State private var report = EngineDiagnostics()
    private func ms(_ samples: Int) -> String { String(format: "%d smp / %.2f ms", samples, Double(samples) / max(1, report.sampleRate) * 1000) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 24) {
                    metric(L10n.text("処理負荷"), String(format: "%.0f %%", report.load * 100), warn: report.load > 0.7)
                    metric(L10n.text("1ブロック処理"), String(format: "%.0f µs (%@ %.0f)", report.cycleMicros, L10n.text("最大"), report.cycleMaxMicros), warn: report.cycleMaxMicros > report.blockMicros)
                    metric(L10n.text("締切超過"), "\(report.cycleOverruns)", warn: report.cycleOverruns > 0)
                    metric(L10n.text("ブロック"), String(format: "%d smp / %.2f ms", report.bufferFrames, report.blockMicros / 1000), warn: false)
                }
                HStack(spacing: 24) {
                    metric(L10n.text("A1出力の機器遅延"), ms(report.masterLatency), warn: false)
                    metric(L10n.text("録音の欠落"), "\(report.recordingDroppedFrames)", warn: report.recordingDroppedFrames > 0)
                    metric(L10n.text("再生の途切れ"), "\(report.playbackUnderruns)", warn: report.playbackUnderruns > 0)
                    if report.usingFallbackClock { Text(L10n.text("A1未設定: 内部タイマーで動作中")).foregroundStyle(VMTheme.warning) }
                }
                Text(L10n.text("入力")).font(VMTheme.font(13, .bold))
                pathTable(report.inputs.filter { path in state.visibleStrips.contains { $0.shortName == path.name } })
                Text(L10n.text("出力")).font(VMTheme.font(13, .bold))
                pathTable(report.outputs.filter { path in state.visibleBuses.contains { $0.name == path.name } })
                Text(L10n.text("プラグイン")).font(VMTheme.font(13, .bold))
                if report.plugins.isEmpty { Text(L10n.text("インサートなし")).foregroundStyle(VMTheme.textSecondary) }
                ForEach(report.plugins) { plugin in
                    HStack {
                        Text("\(plugin.target) · \(plugin.name)").frame(width: 220, alignment: .leading).lineLimit(1)
                        Text(ms(plugin.latency)).frame(width: 150, alignment: .leading)
                        Text(plugin.resting ? L10n.text("休止中") : String(format: "%.0f µs", plugin.renderMicros)).frame(width: 70, alignment: .trailing)
                        Text(L10n.text("遅延 {0}", [String(plugin.lateBlocks)])).frame(width: 80, alignment: .trailing).foregroundStyle(plugin.lateBlocks > 0 ? VMTheme.warning : VMTheme.textSecondary)
                        Text(L10n.text("再起動 {0}", [String(plugin.restarts)])).frame(width: 80, alignment: .trailing)
                        Text(plugin.status).foregroundStyle(VMTheme.warning).lineLimit(1)
                    }.font(VMTheme.font(11, .medium, digits: true))
                }
                Text(L10n.text("経路の遅延はプラグイン・プロセス通信・同期ディレイの合計です。デバイス側は、機器の申告値・バッファ・クロック間の受け渡しの推定値です（橙色は途切れのため自動で広げた経路）。直結＝A1と同じ機器で、受け渡しとクロック補正を通りません。"))
                    .font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
                Button(L10n.text("最大値をリセット")) { report = state.diagnostics(resetPeak: true) }
            }.padding(16)
        }
        .task { while !Task.isCancelled { report = state.diagnostics(resetPeak: false); try? await Task.sleep(nanoseconds: 500_000_000) } }
    }
    private func metric(_ title: String, _ value: String, warn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
            Text(value).font(VMTheme.font(13, .semibold, digits: true)).foregroundStyle(warn ? VMTheme.warning : VMTheme.textPrimary)
        }
    }
    private func modeName(_ mode: EngineDiagnostics.PathMode) -> String {
        switch mode {
        case .none: return "—"
        case .master: return L10n.text("マスター")
        case .direct: return L10n.text("直結")
        case .ring: return L10n.text("リング＋補正")
        case .internalReturn: return L10n.text("内部バス")
        }
    }
    private func pathTable(_ paths: [EngineDiagnostics.Path]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("").frame(width: 50)
                Text(L10n.text("方式")).frame(width: 110, alignment: .leading)
                Text(L10n.text("デバイス側")).frame(width: 80, alignment: .trailing)
                Text("ppm").frame(width: 70, alignment: .trailing)
                Text(L10n.text("不足")).frame(width: 60, alignment: .trailing)
                Text(L10n.text("溢れ")).frame(width: 60, alignment: .trailing)
                Text(L10n.text("経路の遅延")).frame(width: 170, alignment: .trailing)
            }.font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
            ForEach(paths) { path in
                HStack {
                    Text(path.name).frame(width: 50, alignment: .leading)
                    Text(modeName(path.mode)).frame(width: 110, alignment: .leading)
                    Text(path.outside.map { String(format: "%.1f ms", $0.total / max(1, report.sampleRate) * 1000) } ?? "—").frame(width: 80, alignment: .trailing)
                        .foregroundStyle(path.outside?.raised == true ? VMTheme.warning : VMTheme.textPrimary)
                    Text(path.mode == .ring ? String(format: "%+.0f", path.correctionPPM) : "—").frame(width: 70, alignment: .trailing)
                    Text("\(path.underruns)").frame(width: 60, alignment: .trailing).foregroundStyle(path.underruns > 0 ? VMTheme.warning : VMTheme.textPrimary)
                    Text("\(path.overflows)").frame(width: 60, alignment: .trailing).foregroundStyle(path.overflows > 0 ? VMTheme.warning : VMTheme.textPrimary)
                    Text(ms(path.latency)).frame(width: 170, alignment: .trailing)
                }.font(VMTheme.font(11, .medium, digits: true))
            }
        }
    }
}

// MARK: - Macro buttons and scenes

struct MacroButtonsView: View {
    @ObservedObject var state: AppState
    @State private var editing: UUID?
    @State private var newSceneName = ""
    private let columns = [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 8)]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.text("マクロボタン")).font(VMTheme.font(13, .bold))
                    Spacer()
                    Button(L10n.text("＋ ボタン")) { state.addMacroButton() }.disabled(state.macroButtons.count >= 64)
                }
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(state.macroButtons) { button in macroTile(button) }
                    }
                }
                if let id = editing, state.macroButtons.contains(where: { $0.id == id }) {
                    MacroEditor(state: state, id: id) { editing = nil }
                } else {
                    Text(L10n.text("右クリックで編集。スクリプト例: Strip[0].A1 = 1; Strip[3].Mute = toggle; Bus[1].Gain -= 3; Scene = \"配信\"。番号は表示中の並び（ハードウェア入力→VAIO→AUX、A1〜→B1→B2）で0から数えます。"))
                        .font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
                }
            }.padding(14).frame(minWidth: 560)
            Rectangle().fill(VMTheme.panelBorder).frame(width: 1)
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("シーン")).font(VMTheme.font(13, .bold))
                HStack {
                    VMTextField(prompt: L10n.text("新しいシーン名"), text: $newSceneName)
                    Button(L10n.text("現在の状態を保存")) { state.saveScene(name: newSceneName); newSceneName = "" }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(state.scenes) { scene in sceneRow(scene) }
                    }
                }
                HStack {
                    Button(L10n.text("書き出し…")) { state.exportMacroLibrary() }
                    Button(L10n.text("読み込み…")) { state.importMacroLibrary() }
                }
                Text(L10n.text("シーンはルーティング・音量・EQ等をまとめて保存し、ボタン・MIDI・マクロ（Scene = \"名前\"）から呼び出せます。デバイスとチャンネル割り当ては変更しません。"))
                    .font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
            }.padding(14).frame(minWidth: 400)
        }
    }

    private func color(_ color: MacroColor) -> Color {
        switch color {
        case .blue: return SkinPalette.hex(0x5b9dff); case .green: return SkinPalette.hex(0x6cc46a); case .orange: return SkinPalette.hex(0xf2a03d)
        case .red: return SkinPalette.hex(0xe85a4a); case .purple: return SkinPalette.hex(0xb388e8); case .gray: return SkinPalette.hex(0xa8adb3)
        }
    }
    private func macroTile(_ button: MacroButton) -> some View {
        let lit = button.mode != .push && button.isOn
        return MacroPad(title: button.name, subtitle: button.shortcut?.displayName ?? (button.group.map { "G\($0)" } ?? ""),
                        color: color(button.color), lit: lit, selected: editing == button.id,
                        down: { state.macroButton(button.id, down: true) }, up: { state.macroButton(button.id, down: false) },
                        edit: { editing = editing == button.id ? nil : button.id })
            .frame(height: 54)
    }
    private func sceneRow(_ scene: MixerScene) -> some View {
        let active = state.activeSceneID == scene.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                VMTextField(prompt: "", text: Binding(get: { scene.name }, set: { name in state.updateScene(scene.id) { $0.name = name } }))
                Button(L10n.text("呼出")) { state.recallScene(scene.id) }.buttonStyle(active ? .vmPrimary : .vm)
                Button(L10n.text("上書き")) { state.saveScene(name: scene.name, replacing: scene.id) }
                Button { state.deleteScene(scene.id) } label: { Image(systemName: "trash") }.accessibilityLabel(L10n.text("削除"))
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 2) {
                scopeToggle(scene, L10n.text("ルーティング"), \.routing)
                scopeToggle(scene, L10n.text("音量"), \.levels)
                scopeToggle(scene, "Mute/Solo", \.mutes)
                scopeToggle(scene, "EQ", \.eq)
                scopeToggle(scene, L10n.text("ダイナミクス等"), \.dynamics)
                scopeToggle(scene, "INSERT", \.inserts)
            }
        }
        .padding(8)
        .background(VMTheme.panelBackgroundDark, in: VMTheme.shape)
        .overlay(VMTheme.shape.strokeBorder(active ? VMTheme.textAccent : VMTheme.panelBorder, lineWidth: 1))
    }
    private func scopeToggle(_ scene: MixerScene, _ title: String, _ key: WritableKeyPath<SceneScope, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { scene.scope[keyPath: key] }, set: { value in state.updateScene(scene.id) { $0.scope[keyPath: key] = value } }))
            .fixedSize()
    }
}

/// Press/release-aware pad (momentary macros need the release).
private struct MacroPad: NSViewRepresentable {
    let title: String, subtitle: String
    let color: Color
    let lit: Bool, selected: Bool
    let down: () -> Void, up: () -> Void, edit: () -> Void
    func makeNSView(context: Context) -> Pad { Pad() }
    func updateNSView(_ view: Pad, context: Context) {
        view.down = down; view.up = up; view.edit = edit
        let base = NSColor(color)
        view.layer?.cornerRadius = VMTheme.panelCorner
        view.layer?.backgroundColor = (lit ? base : base.withAlphaComponent(VMTheme.p.isLight ? 0.4 : 0.22)).cgColor
        view.layer?.borderColor = (selected ? NSColor(theme: VMTheme.textPrimary) : base).cgColor
        view.layer?.borderWidth = selected ? 2 : 1
        view.label.attributedStringValue = NSAttributedString(string: title + (subtitle.isEmpty ? "" : "\n" + subtitle), attributes: [
            .font: VMTheme.nsFont(12, .bold), .foregroundColor: lit ? NSColor.black : NSColor(theme: VMTheme.textPrimary)])
        view.setAccessibilityLabel(title); view.setAccessibilityValue(lit ? "ON" : "OFF")
    }
    final class Pad: NSView {
        var down: (() -> Void)?, up: (() -> Void)?, edit: (() -> Void)?
        let label = NSTextField(labelWithString: "")
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            label.alignment = .center; label.maximumNumberOfLines = 2; label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
                                         label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -8)])
            setAccessibilityElement(true); setAccessibilityRole(.button)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { down?() }
        override func mouseUp(with event: NSEvent) { up?() }
        override func rightMouseDown(with event: NSEvent) { edit?() }
        override func accessibilityPerformPress() -> Bool { down?(); up?(); return true }
    }
}

private struct MacroEditor: View {
    @ObservedObject var state: AppState
    let id: UUID
    let close: () -> Void
    private var button: MacroButton { state.macroButtons.first { $0.id == id } ?? MacroButton() }
    private func binding<T>(_ key: WritableKeyPath<MacroButton, T>) -> Binding<T> {
        Binding(get: { button[keyPath: key] }, set: { value in state.updateMacroButton(id) { $0[keyPath: key] = value } })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VMTextField(prompt: L10n.text("名前"), text: binding(\.name)).frame(width: 150)
                VMPicker(L10n.text("動作"), selection: binding(\.mode), options: MacroButtonMode.allCases.map { ($0, $0.name) }, width: 150)
                VMPicker(L10n.text("色"), selection: binding(\.color), options: MacroColor.allCases.map { ($0, $0.name) }, width: 90)
                Spacer(minLength: 0)
                Button { state.moveMacroButton(id, by: -1) } label: { Image(systemName: "arrow.left") }.accessibilityLabel(L10n.text("前へ移動"))
                Button { state.moveMacroButton(id, by: 1) } label: { Image(systemName: "arrow.right") }.accessibilityLabel(L10n.text("後ろへ移動"))
                Button { state.deleteMacroButton(id); close() } label: { Image(systemName: "trash") }.accessibilityLabel(L10n.text("削除")).foregroundStyle(VMTheme.danger)
                Button(L10n.text("閉じる"), action: close)
            }
            HStack {
                Text(L10n.text("グループ")).font(VMTheme.fontNote)
                VMPicker(L10n.text("グループ"), selection: Binding(get: { button.group ?? 0 }, set: { value in state.updateMacroButton(id) { $0.group = value == 0 ? nil : value } }), options: [(0, L10n.text("なし"))] + (1...8).map { ($0, "G\($0)") }, width: 90).disabled(button.mode != .toggle)
                Text(L10n.text("キー")).font(VMTheme.fontNote)
                ShortcutRecorder(shortcut: binding(\.shortcut)).frame(width: 130, height: 24)
                Spacer(minLength: 0)
            }.font(VMTheme.fontNote)
            HStack {
                Button(L10n.text("MIDI Learn")) {
                    var mapping = MIDIMapping(target: midiMacroTarget, parameter: .macroButton); mapping.macroID = id
                    state.midiMappings.append(mapping); state.saveSettings(); state.midiLearnMappingID = mapping.id
                }
                Button(L10n.text("今の状態をシーン化")) {
                    let scene = state.saveScene(name: button.name)
                    let name = state.scenes.first { $0.id == scene }?.name ?? button.name
                    state.updateMacroButton(id) { $0.onScript = "Scene = \"\(name)\"" }
                }
                Spacer(minLength: 0)
            }.font(VMTheme.fontNote)
            Text(button.mode == .push ? L10n.text("押したとき") : L10n.text("ONにしたとき")).font(VMTheme.fontNote)
            TextEditor(text: binding(\.onScript)).font(.system(size: 11, design: .monospaced)).frame(height: 60)
                .scrollContentBackground(.hidden).background(VMTheme.grooveDark).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
            if button.mode != .push {
                Text(L10n.text("OFFにしたとき")).font(VMTheme.fontNote)
                TextEditor(text: binding(\.offScript)).font(.system(size: 11, design: .monospaced)).frame(height: 44)
                    .scrollContentBackground(.hidden).background(VMTheme.grooveDark).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
            }
            let errors = MacroScript.parse(button.onScript).errors + MacroScript.parse(button.offScript).errors
            if let first = errors.first {
                Text(L10n.text("{0}行目: {1}", [String(first.line), first.message])).font(VMTheme.fontNote).foregroundStyle(VMTheme.warning)
            }
        }
        .padding(8).background(VMTheme.panelBackgroundDark, in: VMTheme.shape)
    }
}
