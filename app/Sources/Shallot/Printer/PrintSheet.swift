import SwiftUI
import simd

/// Last check before printing: what, on which printer, from which trays.
struct PrintSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(SliceDocument.self) private var document
    @Environment(\.dismiss) private var dismiss
    let plate: Int

    @State private var job = PrintJob()
    @State private var name = ""
    @State private var options = PrintOptions()
    /// Project filament slot -> index into the tray list.
    @State private var choice: [Int: Int] = [:]
    @State private var showsSetup = false

    @AppStorage("print.timelapse") private var timelapse = true
    @AppStorage("print.bedLeveling") private var bedLeveling = true
    @AppStorage("print.flowCali") private var flowCali = false
    @AppStorage("print.vibrationCali") private var vibrationCali = false

    private var printer: PrinterStore { app.printer }
    private var trays: [AmsSlot] { printer.snapshot.ams }
    private var slice: SliceInfo? { document.state.plates.indices.contains(plate) ? document.state.plates[plate].validSlice : nil }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
            Form {
                if let slice { summary(slice) }
                printerSection
                // Up here, where it is seen without scrolling.
                if job.stage != .idle { statusSection.id("status") }
                if let slice, printer.isLive { filamentSection(slice) }
                Section("选项") {
                    Toggle("延时摄影", isOn: $timelapse)
                    Toggle("打印前自动调平", isOn: $bedLeveling)
                    Toggle("流量校准", isOn: $flowCali)
                    Toggle("振动补偿校准", isOn: $vibrationCali)
                }
                .disabled(job.isRunning)
            }
            .animation(.default, value: job.stage == .idle)
            .onChange(of: job.stage) { withAnimation { reader.scrollTo("status", anchor: .center) } }
            }
            .navigationTitle("打印").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭", systemImage: "xmark") { dismiss() }.disabled(job.isRunning) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(job.stage == .done ? "完成" : "开始打印") { job.stage == .done ? dismiss() : start() }
                        .buttonStyle(.glassProminent)
                        .disabled(job.stage != .done && !canStart)
                }
            }
            .interactiveDismissDisabled(job.isRunning)
        }
        .onAppear { name = document.state.title; matchTrays() }
        .onChange(of: trays) { matchTrays() }
        .sheet(isPresented: $showsSetup) { PrinterSetup() }
    }

    private var canStart: Bool { slice != nil && printer.isLive && !printer.isJobActive && !job.isRunning && mismatch == nil && missing.isEmpty && !name.isEmpty }

    private var mismatch: String? { printer.mismatch(with: document.state.presets.printer) }

    // MARK: Sections

    private func summary(_ slice: SliceInfo) -> some View {
        Section {
            TextField("任务名称", text: $name)
            LabeledContent("预计时间", value: ResultSidebar.duration(slice.seconds))
            LabeledContent("耗材", value: String(format: "%.1f g", slice.grams))
        }
    }

    private var printerSection: some View {
        Section("打印机") {
            LabeledContent(printer.displayName) { Text(printer.stateText).foregroundStyle(printer.isLive ? .green : .secondary) }
            if !printer.profile.isConfigured { Button("添加打印机") { showsSetup = true } }
            else if !printer.isLive { Button("重新连接") { printer.connect() } }
            if let mismatch { Label(mismatch, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red) }
            if printer.isJobActive { Label("打印机正在工作，结束后才能开始新任务", systemImage: "hourglass").foregroundStyle(.orange) }
        }
    }

    @ViewBuilder private func filamentSection(_ slice: SliceInfo) -> some View {
        Section {
            Toggle("从 AMS 供料", isOn: $options.useAMS).disabled(trays.isEmpty)
            if options.useAMS {
                ForEach(slice.filaments) { filament in
                    Picker(selection: Binding(get: { choice[filament.slot] ?? -1 }, set: { choice[filament.slot] = $0 })) {
                        Text("未选择").tag(-1)
                        ForEach(Array(trays.enumerated()), id: \.element.key) { index, tray in
                            Text(tray.isEmpty ? "\(tray.displayName) 空" : "\(tray.displayName) · \(tray.material)").tag(index)
                        }
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(filament.type)
                                    if let left = tray(for: filament)?.grams { Text("需要 \(Self.grams(filament.grams)) g，约剩 \(left) g").font(.footnote).foregroundStyle(.secondary) }
                                    else { Text("\(Self.grams(filament.grams)) g").font(.footnote).foregroundStyle(.secondary) }
                                }
                            } icon: { FilamentSwatch(colour: filament.colour, number: filament.slot + 1) }
                            Spacer()
                            if let tray = tray(for: filament), !tray.isEmpty {
                                FilamentSwatch(colour: tray.color, size: 20)
                            }
                        }
                    }
                    if let tray = tray(for: filament) {
                        ForEach([warning(filament, tray), shortage(tray, slice)].compactMap(\.self), id: \.self) {
                            Label($0, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
                        }
                    }
                }
            }
        } header: { Text("耗材") } footer: {
            if options.useAMS, !missing.isEmpty { Text("还有耗材没有选择料盘") }
            else if !options.useAMS { Text("使用外挂料架上的耗材") }
        }
        .disabled(job.isRunning)
    }

    private var statusSection: some View {
        Section {
            switch job.stage {
            case .failed(let reason): Label(reason, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            case .done: Label(job.text, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .uploading: ProgressView(value: job.progress) { Text(job.text) }
            default: HStack { ProgressView(); Text(job.text) }
            }
        }
    }

    // MARK: Trays

    private var missing: [Int] {
        guard options.useAMS, let slice else { return [] }
        return slice.filaments.map(\.slot).filter { slot in !(choice[slot].map { trays.indices.contains($0) && !trays[$0].isEmpty } ?? false) }
    }

    /// Same material first, then the closest colour. Choices made by hand stay.
    private func matchTrays() {
        guard let slice else { return }
        if trays.allSatisfy(\.isEmpty) { options.useAMS = false; return }
        if choice.isEmpty { options.useAMS = true }
        for filament in slice.filaments where choice[filament.slot] == nil {
            let wanted = RGBA(hex: filament.colour).value
            let candidates = trays.indices.filter { !trays[$0].isEmpty && trays[$0].material.uppercased() == filament.type.uppercased() }
            choice[filament.slot] = candidates.min { a, b in
                simd_distance(RGBA(hex: trays[a].color).value, wanted) < simd_distance(RGBA(hex: trays[b].color).value, wanted)
            }
        }
    }

    private static func grams(_ value: Double) -> String { String(format: "%.1f", value) }

    private func tray(for filament: SliceInfo.Filament) -> AmsSlot? {
        choice[filament.slot].flatMap { trays.indices.contains($0) ? trays[$0] : nil }
    }

    /// Whether a spool will run out. Several filaments of the project can share it.
    private func shortage(_ tray: AmsSlot, _ slice: SliceInfo) -> String? {
        guard let left = tray.grams else { return nil }
        let needed = slice.filaments.filter { self.tray(for: $0)?.key == tray.key }.reduce(0) { $0 + $1.grams }
        // The printer's number is an estimate; upstream allows the same 5 %.
        guard Double(left) < needed * 0.95 else { return nil }
        return loc("耗材可能不够：共需要 \(Self.grams(needed)) g，\(tray.displayName) 大约只剩 \(left) g")
    }

    private func warning(_ filament: SliceInfo.Filament, _ tray: AmsSlot) -> String? {
        if tray.isEmpty { return loc("\(tray.displayName) 是空的") }
        if tray.material.uppercased() != filament.type.uppercased() { return loc("切片用的是 \(filament.type)，\(tray.displayName) 里是 \(tray.material)") }
        return nil
    }

    private func start() {
        var options = options
        options.timelapse = timelapse
        options.bedLeveling = bedLeveling
        options.flowCali = flowCali
        options.vibrationCali = vibrationCali
        options.plateIndex = plate
        options.bedType = Self.firmwareBedType(document.state.presets.bedType)
        options.trays = document.state.presets.filaments.map { filament in
            guard options.useAMS, slice?.filaments.contains(where: { $0.slot == filament.slot }) == true, let index = choice[filament.slot], trays.indices.contains(index) else { return nil }
            return .init(ams: trays[index].unit, slot: trays[index].id)
        }
        Task { await job.send(document, to: printer, name: name, options: options) }
    }

    private static func firmwareBedType(_ value: String) -> String {
        switch value {
        case "Cool Plate": "cool_plate"
        case "Engineering Plate": "eng_plate"
        case "High Temp Plate": "hot_plate"
        case "Textured PEI Plate": "textured_plate"
        case "Supertack Plate", "Cool Plate (SuperTack)", "Bambu Cool Plate SuperTack": "supertack_plate"
        default: "auto"
        }
    }
}

/// Address, serial number and access code, as shown on the printer's screen.
struct PrinterSetup: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var profile = PrinterProfile()

    var body: some View {
        NavigationStack {
            Form {
                Section { PrinterFields(profile: $profile) } footer: { PrinterFields.help }
                if app.printer.profile.isConfigured {
                    Section { Button("移除这台打印机", role: .destructive) { app.printer.forget(); dismiss() } }
                }
            }
            .navigationTitle("打印机").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("连接") { app.printer.update(profile); dismiss() }.disabled(!profile.isConfigured) }
            }
        }
        .onAppear { profile = app.printer.profile }
    }
}

struct PrinterFields: View {
    @Binding var profile: PrinterProfile
    @FocusState private var field: Field?
    private enum Field: Int { case host, serial, code, name }

    static let help = Text("在打印机屏幕的「设置 → 网络」里可以看到 IP 地址和访问码，序列号在「设置 → 设备」。iPad 要和打印机在同一个网络，打印机要开启局域网模式和开发者模式。访问码只保存在这台 iPad 上。")

    var body: some View {
        Group {
            TextField("IP 地址", text: $profile.host).keyboardType(.numbersAndPunctuation).focused($field, equals: .host)
            TextField("序列号", text: $profile.serial).textInputAutocapitalization(.characters).focused($field, equals: .serial)
            SecureField("访问码", text: $profile.accessCode).focused($field, equals: .code)
            TextField("名称（可不填）", text: $profile.name).focused($field, equals: .name)
        }
        .autocorrectionDisabled()
        .submitLabel(.next)
        .onSubmit { field = field.flatMap { Field(rawValue: $0.rawValue + 1) } }
    }
}
