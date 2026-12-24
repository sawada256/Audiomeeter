import SwiftUI

/// Bus EQ: graph, band list and the controls of the selected band.
struct EQWindowView: View {
    @ObservedObject var appState: AppState
    let bus: BusID
    // Not observed here: a drag changes it many times a second and only the parts that
    // show the bands need to follow.
    @State private var editor: EQEditor
    @State private var spectrum = SpectrumModel()
    @State private var showsSpectrumSettings = false
    @AppStorage("eqRangeDB") private var range = 12
    @AppStorage("spectrumEnabled") private var spectrumEnabled = false

    init(appState: AppState, bus: BusID) {
        self.appState = appState; self.bus = bus
        _editor = State(initialValue: EQEditor(appState: appState, bus: bus))
    }
    private func hasPreset(_ slot: Int) -> Bool { appState.eqPresets[bus.rawValue].map { $0.indices.contains(slot) && $0[slot] != nil } ?? false }

    var body: some View {
        DialogFrame(title: "EQ", subtitle: "\(bus.name) · \(appState.outputDevice(bus)?.name ?? L10n.text("未使用"))", width: 900, height: 640, accessory: {
            presets
            Toggle("ON", isOn: Binding(get: { appState.buses[bus]?.isEQEnabled ?? false }, set: { editor.setEnabled($0) })).fixedSize()
        }) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    EQLayerPicker(editor: editor)
                    EQHistoryButtons(editor: editor)
                    Spacer(minLength: 8)
                    Toggle(L10n.text("スペクトラム"), isOn: $spectrumEnabled).fixedSize()
                    if spectrumEnabled { Button { showsSpectrumSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }.buttonStyle(.vmCompact).help(L10n.text("スペクトラムの表示設定")).accessibilityLabel(L10n.text("スペクトラムの表示設定")) }
                    VMSegmented(L10n.text("ゲインの表示範囲"), selection: $range, options: [6, 12, 24].map { ($0, "±\($0)") }, height: 20, fontSize: 10).frame(width: 126).help(L10n.text("ゲインの表示範囲"))
                }.padding(.horizontal, 12).frame(height: 38)
                if spectrumEnabled && showsSpectrumSettings { SpectrumControls(model: spectrum).padding(.horizontal, 12).padding(.bottom, 8) }
                ZStack {
                    VMTheme.display
                    if spectrumEnabled {
                        SpectrumPlot(model: spectrum, capture: appState.spectrumCapture, bus: bus)
                            .padding(EdgeInsets(top: EQPlot.insets.top, leading: EQPlot.insets.left, bottom: EQPlot.insets.bottom, trailing: EQPlot.insets.right))
                        SpectrumAxis().frame(width: EQPlot.insets.right).padding(.top, EQPlot.insets.top).padding(.bottom, EQPlot.insets.bottom).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    EQGraph(editor: editor, sampleRate: Float(appState.engineSampleRate), range: Float(range), skin: VMTheme.skin)
                }
                .frame(minHeight: 190, maxHeight: .infinity)
                .overlay(alignment: .top) { Rectangle().fill(VMTheme.panelBorder).frame(height: 1) }.overlay(alignment: .bottom) { Rectangle().fill(VMTheme.panelBorder).frame(height: 1) }
                EQBandControls(editor: editor)
            }
        }
        .onAppear { if EQLayer.allCases.flatMap({ editor.bands($0) }).contains(where: { $0.usesGain && abs($0.gainDB) > Float(range) }) { range = 24 } }
        .onChange(of: appState.buses[bus]) { _, _ in editor.adoptExternal() }
        .onDisappear { editor.finish() }
    }

    private var presets: some View {
        VMMenu {
            Section(L10n.text("ファクトリー")) { ForEach(EQFactoryPreset.all) { preset in Button(preset.id) { editor.apply(preset) } } }
            Section(L10n.text("ユーザー（{0}）", [bus.name])) {
                ForEach(0..<3, id: \.self) { slot in Button(L10n.text("プリセット{0}を呼び出す", [String(slot + 1)])) { editor.finish(); appState.loadEQPreset(bus: bus, slot: slot) }.disabled(!hasPreset(slot)) }
            }
            Section {
                Menu(L10n.text("現在の設定を保存")) { ForEach(0..<3, id: \.self) { slot in Button(hasPreset(slot) ? L10n.text("プリセット{0}に上書き", [String(slot + 1)]) : L10n.text("プリセット{0}に保存", [String(slot + 1)])) { editor.finish(); appState.saveEQPreset(bus: bus, slot: slot) } } }
                Button(L10n.text("すべてフラットに戻す")) { editor.resetAll() }
            }
        } label: { VMMenuLabel(text: L10n.text("プリセット"), font: VMTheme.font(11.5, .medium), height: 25) }.frame(width: 120)
    }
}

/// STEREO / MID / SIDE, with a dot on every layer that changes the sound.
private struct EQLayerPicker: View {
    @ObservedObject var editor: EQEditor
    private func name(_ layer: EQLayer) -> String { switch layer { case .stereo: return "STEREO"; case .mid: return "MID"; case .side: return "SIDE" } }
    var body: some View {
        HStack(spacing: 1) {
            ForEach(EQLayer.allCases) { layer in
                Button { editor.commit(); editor.layer = layer } label: {
                    HStack(spacing: 5) {
                        Circle().fill(editor.config.isActive(layer) ? EQColours.layer(layer) : .clear).overlay(Circle().strokeBorder(VMTheme.p.isLight ? Color.black.opacity(0.5) : EQColours.layer(layer).opacity(0.7), lineWidth: 1)).frame(width: 7, height: 7)
                        Text(name(layer)).font(VMTheme.font(11, .bold))
                    }
                }
                .buttonStyle(KeyButtonStyle(active: editor.layer == layer, height: 22)).frame(width: 82).accessibilityAddTraits(editor.layer == layer ? .isSelected : [])
            }
        }.help(L10n.text("STEREOは全体、MIDは中央（L+R）、SIDEは左右の広がり（L−R）だけに掛かります。3つは直列に働きます"))
    }
}

private struct EQHistoryButtons: View {
    @ObservedObject var editor: EQEditor
    var body: some View {
        HStack(spacing: 4) {
            Button { editor.undo() } label: { Image(systemName: "arrow.uturn.backward") }.keyboardShortcut("z", modifiers: .command).disabled(editor.undoStack.isEmpty).help(L10n.text("元に戻す")).accessibilityLabel(L10n.text("元に戻す"))
            Button { editor.redo() } label: { Image(systemName: "arrow.uturn.forward") }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(editor.redoStack.isEmpty).help(L10n.text("やり直す")).accessibilityLabel(L10n.text("やり直す"))
            HoldButton(title: L10n.text("比較"), systemImage: nil, tip: L10n.text("押している間だけEQなしの音を聞く")) { editor.setComparing($0) }
        }.buttonStyle(.vmCompact)
    }
}

/// Acts while the mouse is down.
struct HoldButton: View {
    let title: String
    var systemImage: String?
    let tip: String
    let changed: (Bool) -> Void
    var body: some View {
        Button {} label: { if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) } }
            .buttonStyle(Style(changed: changed)).help(tip)
    }
    private struct Style: ButtonStyle {
        let changed: (Bool) -> Void
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.font(VMTheme.font(10.5, .semibold)).foregroundStyle(configuration.isPressed ? VMTheme.onText : VMTheme.textPrimary).lineLimit(1)
                .padding(.horizontal, 7).frame(minHeight: 20)
                .background(KeyCap(style: KeyStyle(fill: configuration.isPressed ? VMTheme.on : VMTheme.raised, border: VMTheme.panelBorder, text: VMTheme.textPrimary)))
                .contentShape(Rectangle())
                .onChange(of: configuration.isPressed) { _, pressed in changed(pressed) }
        }
    }
}

/// Band list and the controls of the selected band.
private struct EQBandControls: View {
    @ObservedObject var editor: EQEditor
    private func band(_ index: Int, _ key: WritableKeyPath<EQBandConfig, Float>) -> Binding<Float> {
        Binding(get: { editor.bands.indices.contains(index) ? editor.bands[index][keyPath: key] : 0 }, set: { value in editor.editBand(index) { $0[keyPath: key] = value } })
    }
    private func double(_ value: Binding<Float>) -> Binding<Double> { Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Float($0) }) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                ForEach(Array(editor.bands.enumerated()), id: \.element.id) { index, band in chip(index, band) }
                Button { editor.add(frequency: 1000, gain: 0); editor.commit() } label: { Image(systemName: "plus") }.buttonStyle(.vmCompact).disabled(!editor.canAdd)
                    .help(L10n.text("バンドを追加（グラフのダブルクリックでも追加できます。最大{0}）", [String(MasterEQConfig.maximumBands)])).accessibilityLabel(L10n.text("バンドを追加"))
                Spacer(minLength: 0)
                Button(L10n.text("フラット")) { editor.resetLayer() }.buttonStyle(.vmCompact).help(L10n.text("表示中のSTEREO / MID / SIDEだけをフラットに戻す"))
            }.padding(.horizontal, 12).frame(height: 42)
            Rectangle().fill(VMTheme.panelBorder).frame(height: 1)
            Group {
                if let index = editor.selection, let band = editor.selectedBand { controls(index, band) } else {
                    SettingsNote(L10n.text("点をドラッグ: 周波数とゲイン ／ ホイール・ピンチ: Q ／ ダブルクリック: 追加・ゲイン0 ／ 右クリック: 種類と削除 ／ Shift: 微調整 ／ ⌘: 軸を固定"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: 108).padding(.horizontal, 16)
        }.background(VMTheme.panelBackgroundDark)
    }
    private func chip(_ index: Int, _ band: EQBandConfig) -> some View {
        let selected = editor.selection == index, colour = EQColours.band(band.id)
        return Button { editor.selection = selected ? nil : index } label: {
            HStack(spacing: 4) {
                Text("\(index + 1)").font(VMTheme.font(9.5, .bold)).foregroundStyle(band.isEnabled ? .black : VMTheme.textSecondary).frame(width: 16, height: 16)
                    .background(Circle().fill(band.isEnabled ? colour : .clear)).overlay(Circle().strokeBorder(band.isEnabled ? .black.opacity(0.35) : VMTheme.textSecondary, lineWidth: 1))
                Text(band.freqHz >= 1000 ? String(format: "%.1fk", band.freqHz / 1000) : String(format: "%.0f", band.freqHz)).font(VMTheme.font(9.5, .medium, digits: true)).foregroundStyle(VMTheme.textPrimary).lineLimit(1).minimumScaleFactor(0.8)
            }.frame(width: 58, height: 25)
                .background(selected ? VMTheme.raised : VMTheme.grooveDark, in: VMTheme.shape).overlay(VMTheme.shape.strokeBorder(selected ? VMTheme.textPrimary : VMTheme.panelBorder, lineWidth: 1)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(L10n.text("バンド{0}", [String(index + 1)])).accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func parameter(_ title: String, _ value: Binding<Float>, _ range: ClosedRange<Float>, _ neutral: Float, unit: String = "", log: Bool, step: Double, format: @escaping (Double) -> String, _ tint: Color) -> some View {
        VStack(spacing: 3) {
            RotaryKnobView(title: title, value: value, range: range, defaultValue: neutral, unit: unit, isDB: unit == "dB", isLogarithmic: log, tint: tint, diameter: 46, showsValue: false) { editor.commit() }
            VMValueBox(value: double(value), range: Double(range.lowerBound)...Double(range.upperBound), logarithmic: log, step: step, label: title, format: format, width: 82) { editor.commit() }
        }
    }
    private func controls(_ index: Int, _ band: EQBandConfig) -> some View {
        let colour = EQColours.band(band.id)
        return HStack(spacing: 22) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(L10n.text("バンド{0}", [String(index + 1)])).font(VMTheme.font(12.5, .bold))
                    Toggle("ON", isOn: Binding(get: { band.isEnabled }, set: { on in editor.editBand(index) { $0.isEnabled = on }; editor.commit() })).fixedSize()
                }
                VMPicker(L10n.text("種類"), selection: Binding(get: { band.type }, set: { editor.setType($0, index) }), options: FilterType.allCases.map { ($0, EQBandConfig(id: 0, type: $0, freqHz: 1000).shortType) }, width: 130)
                VMPicker(L10n.text("傾き"), selection: Binding(get: { band.sections }, set: { slope in editor.editBand(index) { $0.slope = slope }; editor.commit() }), options: (1...EQSection.perBand).map { ($0, "\($0 * 12) dB/oct") }, width: 130)
                    .disabled(!band.isCut).opacity(band.isCut ? 1 : 0)
            }
            parameter("FREQ", self.band(index, \.freqHz), MasterEQConfig.frequencyRange, 1000, unit: "Hz", log: true, step: 0.1, format: { RotaryKnobView.format(Float($0), unit: "Hz", isDB: false) }, colour)
            parameter("GAIN", self.band(index, \.gainDB), MasterEQConfig.gainRange, 0, unit: "dB", log: false, step: 0.1, format: { String(format: "%+.1f dB", $0) }, colour).disabled(!band.usesGain)
            parameter("Q", self.band(index, \.q), MasterEQConfig.qRange, band.type == .peaking ? 1 : band.type == .notch ? 4 : 0.707, log: true, step: 0.001, format: { String(format: "%.2f", $0) }, colour)
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 8) {
                HoldButton(title: L10n.text("帯域を試聴"), systemImage: "ear", tip: L10n.text("押している間だけ、このバンドが触れる帯域だけを聞く")) { $0 ? editor.beginAudition(index) : editor.endAudition() }
                Button { editor.remove(index) } label: { Label(L10n.text("削除"), systemImage: "trash") }.buttonStyle(.vmDestructive)
            }
        }
    }
}
