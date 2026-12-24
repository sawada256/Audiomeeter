import SwiftUI

struct StereoPanView: View {
    @ObservedObject var appState: AppState
    let strip: StripID
    private var value: Float { appState.strips[strip]?.pan ?? 0 }
    var body: some View {
        HStack(spacing: 4) {
            Text(L10n.text("PAN")).font(VMTheme.fontLabel).foregroundStyle(VMTheme.textSecondary)
            VMSlider(value: Binding(get: { Double(value) }, set: { appState.setStripPan(strip: strip, pan: Float($0)) }), range: -1...1, neutral: 0, origin: 0,
                     label: L10n.text("PAN"), text: StereoPanControl.label(value), snap: { Double(StereoPanControl.normalized(Float($0))) })
            Text(StereoPanControl.label(value)).font(VMTheme.font(9, .semibold, digits: true)).foregroundStyle(VMTheme.textPrimary).frame(width: 26, alignment: .trailing)
        }.frame(height: 20)
        .help(L10n.text("左右のバランス。中央付近でスナップ、ダブルクリックで中央"))
    }
}
