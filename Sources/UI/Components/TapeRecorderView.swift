import SwiftUI
import AppKit

/// Recorder and player deck: tape window, transport, source and format, file position,
/// and the buses the player feeds.
struct TapeRecorderView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var recorder: AudioRecorderPlayer
    /// Position while the seek slider is held. The file is only sought on release:
    /// seeking restarts the disk reader, which must not happen for every mouse move.
    @State private var scrub: Double?

    init(appState: AppState) { self.appState = appState; recorder = appState.recorderPlayer }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 14) {
                tape
                VStack(alignment: .leading, spacing: 6) { transport; formats }.fixedSize()
                VStack(spacing: 6) { file; seek }.frame(minWidth: 180)
                playTo
            }
            if let message { Text(message).font(VMTheme.fontSmallBold).foregroundStyle(VMTheme.danger).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .disabled(recorder.isFinalizingRecording)
        .background(VMTheme.panelBackground)
        .overlay(Rectangle().frame(height: 1).foregroundStyle(VMTheme.panelBorder), alignment: .bottom)
    }

    private var message: String? {
        if let error = recorder.recordingError { return error }
        return recorder.recordingDroppedFrames > 0 ? L10n.text("録音バッファ不足: {0} フレーム欠落（ディスクが遅い可能性）", [String(recorder.recordingDroppedFrames)]) : nil
    }

    private var tape: some View {
        let running = recorder.isPlaying || recorder.isRecording
        let colour = recorder.isRecording ? VMTheme.vuRed : recorder.isPlaying ? VMTheme.vuGreen : VMTheme.displayText
        return HStack(spacing: 10) {
            TapeReel(spinning: running)
            VStack(spacing: 1) {
                Text(Self.time(recorder.isRecording ? recorder.recordedDuration : recorder.currentTime)).font(.system(size: 15, weight: .bold).monospacedDigit())
                Text(recorder.isRecording ? L10n.text("● RECORDING") : recorder.isPlaying ? L10n.text("▶ PLAYING") : recorder.isPaused ? L10n.text("❚❚ PAUSED") : L10n.text("■ STOPPED")).font(VMTheme.font(8.5, .bold))
            }.foregroundStyle(colour).frame(width: 82)
            TapeReel(spinning: running)
        }
        .frame(width: 208, height: 54).background(VMTheme.display, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }

    private func key(_ symbol: String, _ label: String, active: Bool, colour: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 10, weight: .bold)) }
            .buttonStyle(KeyButtonStyle(active: active, color: colour, height: 23)).frame(width: 36).accessibilityLabel(label).help(label)
    }
    private var transport: some View {
        HStack(spacing: 3) {
            Button {
                if recorder.isRecording { Task { @MainActor in await recorder.finishRecording() } }
                else { _ = recorder.startRecording(sampleRate: appState.engineSampleRate) }
            } label: { HStack(spacing: 5) { Circle().fill(recorder.isRecording ? VMTheme.onText : VMTheme.ledMuteActive).frame(width: 8, height: 8); Text(L10n.text("REC")).font(VMTheme.font(11, .bold)) } }
                .buttonStyle(KeyButtonStyle(active: recorder.isRecording, color: VMTheme.ledMuteActive, height: 23)).frame(width: 62)
            key("play.fill", L10n.text("再生"), active: recorder.isPlaying, colour: VMTheme.ledAActive) { recorder.play() }
            key("pause.fill", L10n.text("一時停止"), active: recorder.isPaused, colour: VMTheme.ledSoloActive) { recorder.pause() }
            key("stop.fill", L10n.text("停止"), active: false, colour: VMTheme.on) {
                if recorder.isRecording { Task { @MainActor in await recorder.finishRecording() } }
                recorder.stopPlayback()
            }
            key("repeat", L10n.text("繰り返し"), active: recorder.isLooping, colour: VMTheme.on) { recorder.isLooping.toggle() }
            RecorderSourceMeter(meters: appState.meterStore, source: recorder.recordingSource).frame(width: 92, height: 12).padding(.leading, 8)
                .accessibilityLabel(L10n.text("録音ソース {0} レベルメーター", [recorder.recordingSource.displayName]))
                .help(L10n.text("選択中の録音ソースの入力レベル。録音前にも確認できます"))
        }
    }
    private var formats: some View {
        HStack(spacing: 4) {
            VMPicker(L10n.text("録音ソース"), selection: $recorder.recordingSource, options: appState.visibleRecordingSources.map { ($0, L10n.text($0.displayName)) }, width: 176)
            VMPicker(L10n.text("録音形式"), selection: $recorder.recordingFormat, options: RecorderFormat.allCases.map { ($0, L10n.text($0.rawValue)) }, width: 140)
        }.disabled(recorder.isRecording)
    }
    private var file: some View {
        HStack(spacing: 6) {
            Text(L10n.text(recorder.currentFileName)).font(VMTheme.font(11, .medium)).foregroundStyle(VMTheme.textPrimary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: openAudioFile) { Label(L10n.text("LOAD FILE"), systemImage: "folder") }.buttonStyle(.vmCompact)
            Button(action: revealRecordings) { Image(systemName: "magnifyingglass") }.buttonStyle(.vmCompact)
                .help(L10n.text("直近の録音をFinderで選択。録音がない場合は保存フォルダを開きます")).accessibilityLabel(L10n.text("録音をFinderで表示"))
        }.frame(height: 23)
    }
    private var seek: some View {
        let total = recorder.totalDuration, progress = scrub ?? (total > 0 ? recorder.currentTime / total : 0)
        return HStack(spacing: 6) {
            VMSlider(value: Binding(get: { progress }, set: { scrub = $0 }), range: 0...1, neutral: 0, label: L10n.text("再生位置"), text: Self.time(progress * total), ended: {
                if let target = scrub { recorder.seek(progress: target) }
                scrub = nil
            }).disabled(total <= 0)
            Text("\(Self.time(progress * total)) / \(Self.time(total))").font(VMTheme.font(10, .medium, digits: true)).foregroundStyle(VMTheme.textSecondary).fixedSize()
        }.frame(height: 23)
    }
    private var playTo: some View {
        HStack(spacing: 6) {
            Text(L10n.text("PLAY TO")).font(VMTheme.fontLabel).foregroundStyle(VMTheme.textSecondary)
            VStack(alignment: .leading, spacing: 3) {
                row(appState.visibleBuses.filter(\.isPhysical)); row(appState.visibleBuses.filter(\.isVirtual))
            }
        }.fixedSize()
    }
    private func row(_ buses: [BusID]) -> some View {
        HStack(spacing: 3) {
            ForEach(buses) { bus in
                let on = recorder.playbackRouting[bus] ?? false
                LEDButton(label: bus.name, isActive: on, activeColor: VMTheme.bus(bus), height: 22) { recorder.playbackRouting[bus] = !on }.frame(width: 32)
            }
        }
    }

    private func revealRecordings() {
        if let url = recorder.currentRecordingURL, FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
        let folder = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first!.appendingPathComponent("AudiomeeterRecordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
    private func openAudioFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { _ = recorder.loadAudioFile(url: url) }
    }
    static func time(_ seconds: TimeInterval) -> String {
        let hundredths = Int((seconds.isFinite ? max(0, seconds) : 0) * 100)
        return String(format: "%02d:%02d.%02d", hundredths / 6000, hundredths / 100 % 60, hundredths % 100)
    }
}

private struct RecorderSourceMeter: View {
    @ObservedObject var meters: MixerMeterStore
    let source: RecordingSource
    var body: some View { CompactStereoMeter(level: meters.level(source.target)) }
}

private struct TapeReel: View {
    let spinning: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !spinning)) { time in
            let angle = spinning ? time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) * .pi : 0
            Canvas { context, size in
                let centre = CGPoint(x: size.width / 2, y: size.height / 2), r = size.width / 2
                func disc(_ radius: CGFloat) -> Path { Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)) }
                context.fill(disc(r), with: .color(VMTheme.displayText.opacity(0.18)))
                context.stroke(disc(r - 0.5), with: .color(VMTheme.displayText.opacity(0.45)), lineWidth: 1)
                for spoke in 0..<3 {
                    let a = angle + Double(spoke) * 2 * .pi / 3
                    context.fill(Path(ellipseIn: CGRect(x: centre.x + cos(a) * r * 0.58 - r * 0.24, y: centre.y + sin(a) * r * 0.58 - r * 0.24, width: r * 0.48, height: r * 0.48)), with: .color(VMTheme.display))
                }
                context.fill(disc(r * 0.2), with: .color(VMTheme.displayText.opacity(0.7)))
            }
        }.frame(width: 38, height: 38).accessibilityHidden(true)
    }
}
