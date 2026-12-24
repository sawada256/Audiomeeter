import SwiftUI
import AppKit

struct PluginPickerView: View {
    @ObservedObject var appState: AppState
    let target: InsertTarget
    let position: InsertPosition
    @ObservedObject private var catalog = PluginCatalog.shared
    @State private var query = ""
    @State private var selection: String?
    @State private var showingErrors = false

    private var filtered: [PluginCatalogEntry] {
        catalog.entries.filter {
            query.isEmpty || "\($0.name) \($0.manufacturer) \($0.category)".localizedCaseInsensitiveContains(query)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private func insert(_ entry: PluginCatalogEntry) {
        DialogCenter.shared.close(.pluginPicker(target, position))
        appState.addInsert(target: target, position: position, path: entry.path, identifier: entry.identifier)
    }

    var body: some View {
        // Filter and sort once per update: the scan publishes progress for every plugin.
        let filtered = self.filtered
        let selected = filtered.first { $0.id == selection }
        return DialogFrame(title: L10n.text("VST3エフェクトを選択"), subtitle: "\(target.name) · \(position.rawValue)", width: 800, height: 580) {
            VStack(alignment: .leading, spacing: 10) {
                VMTextField(prompt: L10n.text("名称・メーカー・カテゴリで検索"), text: $query, icon: "magnifyingglass")
                PluginSelectionTable(entries: filtered, selection: $selection, activate: insert).clipped()
                    .overlay(VMTheme.shape.strokeBorder(VMTheme.panelBorder, lineWidth: 1))
                HStack(spacing: 8) {
                    if catalog.scanning { ProgressView().controlSize(.small) }
                    SettingsNote(catalog.progress).lineLimit(1)
                    Spacer()
                    if !catalog.failures.isEmpty { Button(L10n.text("読込エラー ({0})", [String(catalog.failures.count)])) { showingErrors.toggle() }.buttonStyle(.vmCompact) }
                    if catalog.scanning { Button(L10n.text("停止")) { catalog.cancel() }.buttonStyle(.vmCompact) }
                    else { Button(L10n.text("再スキャン")) { catalog.scan(force: true) }.buttonStyle(.vmCompact) }
                }
                if showingErrors {
                    ScrollView { Text(catalog.failures.joined(separator: "\n")).font(VMTheme.fontNote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(6) }
                        .frame(height: 90).background(VMTheme.grooveDark, in: VMTheme.shape)
                }
                SettingsNote(L10n.text("システム／ユーザーのVST3フォルダを検索します。楽器は一覧から除外します。ステレオ処理への対応は挿入時に確認します。"))
                HStack(spacing: 10) {
                    Button(L10n.text("ファイルから選択…"), action: chooseFile).buttonStyle(.vm)
                    Spacer()
                    SettingsNote(L10n.text("{0} エフェクト", [String(filtered.count)]))
                    Button(L10n.text("挿入")) { if let selected { insert(selected) } }.buttonStyle(.vmPrimary).keyboardShortcut(.defaultAction).disabled(selected == nil)
                }
            }.padding(18)
        }
        .task { catalog.scan() }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("ARM64 VST3エフェクトを選択")
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/VST3")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard url.pathExtension.lowercased() == "vst3" else { appState.audioError = L10n.text(".vst3プラグインを選択してください。"); return }
            DialogCenter.shared.close(.pluginPicker(target, position))
            appState.addInsert(target: target, position: position, path: url.path)
        }
    }
}

/// Native mouseDown selection avoids SwiftUI Table's pressure/context-menu gesture arbitration.
private struct PluginSelectionTable: NSViewRepresentable {
    let entries: [PluginCatalogEntry]
    @Binding var selection: String?
    let activate: (PluginCatalogEntry) -> Void
    final class ClickTable: NSTableView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        var rowSelected: ((Int) -> Void)?
        override func mouseDown(with event: NSEvent) {
            let row = row(at: convert(event.locationInWindow, from: nil))
            guard row >= 0 else { super.mouseDown(with: event); return }
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            rowSelected?(row)
            if event.clickCount == 2, let doubleAction { NSApp.sendAction(doubleAction, to: target, from: self) }
        }
        override func pressureChange(with event: NSEvent) {} // Firm clicks retain normal row selection.
    }
    final class Label: NSTextField {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: PluginSelectionTable
        init(_ owner: PluginSelectionTable) { self.owner = owner }
        func numberOfRows(in tableView: NSTableView) -> Int { owner.entries.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let entry = owner.entries[row]
            let text = tableColumn?.identifier.rawValue == "name" ? entry.name : tableColumn?.identifier.rawValue == "manufacturer" ? entry.manufacturer : entry.category
            let field = Label(labelWithString: text)
            field.isEditable = false; field.isSelectable = false
            field.lineBreakMode = .byTruncatingTail; field.toolTip = text
            field.font = VMTheme.nsFont(12); field.textColor = NSColor(theme: VMTheme.textPrimary)
            return field
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table = notification.object as? NSTableView else { return }
            owner.selection = owner.entries.indices.contains(table.selectedRow) ? owner.entries[table.selectedRow].id : nil
        }
        @objc func doubleClick(_ sender: NSTableView) {
            if owner.entries.indices.contains(sender.selectedRow) { owner.activate(owner.entries[sender.selectedRow]) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = ClickTable(frame: NSRect(x: 0, y: 0, width: 730, height: 310));
        table.rowSelected = { [weak coordinator = context.coordinator] row in
            guard let coordinator, coordinator.owner.entries.indices.contains(row) else { return }
            coordinator.owner.selection = coordinator.owner.entries[row].id
        }
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.allowsMultipleSelection = false; table.rowHeight = 25
        table.backgroundColor = NSColor(theme: VMTheme.grooveDark); table.style = .plain; table.cornerView = nil
        table.pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryClick)
        table.target = context.coordinator; table.doubleAction = #selector(Coordinator.doubleClick(_:))
        for (key, name, width) in [("name", L10n.text("名称"), 315.0), ("manufacturer", L10n.text("メーカー"), 180.0), ("category", L10n.text("カテゴリ"), 200.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key)); column.title = name; column.width = width
            table.addTableColumn(column)
        }
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.backgroundColor = NSColor(theme: VMTheme.grooveDark)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let changed = context.coordinator.owner.entries != entries
        context.coordinator.owner = self
        if changed {
            table.reloadData()
            table.frame.size.height = max(scroll.contentSize.height, CGFloat(entries.count) * table.rowHeight)
        }
        if let selection, let index = entries.firstIndex(where: { $0.id == selection }), table.selectedRow != index {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
    }
}
