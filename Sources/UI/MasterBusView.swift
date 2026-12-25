import SwiftUI
import AppKit

/// Master section: one column per output bus, from the device at the top to the fader.
struct MasterSectionView: View {
    @ObservedObject var appState: AppState
    @Environment(\.mixerLayout) private var layout
    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text("MASTER SECTION").font(VMTheme.fontTitle).foregroundStyle(VMTheme.textPrimary)
                Spacer()
                Button { DialogCenter.shared.show(.signalOrder) } label: { Label(L10n.text("信号順序"), systemImage: "arrow.up.arrow.down").font(VMTheme.font(9.5, .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(VMTheme.textSecondary)
            }.frame(height: 18).padding(.horizontal, 4)
            HStack(spacing: MixerLayout.spacing) {
                ForEach(appState.visibleBuses) { bus in
                    BusStripView(busID: bus, appState: appState, device: appState.outputDevice(bus)).frame(width: layout.busWidth)
                }
            }.frame(maxHeight: .infinity)
        }
        .padding(.top, 6).padding(.bottom, 2).padding(.horizontal, 4).fixedSize(horizontal: true, vertical: false).frame(height: layout.stripHeight, alignment: .top)
        .background(VMTheme.consoleBg).overlay(Rectangle().strokeBorder(VMTheme.panelBorder, lineWidth: 1))
    }
}

struct BusStripView: View {
    let busID: BusID
    @ObservedObject var appState: AppState
    let device: AudioDeviceInfo?
    @Environment(\.mixerLayout) private var layout
    @ObservedObject private var meters = MeterPreferences.shared
    private var settings: BusSettings { appState.buses[busID] ?? BusSettings() }

    var body: some View {
        VStack(spacing: 4) {
            header
            LEDButton(label: L10n.text("Mute"), isActive: settings.isMuted, activeColor: VMTheme.ledMuteActive) { appState.toggleBusMute(bus: busID) }
            ForEach(appState.busProcessingOrder) { stage in
                switch stage {
                case .eq: eq
                case .preInserts: insertPreview
                case .postInserts, .fader: EmptyView() // Both are represented inside the unified INSERT panel.
                case .limiter:
                    LiveLimiterButton(limiters: appState.meterStore.limiters, bus: busID, enabled: settings.isLimiterEnabled ?? true,
                                      toggle: { appState.setBusLimiter(bus: busID, enabled: !(settings.isLimiterEnabled ?? true)) },
                                      edit: { DialogCenter.shared.show(.limiter(busID)) })
                }
            }
            if layout.vuRow {
                StripVUMeter(analyzer: appState.busAnalyzer, bus: busID, configuration: meters.vu(busID), framesPerSecond: Int(appState.meterRefreshRate), point: appState.meterPoint,
                             open: { DialogCenter.shared.show(.meters(busID)) })
                    .frame(height: MixerLayout.vuHeight).padding(.top, 1)
            }
            Spacer(minLength: 0)
            FaderSection(gainDB: Binding(get: { settings.gainDB }, set: { appState.setBusGain(bus: busID, gainDB: $0) }),
                         meters: appState.meterStore, target: .bus(busID), height: layout.faderHeight, showsNumbers: false, controls: appState.desktopControls,
                         onMIDILearn: { appState.beginMIDILearn(target: InsertTarget.bus(busID).id, parameter: .gain) })
        }.padding(4).frame(maxHeight: .infinity).background(StripPanel())
    }

    private var header: some View {
        VStack(spacing: 3) {
            deviceKey
            DeviceVolumeBar(appState: appState, bus: busID).frame(height: 18)
            // Always there and always the same size, whatever device is chosen.
            HStack(spacing: 2) {
                ChannelPairMenu(name: busID.name, count: device?.outChannels ?? 0, left: settings.leftChannel ?? settings.channelOffset ?? 0,
                                right: settings.rightChannel ?? min((settings.channelOffset ?? 0) + 1, max(0, (device?.outChannels ?? 2) - 1)),
                                set: { appState.setBusChannel(bus: busID, left: $0, channel: $1) }, setPair: { appState.setBusChannels(bus: busID, offset: $0) })
                    .disabled(appState.isStartingAudio)
                modeKey
            }.frame(height: 18)
        }
    }

    /// Bus name and device in one key that opens the device list.
    private var deviceKey: some View {
        let name = device?.name ?? appState.disconnectedDeviceLabel(uid: settings.deviceUID, name: settings.deviceName) ?? L10n.text("未使用")
        return VMMenu {
            DeviceMenuItems(devices: appState.outputDevices, currentUID: settings.deviceUID) { appState.setBusDevice(bus: busID, device: $0) }
        } label: {
            VStack(spacing: 0) {
                StripHeader(title: busID.name, short: busID.name, colour: VMTheme.busText(busID), virtual: busID.isVirtual).frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(VMTheme.p.tape ? Color.black.opacity(0.6) : VMTheme.textSecondary).padding(.trailing, 5)
                    }
                Text(name).font(VMTheme.font(8.5, .medium)).lineLimit(2).minimumScaleFactor(0.85).multilineTextAlignment(.center)
                    .foregroundStyle(device == nil ? VMTheme.textSecondary : VMTheme.textPrimary)
                    .padding(.horizontal, 3).frame(maxWidth: .infinity).frame(height: 24)
            }
            .background(VMTheme.masterHeaderBg, in: VMTheme.shape).clipShape(VMTheme.shape)
            .overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1)).contentShape(Rectangle())
        }
        .help(name).accessibilityLabel(L10n.text("{0} の出力デバイス", [busID.name])).accessibilityValue(name)
    }

    /// Normal, Mix Down or Mono: rarely used, so only a chevron, lit while it is not Normal.
    private var modeKey: some View {
        let active = settings.mode != .normal
        return VMMenu {
            Section(L10n.text("ステレオの扱い")) {
                ForEach(BusMode.allCases) { mode in
                    Button { appState.setBusMode(bus: busID, mode: mode) } label: { if mode == settings.mode { Label(mode.rawValue, systemImage: "checkmark") } else { Text(mode.rawValue) } }
                }
            }
        } label: {
            Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(active ? VMTheme.onText : VMTheme.textSecondary)
                .frame(width: 15, height: 18).background(active ? VMTheme.on : VMTheme.grooveDark, in: VMTheme.shape)
                .overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1)).contentShape(Rectangle())
        }
        .fixedSize().help(L10n.text("ステレオの扱い") + ": " + settings.mode.rawValue)
        .accessibilityLabel(L10n.text("ステレオの扱い")).accessibilityValue(settings.mode.rawValue)
    }

    private var eq: some View {
        VStack(spacing: 2) {
            DualActionButton(title: "EQ", isActive: settings.isEQEnabled, onLeftClick: { appState.toggleBusEQ(bus: busID) }, onRightClick: { DialogCenter.shared.show(.eq(busID)) }).frame(height: 20)
            Button { DialogCenter.shared.show(.eq(busID)) } label: {
                EQMiniCurve(config: settings.eqConfig, enabled: settings.isEQEnabled, sampleRate: Float(appState.engineSampleRate), skin: VMTheme.skin)
                    .equatable() // Redrawn when the EQ changes, not on every AppState change.
                    .frame(height: 28)
            }.buttonStyle(.plain).accessibilityLabel(L10n.text("{0} のEQを開く", [busID.name]))
        }
    }

    private var faderBoundary: some View {
        HStack(spacing: 2) {
            Rectangle().frame(height: 1)
            Text("FADER").font(VMTheme.font(7, .semibold)).fixedSize()
            Rectangle().frame(height: 1)
        }.foregroundStyle(VMTheme.textSecondary.opacity(0.7)).frame(height: 10)
    }

    private func insertRow(_ slot: InsertConfig) -> some View {
        DualActionButton(title: slot.name, isActive: !slot.bypassed,
                         onLeftClick: { appState.toggleInsertBypass(target: .bus(busID), id: slot.id, alternate: NSEvent.modifierFlags.contains(.option)) },
                         onRightClick: { appState.editInsert(target: .bus(busID), id: slot.id) }, fontSize: 8,
                         inactiveStyle: slot.isSoftBypassed ? .soft : .off)
            .frame(height: 16).help(InsertBypassUI.help(slot))
    }

    private var insertPreview: some View {
        let slots = appState.insertConfigs[.bus(busID)] ?? []
        let pre = slots.filter { $0.position == .pre }, post = slots.filter { $0.position == .post }
        let hasPost = !post.isEmpty
        // 3 × 16 pt rows + 2 × 2 pt gaps; POST consumes the 12 pt fader boundary reserve.
        return VStack(spacing: 2) {
            VStack(spacing: 2) {
                DualActionButton(title: "INSERT · \(slots.count)", isActive: !slots.isEmpty && appState.insertChainIsEnabled(.bus(busID)),
                                 onLeftClick: { slots.isEmpty ? DialogCenter.shared.show(.inserts(.bus(busID))) : appState.toggleInsertChain(.bus(busID)) },
                                 onRightClick: { DialogCenter.shared.show(.inserts(.bus(busID))) }, fontSize: 8.5, tip: L10n.text(slots.isEmpty ? "クリック: エフェクトを追加" : "左クリック: ON/OFF、右クリック: 編集"))
                    .frame(height: 20)
                GeometryReader { viewport in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 2) {
                            if slots.isEmpty { Text("—").font(VMTheme.fontSmall).foregroundStyle(VMTheme.textSecondary).frame(height: 16) }
                            ForEach(pre, id: \.id) { insertRow($0) }
                            if hasPost {
                                // Include intermediate stages so a moved EQ/LIMIT does not imply a false signal order.
                                ForEach(appState.busProcessingOrder.filter { stage in
                                    guard let index = appState.busProcessingOrder.firstIndex(of: stage),
                                          let start = appState.busProcessingOrder.firstIndex(of: .preInserts),
                                          let end = appState.busProcessingOrder.firstIndex(of: .postInserts) else { return false }
                                    return index > start && index < end
                                }) { stage in
                                    if stage == .fader { faderBoundary }
                                    else { Text(stage.title).font(VMTheme.font(7)).foregroundStyle(VMTheme.textSecondary).frame(height: 10) }
                                }
                                ForEach(post, id: \.id) { insertRow($0) }
                            }
                        }
                        // Native buttons must use the viewport width, never the longest plugin title.
                        .frame(width: max(0, viewport.size.width - 4)).padding(.horizontal, 2)
                    }.frame(width: viewport.size.width).clipped()
                }.frame(height: hasPost ? 64 : 52)
            }.background { // The border too: drawn on top, it hid the lit edge of the INSERT key.
                VMTheme.shape.fill(VMTheme.grooveDark.opacity(0.6))
                VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1)
            }
            if !hasPost { faderBoundary }
        }.frame(height: 86, alignment: .top)
    }
}

struct EQMiniCurve: View, Equatable {
    let config: MasterEQConfig
    let enabled: Bool
    var sampleRate: Float = 48000
    var skin = VMTheme.skin
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(VMTheme.display))
            context.fill(Path(CGRect(x: 0, y: size.height / 2, width: size.width, height: 0.5)), with: .color(VMTheme.displayText.opacity(0.4)))
            for layer in EQLayer.allCases where layer == .stereo || config.isActive(layer) {
                let response = ParametricEQ.responseCurve(config[layer], sampleRate: sampleRate, points: 81)
                var curve = Path()
                for i in 0...80 {
                    let point = CGPoint(x: size.width * CGFloat(i) / 80, y: size.height * (0.5 - CGFloat(min(24, max(-24, response[i]))) / 48))
                    if i == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
                }
                let colour = !enabled ? VMTheme.displayText.opacity(0.7) : layer == .stereo ? VMTheme.on : EQColours.layer(layer)
                context.stroke(curve, with: .color(colour), lineWidth: layer == .stereo ? 1.3 : 1)
            }
        }
        .clipShape(VMTheme.shape).overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1)).contentShape(Rectangle())
    }
}

private struct LiveLimiterButton: View {
    @ObservedObject var limiters: MixerMeterStore.LimiterActivity
    let bus: BusID
    let enabled: Bool
    let toggle: () -> Void
    let edit: () -> Void
    var body: some View {
        LimiterBlinkButton(reducing: enabled && limiters.reducing.contains(bus), enabled: enabled, skin: VMTheme.skin, toggle: toggle, edit: edit).equatable()
    }
}

private struct LimiterBlinkButton: View, Equatable {
    let reducing: Bool
    let enabled: Bool
    let skin: AppSkin
    // Not compared: both read the bus through AppState when they run.
    let toggle: () -> Void
    let edit: () -> Void
    static func == (a: Self, b: Self) -> Bool { a.reducing == b.reducing && a.enabled == b.enabled && a.skin == b.skin }
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: !reducing)) { time in
            let red = reducing && Int(time.date.timeIntervalSince1970 / 0.12) % 2 == 0
            DualActionButton(title: "LIMIT", isActive: enabled, onLeftClick: toggle, onRightClick: edit, activeColor: red ? VMTheme.vuRed : VMTheme.on)
        }.frame(height: 20)
    }
}

struct LimiterSettingsView: View {
    @ObservedObject var appState: AppState
    let bus: BusID
    private static let defaultThreshold: Float = -0.91515
    private var settings: BusSettings { appState.buses[bus] ?? BusSettings() }
    private func row(_ title: String, _ value: Float, _ range: ClosedRange<Double>, _ neutral: Double, _ set: @escaping (Float) -> Void) -> some View {
        SettingsRow(title: title) {
            HStack(spacing: 8) {
                VMSlider(value: Binding(get: { Double(value) }, set: { set(Float($0)) }), range: range, neutral: neutral, origin: range.upperBound, step: 0.1, label: title, text: String(format: "%.1f dB", value)).frame(width: 220)
                VMValueBox(value: Binding(get: { Double(value) }, set: { set(Float($0)) }), range: range, label: title, format: { String(format: "%.1f dB", $0) })
            }
        }
    }
    var body: some View {
        let threshold = settings.limiterThresholdDB ?? Self.defaultThreshold, ceiling = settings.limiterCeilingDB ?? 0
        DialogFrame(title: "LIMIT", subtitle: bus.name, width: 500, accessory: {
            Button(L10n.text("リセット")) { appState.setLimiterValues(bus: bus, threshold: Self.defaultThreshold, ceiling: 0) }.buttonStyle(.vm)
            Toggle("ON", isOn: Binding(get: { settings.isLimiterEnabled ?? true }, set: { appState.setBusLimiter(bus: bus, enabled: $0) })).fixedSize()
        }) {
            VStack(alignment: .leading, spacing: 14) {
                SettingsRow(title: "Lookahead") {
                    VMPicker("Lookahead", selection: Binding(get: { settings.limiterLookaheadMS ?? 0 }, set: { appState.setLimiterLookahead(bus: bus, milliseconds: $0) }),
                             options: [(0.0, "Off · 0 ms")] + [1.0, 3, 5, 10, 20].map { ($0, "\(Int($0)) ms") }, width: 130).disabled(appState.lowLatencyEnabled)
                }
                if appState.lowLatencyEnabled { SettingsNote(L10n.text("低遅延モード中は先読みを使いません。")) }
                row("Threshold", threshold, -36...0, Double(Self.defaultThreshold)) { appState.setLimiterValues(bus: bus, threshold: $0, ceiling: ceiling) }
                row("Ceiling", ceiling, -24...0, 0) { appState.setLimiterValues(bus: bus, threshold: threshold, ceiling: $0) }
                SettingsNote(L10n.text("先読みOFFはソフトニー波形制限。ONは左右連動のピーク検出と50 msリリースで音量を制御します。指定時間の遅延が加わります。True Peak制限ではありません。"))
            }.padding(18)
        }
    }
}

struct BusOrderSettingsView: View {
    @ObservedObject var appState: AppState
    var body: some View {
        DialogFrame(title: L10n.text("信号順序"), subtitle: L10n.text("全出力バス共通"), width: 520, accessory: {
            Button(L10n.text("リセット")) { appState.setBusEQPosition(.beforeLimiter) }.buttonStyle(.vm)
        }) {
            VStack(alignment: .leading, spacing: 14) {
                SignalOrderEditor(appState: appState)
                SettingsNote(L10n.text("INSERTの後とLIMITの前は同じ位置です。EQはINSERT群の途中には入りません。変更時は音声が一時停止します。"))
            }.padding(18)
        }
    }
}

/// Current stage order as a chain, with the EQ position below it.
struct SignalOrderEditor: View {
    @ObservedObject var appState: AppState
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                ForEach(Array(appState.busProcessingOrder.enumerated()), id: \.offset) { index, stage in
                    if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(VMTheme.textSecondary) }
                    Text(stage.title).font(VMTheme.font(10, .bold)).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(stage == .eq ? VMTheme.onText : VMTheme.textPrimary)
                        .frame(maxWidth: .infinity).frame(height: 24).background(stage == .eq ? VMTheme.on : VMTheme.raised, in: VMTheme.shape)
                }
            }
            SettingsRow(title: L10n.text("EQの位置")) {
                VMPicker(L10n.text("EQの位置"), selection: Binding(get: { appState.busEQPosition }, set: { appState.setBusEQPosition($0) }),
                         options: BusEQPosition.allCases.map { ($0, $0.title) }, width: 230)
            }
        }
    }
}
