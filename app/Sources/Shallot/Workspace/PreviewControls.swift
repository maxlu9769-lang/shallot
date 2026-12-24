import SwiftUI

/// Left column of the preview: what the slice will cost and what the colours mean.
struct ResultSidebar: View {
    @Environment(SliceDocument.self) private var document
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("切片结果").font(.headline).padding(.leading, 8)
                Spacer()
                Button("收起", systemImage: "sidebar.leading", action: close).modifier(PanelButton())
            }
            .padding(.horizontal, 10).padding(.top, 8)
            results
        }
    }

    @ViewBuilder private var results: some View {
        @Bindable var document = document
        if let slice = document.state.plate.validSlice {
            List {
                Section {
                    LabeledContent { Text(Self.duration(slice.seconds)).font(.title3.weight(.semibold)).foregroundStyle(.primary) } label: { Label("总时间", systemImage: "clock") }
                    LabeledContent { Text(String(format: "%.1f g · %.2f m", slice.grams, slice.metres)) } label: { Label("耗材", systemImage: "circle.dashed") }
                    LabeledContent { Text(String(slice.layers)) } label: { Label("层数", systemImage: "square.3.layers.3d") }
                    if slice.cost > 0 { LabeledContent { Text(slice.cost.formatted(.number.precision(.fractionLength(2)))) } label: { Label("成本", systemImage: "creditcard") } }
                    if slice.filamentChanges > 0 { LabeledContent { Text("\(slice.filamentChanges) 次") } label: { Label("换料", systemImage: "arrow.triangle.swap") } }
                }
                if slice.filaments.count > 1 {
                    Section("各耗材用量") {
                        ForEach(slice.filaments) { filament in
                            LabeledContent { Text(String(format: "%.1f g", filament.grams)) } label: {
                                Label { Text(filament.type) } icon: { FilamentSwatch(colour: filament.colour, number: filament.slot + 1, size: 22) }
                            }
                        }
                    }
                }
                Section("显示") {
                    Picker("颜色", selection: $document.pathColour) { ForEach(PathColour.allCases) { Text($0.title).tag($0) } }
                    Toggle("空驶路线", isOn: $document.showsTravel)
                    if document.pathColour != .role, document.pathColour != .filament { ScaleLegend(scheme: document.pathColour) }
                }
                Section("线型") {
                    ForEach(slice.roles.filter { $0.role != 19 || $0.seconds > 0 }) { role in
                        let hidden = document.hiddenRoles.contains(role.role)
                        Button { document.hiddenRoles.formSymmetricDifference([role.role]) } label: {
                            HStack {
                                RoundedRectangle(cornerRadius: 4).fill(PathStyle.color(role: role.role)).frame(width: 16, height: 16)
                                Text(role.name)
                                Spacer()
                                Text(Self.duration(role.seconds)).foregroundStyle(.secondary).monospacedDigit()
                                Image(systemName: hidden ? "eye.slash" : "eye").foregroundStyle(hidden ? .tertiary : .secondary).frame(width: 24)
                            }
                            .opacity(hidden ? 0.45 : 1)
                        }
                        .foregroundStyle(.primary)
                        .accessibilityValue(hidden ? "已隐藏" : "显示中")
                    }
                }
                if !slice.warnings.isEmpty {
                    Section("提醒") { ForEach(slice.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 6, for: .scrollContent)
            .contentMargins(.horizontal, 12, for: .scrollContent)
            .listSectionSpacing(14)
            .font(.subheadline)
        }
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 86400 { return loc("\(total / 86400)天\(total % 86400 / 3600)小时") }
        if total >= 3600 { return loc("\(total / 3600)小时\(total % 3600 / 60)分") }
        if total >= 60, total % 60 == 0 { return loc("\(total / 60)分钟") } // the printer reports whole minutes
        if total >= 60 { return loc("\(total / 60)分\(total % 60)秒") }
        return loc("\(total)秒")
    }
}

private struct ScaleLegend: View {
    let scheme: PathColour

    var body: some View {
        let range = PathStyle.lastRange
        VStack(spacing: 4) {
            LinearGradient(colors: ["#2959CC", "#1A9EC7", "#33B86B", "#B8C733", "#F59E24", "#DB382E"].map { RGBA(hex: $0).color }, startPoint: .leading, endPoint: .trailing)
                .frame(height: 10).clipShape(.capsule)
            HStack { Text(text(range.x)); Spacer(); Text(text((range.x + range.y) / 2)); Spacer(); Text(text(range.y)) }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func text(_ value: Float) -> String {
        let number = NumberField.text(Double(value), scheme == .height || scheme == .width ? 2 : 0)
        return switch scheme {
        case .speed: "\(number) mm/s"
        case .height, .width: "\(number) mm"
        case .flow: "\(number) mm³/s"
        case .fan: "\(number)%"
        case .temperature: "\(number)°C"
        case .layerTime: ResultSidebar.duration(Double(value))
        default: number
        }
    }
}

/// Vertical slider: bottom is the first layer, top the last. Everything up to
/// the chosen layer is shown.
struct LayerSlider: View {
    @Environment(SliceDocument.self) private var document
    @State private var isDragging = false

    private var count: Int { document.toolpath?.layers.count ?? 0 }

    var body: some View {
        if count > 0 {
            VStack(spacing: 8) {
                Button("上一层", systemImage: "chevron.up") { set(document.layer + 1) }.keyboardShortcut(.upArrow, modifiers: [])
                GeometryReader { geometry in
                    let height = geometry.size.height, thumb: CGFloat = 34
                    let travel = max(1, height - thumb)
                    let fraction = count > 1 ? CGFloat(document.layer) / CGFloat(count - 1) : 1
                    ZStack(alignment: .bottom) {
                        Capsule().fill(.fill).frame(width: 6)
                        Capsule().fill(.tint).frame(width: 6, height: thumb / 2 + travel * fraction)
                        label.frame(width: 58, height: thumb).offset(y: -travel * fraction)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        isDragging = true
                        let t = 1 - (value.location.y - thumb / 2) / travel
                        set(Int((min(1, max(0, t)) * CGFloat(count - 1)).rounded()))
                    }.onEnded { _ in isDragging = false })
                }
                Button("下一层", systemImage: "chevron.down") { set(document.layer - 1) }.keyboardShortcut(.downArrow, modifiers: [])
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).font(.body.weight(.semibold))
            .buttonRepeatBehavior(.enabled)
            .padding(.vertical, 12)
            .frame(width: 66)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("层")
            .accessibilityValue("\(document.layer + 1) / \(count)")
            .accessibilityAdjustableAction { set(document.layer + ($0 == .increment ? 1 : -1)) }
            .sensoryFeedback(.selection, trigger: document.layer)
        }
    }

    private var label: some View {
        Text(String(document.layer + 1))
            .font(.footnote.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.tint, in: .capsule)
            .scaleEffect(isDragging ? 1.08 : 1)
            .overlay(alignment: .leading) {
                if let layers = document.toolpath?.layers, layers.indices.contains(document.layer) {
                    Text(String(format: "%.2f mm", layers[document.layer].z))
                        .font(.footnote).monospacedDigit().fixedSize()
                        .padding(.horizontal, 10).padding(.vertical, 6).glassEffect()
                        .alignmentGuide(.leading) { $0[.trailing] + 14 }
                        .opacity(isDragging ? 1 : 0)
                }
            }
    }

    private func set(_ value: Int) {
        document.layer = min(max(0, value), count - 1)
        document.layerFraction = 1
    }
}

/// Plays the moves of the current layer in the order they are printed.
struct MoveSlider: View {
    @Environment(SliceDocument.self) private var document
    @State private var isPlaying = false

    var body: some View {
        @Bindable var document = document
        HStack(spacing: 12) {
            Button(isPlaying ? "暂停" : "播放", systemImage: isPlaying ? "pause.fill" : "play.fill") {
                if !isPlaying, document.layerFraction >= 1 { document.layerFraction = 0 }
                isPlaying.toggle()
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3).frame(width: 34)
            .keyboardShortcut(.space, modifiers: [])
            Slider(value: $document.layerFraction, in: 0...1)
            Text("第 \(document.layer + 1) 层 \(Int(document.layerFraction * 100))%").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).fixedSize().frame(minWidth: 110, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(width: 460, height: 52)
        .glassEffect(.regular, in: .capsule)
        .task(id: isPlaying) {
            while isPlaying, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                if document.layerFraction < 1 { document.layerFraction = min(1, document.layerFraction + 0.004) }
                else if document.layer + 1 < (document.toolpath?.layers.count ?? 0) { document.layer += 1; document.layerFraction = 0 }
                else { isPlaying = false }
            }
        }
    }
}
