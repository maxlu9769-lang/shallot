import SwiftUI

/// All official printers with their nozzle sizes.
struct PrinterPicker: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView { PrinterGrid().padding() }
                // What a change does to the settings is said while this window covers the rest.
                .overlay(alignment: .bottom) { NoticeBanner().padding(16) }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("选择打印机").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink { PrinterSettings() } label: { Label("打印机参数", systemImage: "slider.horizontal.3") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .presentationSizing(.page)
    }
}

struct PrinterGrid: View {
    @Environment(SliceDocument.self) private var document

    var body: some View {
        if document.printers.isEmpty { ProgressView().frame(maxWidth: .infinity, minHeight: 240) }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 16)], spacing: 16) {
            ForEach(document.printers) { printer in card(printer) }
        }
    }

    private func card(_ printer: PrinterModelItem) -> some View {
        let current = document.state.presets.printer
        let selected = printer.variants.contains { $0.name == current.name }
        return VStack(spacing: 10) {
            if let image = UIImage(contentsOfFile: EngineLibrary.resources.appendingPathComponent(printer.cover).path) {
                Image(uiImage: image).resizable().scaledToFit().frame(height: 110)
            } else {
                Image(systemName: "printer").font(.system(size: 54, weight: .light)).frame(height: 110).foregroundStyle(.secondary)
            }
            Text(printer.model).font(.headline).multilineTextAlignment(.center)
            HStack(spacing: 4) {
                ForEach(printer.variants.sorted { $0.nozzle < $1.nozzle }) { variant in
                    let isOn = variant.name == current.name
                    Button { document.selectPreset("printer", variant.name) } label: { Text(variant.nozzle).fixedSize() }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                        .tint(isOn ? Color.accentColor : .secondary)
                        .accessibilityLabel("\(printer.model) \(variant.nozzle) 毫米喷嘴")
                }
            }
        }
        .padding(.vertical).padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 220)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
        .overlay { if selected { RoundedRectangle(cornerRadius: 20).strokeBorder(.tint, lineWidth: 2.5) } }
        // The card stands for the nozzle nearly every printer comes with.
        .contentShape(.rect(cornerRadius: 20))
        .onTapGesture {
            guard !selected, let variant = printer.variants.first(where: { $0.nozzle == "0.4" }) ?? printer.variants.first else { return }
            document.selectPreset("printer", variant.name)
        }
    }
}

/// Machine limits, retraction and the printer's own G-code.
private struct PrinterSettings: View {
    @Environment(SliceDocument.self) private var document
    @State private var isNaming = false
    @State private var name = ""

    var body: some View {
        let printer = document.state.presets.printer
        List {
            Section {
                ForEach(document.layout.printer) { page in
                    let title = page.title.isEmpty ? loc("挤出机") : page.title
                    NavigationLink(title) {
                        SettingsPage(groups: page.groups, scope: "printer")
                            .background(Color(.systemGroupedBackground))
                            .navigationTitle(title)
                    }
                }
            } header: { Text(printer.label) } footer: { Text("这些参数决定机器怎么运动。改错起始或结束 G-code 可能损坏打印机。") }
            if printer.dirty {
                Section {
                    Button("另存为预设") { name = loc("\(printer.label) 自定义"); isNaming = true }
                    Button("放弃修改", role: .destructive) { document.run("preset.discard", ["type": "printer"]) }
                }
            }
        }
        .navigationTitle("打印机参数").navigationBarTitleDisplayMode(.inline)
        .alert("保存打印机预设", isPresented: $isNaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { document.savePreset("printer", name: name) }
        }
    }
}

/// Material, colour and every filament setting of one slot.
struct FilamentEditor: View {
    @Environment(SliceDocument.self) private var document
    @Environment(\.dismiss) private var dismiss
    let slot: Int

    @State private var isNaming = false
    @State private var name = ""

    private var filament: PresetsState.Filament? { document.state.presets.filaments.first { $0.slot == slot } }

    var body: some View {
        NavigationStack {
            List {
                if let filament {
                    Section {
                        NavigationLink {
                            FilamentPresetList(slot: slot)
                        } label: {
                            LabeledContent("材料") { Text(filament.label) }
                        }
                        ColorPicker("颜色", selection: Binding(get: { RGBA(hex: filament.colour).color },
                                                              set: { document.run("filament.colour", ["slot": slot, "colour": RGBA(UIColor($0)).hex]) }), supportsOpacity: false)
                    }
                    Section("材料参数") {
                        ForEach(document.layout.filament) { page in
                            NavigationLink(page.title) {
                                SettingsPage(groups: page.groups, scope: "filament")
                                    .background(Color(.systemGroupedBackground))
                                    .navigationTitle(page.title)
                            }
                        }
                    }
                    if filament.dirty == true {
                        Section {
                            Button("另存为预设") { name = loc("\(filament.label) 自定义"); isNaming = true }
                            Button("放弃修改", role: .destructive) { document.run("preset.discard", ["type": "filament"]) }
                        }
                    }
                }
            }
            .navigationTitle("耗材 \(slot + 1)").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .onAppear { document.run("filament.focus", ["slot": slot]) }
        .alert("保存材料预设", isPresented: $isNaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { document.savePreset("filament", name: name) }
        }
    }
}

private struct FilamentPresetList: View {
    @Environment(SliceDocument.self) private var document
    @Environment(\.dismiss) private var dismiss
    let slot: Int
    @State private var search = ""

    var body: some View {
        let presets = document.presets("filament").filter { search.isEmpty || $0.label.localizedCaseInsensitiveContains(search) || $0.filamentType?.localizedCaseInsensitiveContains(search) == true }
        let current = document.state.presets.filaments.first { $0.slot == slot }?.preset
        List {
            section(loc("我的预设"), presets.filter { !$0.system }, current)
            let vendors = Dictionary(grouping: presets.filter(\.system)) { $0.vendor ?? loc("其他") }
            ForEach(vendors.keys.sorted { ($0 == "Bambu Lab" ? "" : $0) < ($1 == "Bambu Lab" ? "" : $1) }, id: \.self) { vendor in
                section(vendor, vendors[vendor] ?? [], current)
            }
        }
        .searchable(text: $search, prompt: "搜索材料")
        .navigationTitle("选择材料")
    }

    @ViewBuilder private func section(_ title: String, _ items: [PresetItem], _ current: String?) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { preset in
                    Button {
                        document.selectPreset("filament", preset.name, slot: slot)
                        dismiss()
                    } label: {
                        HStack {
                            Text(preset.label)
                            Spacer()
                            Text(preset.filamentType ?? "").foregroundStyle(.secondary)
                            if preset.name == current { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
    }
}
