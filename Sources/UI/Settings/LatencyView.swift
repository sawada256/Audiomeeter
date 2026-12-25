import SwiftUI

/// The low-latency switch, its buffer, and a picture of where the delay comes from.
struct LowLatencySection: View {
    @ObservedObject var appState: AppState
    private var locked: Bool { appState.isStartingAudio || appState.recorderPlayer.isRecording }
    var body: some View {
        SettingsSection(title: L10n.text("低遅延モード")) {
            SettingsToggle(L10n.text("遅延をできるだけ減らす"), note: L10n.text("使用中の全デバイスのバッファを短くし、デバイス間の余裕を最小にします。リミッターの先読みと出力バス間の遅延補正は止まります。切り替え時に音が一瞬途切れます。"),
                           isOn: Binding(get: { appState.lowLatencyEnabled }, set: { appState.setLowLatency($0) }))
            SettingsRow(title: L10n.text("低遅延時のバッファ"), note: L10n.text("小さいほど遅延は減り、CPUの余裕も減ります。音が途切れるときは1段大きくしてください。")) {
                VMSegmented(L10n.text("低遅延時のバッファ"), selection: Binding(get: { appState.lowLatencyFrames }, set: { appState.setLowLatency(appState.lowLatencyEnabled, frames: $0) }),
                            options: appState.availableLowLatencySizes.map { ($0, "\($0)") }).frame(width: 220)
            }
            SettingsToggle(L10n.text("プラグインを同じブロックで処理"), note: HostedInsert.synchronousAvailable
                           ? L10n.text("低遅延モード中、プラグインごとに増える1ブロックの遅延をなくします。重いプラグインは処理が間に合わず、原音が混じることがあります。")
                           : L10n.text("macOS 14.4以降で使えます。"),
                           isOn: Binding(get: { appState.lowLatencyDirectPlugins }, set: { appState.setDirectPlugins($0) }))
                .disabled(!HostedInsert.synchronousAvailable)
        }.disabled(locked)
        LatencyBreakdown(appState: appState)
    }
}

/// One bar per input, from its device to A1, on a common scale.
private struct LatencyBreakdown: View {
    @ObservedObject var appState: AppState
    @State private var paths: [LatencyPath] = []

    private struct Part { var title: String; var colour: Color; var value: KeyPath<LatencyPath, Double> }
    private var parts: [Part] {
        [Part(title: L10n.text("入力デバイス"), colour: VMTheme.textSecondary, value: \.inputDevice),
         Part(title: L10n.text("デバイス間の受け渡し"), colour: VMTheme.ledBActive, value: \.link),
         Part(title: L10n.text("プラグインと補正"), colour: VMTheme.ledSoloActive, value: \.processing),
         Part(title: L10n.text("出力デバイス（A1）"), colour: VMTheme.ledAActive, value: \.outputDevice)]
    }
    var body: some View {
        SettingsSection(title: L10n.text("入力からA1までの遅延（推定）"), note: L10n.text("ドライバーが申告する値とバッファから計算しています。A1と同じデバイスの入力は、受け渡しがないため最も速くなります。プラグインは、同じブロックで処理しない限り1つごとに1ブロック増えます。")) {
            if paths.isEmpty {
                Text(L10n.text("A1にデバイスを設定し、入力をA1へ送ると表示します。")).font(VMTheme.fontBody).foregroundStyle(VMTheme.textSecondary)
            } else {
                let scale = max(5, paths.map(\.total).max() ?? 5)
                VStack(spacing: 7) { ForEach(paths) { row($0, scale: scale) } }
                HStack(spacing: 14) {
                    ForEach(parts, id: \.title) { part in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 1.5).fill(part.colour).frame(width: 9, height: 9)
                            Text(part.title).font(VMTheme.fontNote).foregroundStyle(VMTheme.textSecondary)
                        }
                    }
                }.padding(.top, 2)
                if paths.contains(where: \.raised) {
                    Label(L10n.text("途切れを検出したため、受け渡しの余裕を自動で広げた入力があります。"), systemImage: "exclamationmark.triangle")
                        .font(VMTheme.fontNote).foregroundStyle(VMTheme.warning)
                }
            }
        }
        .task { while !Task.isCancelled { update(); try? await Task.sleep(nanoseconds: 1_000_000_000) } }
        .onChange(of: appState.lowLatencyEnabled) { update() }.onChange(of: appState.lowLatencyFrames) { update() }
    }
    private func update() { let next = appState.latencyPaths(); if next != paths { paths = next } }

    private func row(_ path: LatencyPath, scale: Double) -> some View {
        HStack(spacing: 10) {
            Text(path.name).font(VMTheme.font(12, .bold)).lineLimit(1).frame(width: 52, alignment: .leading)
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    ForEach(parts, id: \.title) { part in
                        let width = proxy.size.width * path[keyPath: part.value] / scale
                        if width > 0.5 { Rectangle().fill(part.colour).frame(width: max(1, width - 1)) }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity).background(VMTheme.grooveDark).clipShape(VMTheme.shape)
            }.frame(height: 16)
            Text(String(format: "%.1f ms", path.total)).font(VMTheme.font(12, .semibold, digits: true)).frame(width: 64, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(path.name).accessibilityValue(String(format: "%.1f ms", path.total))
        .help(parts.map { "\($0.title): \(String(format: "%.1f ms", path[keyPath: $0.value]))" }.joined(separator: "\n"))
    }
}
