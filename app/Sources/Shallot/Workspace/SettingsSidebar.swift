import SwiftUI

/// Left column while editing: printer, filaments and process on top, the
/// process settings below as pages that are swiped sideways.
struct SettingsSidebar: View {
    @Environment(SliceDocument.self) private var document
    var close: () -> Void

    @State private var search = ""
    @State private var isSearching = false
    @State private var page = ""
    @State private var isPerObject = false
    @State private var showsPrinters = false
    @State private var filamentSlot: Int?
    @FocusState private var searchFocused: Bool

    private var scope: String {
        guard isPerObject, let object = document.selectedInstances.first?.object else { return "print" }
        return "object:\(object.id)"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !isSearching {
                VStack(spacing: 8) {
                    PrinterRows(showsPrinters: $showsPrinters)
                    FilamentRows(editing: $filamentSlot)
                    ProcessRows(isPerObject: $isPerObject)
                }
                .padding(.horizontal, 12)
                PageTitles(pages: pages, selection: $page)
                TabView(selection: $page) {
                    ForEach(pages) { page in
                        SettingsPage(groups: page.groups, scope: scope).tag(page.title)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            } else {
                SettingsPage(groups: matches, scope: scope)
                    .overlay { if matches.isEmpty, !search.isEmpty { ContentUnavailableView.search(text: search) } }
            }
        }
        .onAppear { if page.isEmpty { page = pages.first?.title ?? "" } }
        .onChange(of: document.layout.print.count) { if page.isEmpty { page = pages.first?.title ?? "" } }
        .onChange(of: document.selection.isEmpty) { _, empty in if empty { isPerObject = false } }
        .sheet(isPresented: $showsPrinters) { PrinterPicker() }
        .sheet(item: Binding(get: { filamentSlot.map(SlotID.init) }, set: { filamentSlot = $0?.id })) { slot in FilamentEditor(slot: slot.id) }
    }

    private var header: some View {
        HStack(spacing: 4) {
            if isSearching {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索参数", text: $search).focused($searchFocused).autocorrectionDisabled()
                }
                .padding(.horizontal, 12).frame(height: 38).background(.fill.tertiary, in: .capsule)
                Button("取消") { search = ""; isSearching = false }.padding(.horizontal, 8)
            } else {
                Text("参数").font(.headline).padding(.leading, 8)
                Spacer()
                Button("搜索参数", systemImage: "magnifyingglass") { isSearching = true; searchFocused = true }.modifier(PanelButton())
                Button("收起", systemImage: "sidebar.leading", action: close).modifier(PanelButton())
            }
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }

    private struct SlotID: Identifiable { var id: Int }

    private var pages: [SettingsLayout.Page] { document.layout.print }

    private var matches: [SettingsLayout.Group] {
        pages.flatMap { page in
            page.groups.compactMap { group in
                let lines = group.lines.filter { line in
                    line.title?.localizedCaseInsensitiveContains(search) == true || line.keys.contains { key in
                        key.localizedCaseInsensitiveContains(search) || document.schema[key].map { info in
                            info.label.localizedCaseInsensitiveContains(search) || info.fullLabel?.localizedCaseInsensitiveContains(search) == true
                        } ?? false
                    }
                }
                return lines.isEmpty ? nil : SettingsLayout.Group(title: "\(page.title) · \(group.title)", lines: lines)
            }
        }
    }
}

// MARK: - Printer, filament, process

struct PanelButton: ViewModifier {
    func body(content: Content) -> some View {
        content.labelStyle(.iconOnly).buttonStyle(.plain).font(.body.weight(.medium)).frame(width: 44, height: 40).contentShape(.rect).hoverEffect(.highlight)
    }
}

/// A row that opens something: the look of a list cell without a list around it.
private struct PanelRow<Trailing: View>: View {
    var title: String
    var symbol: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 24)
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            trailing
            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.tertiary)
        }
        .font(.subheadline)
        .padding(.horizontal, 12).frame(height: 42)
        .contentShape(.rect)
    }
}

private struct PrinterRows: View {
    @Environment(SliceDocument.self) private var document
    @Binding var showsPrinters: Bool

    var body: some View {
        let presets = document.state.presets
        VStack(spacing: 0) {
            Button { showsPrinters = true } label: {
                PanelRow(title: presets.printer.model.isEmpty ? presets.printer.label : presets.printer.model, symbol: "printer") {
                    Text("\(presets.printer.nozzle) mm").foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("打印机，\(presets.printer.model)")
            Divider().padding(.leading, 46)
            Menu {
                ForEach(presets.bedTypes) { bed in
                    Button { document.run("bed.type", ["value": bed.value]) } label: {
                        if bed.value == presets.bedType { Label(bed.label, systemImage: "checkmark") } else { Text(bed.label) }
                    }
                }
            } label: {
                PanelRow(title: presets.bedTypes.first { $0.value == presets.bedType }?.label ?? loc("打印板"), symbol: "square.grid.3x3") { EmptyView() }
            }
            .menuOrder(.fixed)
        }
        .buttonStyle(.plain)
        .background(.fill.quaternary, in: .rect(cornerRadius: 14))
    }
}

private struct FilamentRows: View {
    @Environment(SliceDocument.self) private var document
    @Environment(AppModel.self) private var app
    @Binding var editing: Int?

    var body: some View {
        let filaments = document.state.presets.filaments
        VStack(spacing: 6) {
            HStack(spacing: 0) {
                Text("耗材").font(.footnote.weight(.medium)).foregroundStyle(.secondary).padding(.leading, 8)
                Spacer()
                if !app.printer.snapshot.ams.isEmpty {
                    Button("从 AMS 同步", systemImage: "arrow.triangle.2.circlepath") { app.syncFilamentsFromPrinter() }.modifier(PanelButton())
                }
                Button("添加耗材", systemImage: "plus") { document.run("filament.add", ["colour": FilamentSwatch.next(filaments.count)]) }
                    .modifier(PanelButton()).disabled(filaments.count >= 16)
            }
            .frame(height: 30)
            // Two columns, like the desktop; four slots of an AMS need two rows.
            LazyVGrid(columns: filaments.count == 1 ? [GridItem(.flexible())] : [GridItem(.flexible(), spacing: 6), GridItem(.flexible())], spacing: 6) {
                ForEach(filaments) { filament in
                    Button { editing = filament.slot } label: {
                        HStack(spacing: 8) {
                            FilamentSwatch(colour: filament.colour, number: filaments.count > 1 ? filament.slot + 1 : nil)
                            Text(filament.label.replacing("Bambu ", with: "")).font(.subheadline).lineLimit(1).minimumScaleFactor(0.8)
                            Spacer(minLength: 0)
                            if filament.dirty == true { ModifiedDot() }
                        }
                        .padding(.horizontal, 10).frame(height: 42)
                        .background(.fill.quaternary, in: .rect(cornerRadius: 14))
                        .contentShape(.rect(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("耗材 \(filament.slot + 1)，\(filament.label)")
                    .contextMenu {
                        Button("编辑", systemImage: "slider.horizontal.3") { editing = filament.slot }
                        if filaments.count > 1 { Button("删除", systemImage: "trash", role: .destructive) { document.run("filament.remove", ["slot": filament.slot]) } }
                    }
                }
            }
        }
    }
}

/// Marks a preset with unsaved changes.
struct ModifiedDot: View {
    var body: some View { Circle().fill(.tint).frame(width: 7, height: 7).accessibilityLabel("已修改") }
}

struct FilamentSwatch: View {
    var colour: String
    var number: Int?
    var size: CGFloat = 24

    var body: some View {
        let rgba = RGBA(hex: colour)
        let bright = rgba.value.x * 0.3 + rgba.value.y * 0.59 + rgba.value.z * 0.11 > 0.6
        Circle().fill(rgba.color)
            .overlay { Circle().strokeBorder(.primary.opacity(0.15)) }
            .overlay { if let number { Text("\(number)").font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(bright ? .black : .white) } }
            .frame(width: size, height: size)
    }

    static func next(_ index: Int) -> String { ["#00AE42", "#F4EE2A", "#0A2CA5", "#D32941", "#F55A74", "#A03CF7", "#46A8F9", "#F98C36"][index % 8] }
}

private struct ProcessRows: View {
    @Environment(SliceDocument.self) private var document
    @Binding var isPerObject: Bool
    @State private var isNaming = false
    @State private var name = ""

    var body: some View {
        let process = document.state.presets.process
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                Menu {
                    ForEach(document.presets("process")) { preset in
                        Button { document.selectPreset("process", preset.name) } label: {
                            if preset.name == process.name { Label(preset.label, systemImage: "checkmark") } else { Text(preset.label) }
                        }
                    }
                } label: {
                    PanelRow(title: process.label, symbol: "slider.horizontal.3") { if process.dirty { ModifiedDot() } }
                }
                .menuOrder(.fixed)
                .buttonStyle(.plain)
                .accessibilityLabel("工艺，\(process.label)")
                if process.dirty {
                    Menu("管理修改", systemImage: "ellipsis") {
                        Button("另存为预设…", systemImage: "square.and.arrow.down") { name = loc("\(process.label) 自定义"); isNaming = true }
                        if process.user { Button("保存到当前预设", systemImage: "checkmark") { document.savePreset("process", name: process.name) } }
                        Button("放弃全部修改", systemImage: "arrow.uturn.backward", role: .destructive) { document.run("preset.discard", ["type": "process"]) }
                    }
                    .modifier(PanelButton())
                }
            }
            .background(.fill.quaternary, in: .rect(cornerRadius: 14))
            if !document.selection.isEmpty {
                Picker("参数范围", selection: $isPerObject) { Text("全部模型").tag(false); Text("只改所选模型").tag(true) }
                    .pickerStyle(.segmented)
            }
        }
        .alert("保存工艺预设", isPresented: $isNaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { document.savePreset("process", name: name) }
        }
    }
}

// MARK: - Pages

/// Small headings above the pages; the current one is underlined by the tint.
private struct PageTitles: View {
    let pages: [SettingsLayout.Page]
    @Binding var selection: String

    var body: some View {
        // Evenly spread where the language is short enough, otherwise scrolled sideways.
        ViewThatFits(in: .horizontal) {
            titles(spacing: 10).padding(.horizontal, 12)
            ScrollViewReader { reader in
                ScrollView(.horizontal) { titles(spacing: 18).padding(.horizontal, 18) }
                    .scrollIndicators(.hidden)
                    .onChange(of: selection, initial: true) { withAnimation(.snappy) { reader.scrollTo(selection, anchor: .center) } }
            }
        }
        Divider()
    }

    private func titles(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(pages) { page in
                Button { withAnimation(.snappy) { selection = page.title } } label: {
                    Text(page.title)
                        .font(.subheadline.weight(selection == page.title ? .semibold : .regular))
                        .foregroundStyle(selection == page.title ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .lineLimit(1).fixedSize()
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .overlay(alignment: .bottom) { if selection == page.title { Capsule().fill(.tint).frame(width: 22, height: 3) } }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == page.title ? .isSelected : [])
                .id(page.title)
            }
        }
    }
}

/// Groups of options as a native list. Used for every scope.
struct SettingsPage: View {
    @Environment(SliceDocument.self) private var document
    let groups: [SettingsLayout.Group]
    let scope: String

    var body: some View {
        let settings = document.settings(scope)
        List {
            ForEach(groups) { group in
                let lines = group.lines.compactMap { line -> SettingsLayout.Line? in
                    let keys = line.keys.filter { !settings.hidden.contains($0) && document.schema[$0] != nil && (settings.values[$0] ?? settings.base[$0]) != nil }
                    return keys.isEmpty ? nil : SettingsLayout.Line(title: line.title, keys: keys)
                }
                if !lines.isEmpty {
                    Section(group.title) {
                        ForEach(lines) { line in
                            if line.keys.count > 1, let title = line.title { Text(title).font(.subheadline.weight(.medium)).listRowSeparator(.hidden, edges: .bottom) }
                            ForEach(line.keys, id: \.self) { key in
                                OptionRow(key: key, info: document.schema[key]!, scope: scope, settings: settings, title: line.keys.count == 1 ? line.title : nil)
                                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 12))
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 6, for: .scrollContent)
        .contentMargins(.horizontal, 12, for: .scrollContent)
        .listSectionSpacing(14)
        .environment(\.defaultMinListRowHeight, 44)
    }
}

/// One option with the control that fits its type.
struct OptionRow: View {
    @Environment(SliceDocument.self) private var document
    let key: String
    let info: OptionInfo
    let scope: String
    let settings: ScopeSettings
    var title: String?

    @State private var showsHelp = false
    @State private var isEditingText = false

    private var value: OptionValue { settings.values[key] ?? settings.base[key] ?? .single("") }
    private var isChanged: Bool { settings.changed.contains(key) }
    private var isDisabled: Bool { settings.disabled.contains(key) || info.readonly }

    var body: some View {
        HStack(spacing: 8) {
            Button { showsHelp = true } label: {
                Text(title ?? info.label)
                    .foregroundStyle(isChanged ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showsHelp) { help }
            if isChanged {
                Button("还原", systemImage: "arrow.uturn.backward") { document.resetOption(key, scope: scope) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).font(.footnote)
            }
            Spacer(minLength: 4)
            control.disabled(isDisabled)
        }
        .font(.subheadline)
        .opacity(isDisabled ? 0.45 : 1)
    }

    private func write(_ text: String) { document.setOption(key, text, scope: scope, list: value.isList) }

    @ViewBuilder private var control: some View {
        let text = value.text
        switch info.type {
        case .bool:
            Toggle(info.label, isOn: Binding(get: { text == "1" }, set: { write($0 ? "1" : "0") })).labelsHidden()
        case .enumeration:
            Picker(info.label, selection: Binding(get: { text }, set: write)) {
                ForEach(info.enumValues ?? [text], id: \.self) { Text(info.enumLabel($0)).tag($0) }
            }
            .labelsHidden().pickerStyle(.menu).tint(.secondary)
        case .float, .int, .percent:
            if text == "nil" {
                Button("跟随打印机") { write(settings.base[key]?.text == "nil" ? "0" : settings.base[key]?.text ?? "0") }.buttonStyle(.bordered).buttonBorderShape(.capsule)
            } else {
                NumberField(value: number(text), unit: info.type == .percent ? "%" : info.unit ?? "", decimals: info.type == .int ? 0 : 3, range: range, step: step) { next in
                    write(NumberField.text(next, info.type == .int ? 0 : 4) + (info.type == .percent ? "%" : ""))
                }
            }
        case .floatOrPercent:
            let percent = text.hasSuffix("%")
            NumberField(value: number(text), unit: percent ? "%" : "mm", decimals: 3, range: 0...10000, step: percent ? 5 : 0.05,
                        isPercent: Binding(get: { percent }, set: { write(NumberField.text(number(text), 4) + ($0 ? "%" : "")) })) { next in
                write(NumberField.text(next, 4) + (percent ? "%" : ""))
            }
        case .string, .points, .other:
            Button(text.isEmpty ? loc("未设置") : text.replacing("\\n", with: " ")) { isEditingText = true }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).lineLimit(1).frame(maxWidth: 170, alignment: .trailing)
                .sheet(isPresented: $isEditingText) { TextOptionEditor(title: info.label, initial: text, isCode: info.multiline || key.hasSuffix("gcode"), commit: write) }
        }
    }

    private func number(_ text: String) -> Double { Double(text.replacing("%", with: "")) ?? 0 }
    private var range: ClosedRange<Double> {
        let low = info.min ?? -100_000, high = info.max ?? 100_000
        return low <= high ? low...high : low...low
    }
    private var step: Double {
        switch info.type {
        case .int: 1
        case .percent: 5
        default: number(value.text) < 2 ? 0.02 : number(value.text) < 20 ? 0.5 : 10
        }
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(info.fullLabel ?? info.label).font(.headline)
            if let tooltip = info.tooltip { Text(tooltip).font(.subheadline).foregroundStyle(.secondary) }
            if isChanged, let base = settings.base[key] {
                Text("系统预设：\(info.enumLabel(base.text))\(info.unit.map { " " + $0 } ?? "")").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding()
        .presentationCompactAdaptation(.popover)
    }
}

private struct TextOptionEditor: View {
    let title: String
    let initial: String
    let isCode: Bool
    let commit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .font(isCode ? .system(.body, design: .monospaced) : .body)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .padding(.horizontal)
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { commit(encoded); dismiss() } }
                }
        }
        .onAppear { text = initial.replacing("\\n", with: "\n") }
    }

    private var encoded: String { text.replacing("\n", with: "\\n") }
}
