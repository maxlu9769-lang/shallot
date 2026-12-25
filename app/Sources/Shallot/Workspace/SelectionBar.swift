import SwiftUI
import simd

/// The bar at the bottom edge, within reach of both thumbs. It offers what makes
/// sense for the current selection, with exact values for the active tool.
struct SelectionBar: View {
    @Environment(SliceDocument.self) private var document
    @Environment(AppModel.self) private var app
    let viewport: ViewportModel

    var body: some View {
        GlassEffectContainer(spacing: 14) {
            VStack(spacing: 10) {
                if document.tool == .paint {
                    PaintControls()
                } else if document.tool == .layFlat {
                    Label("点一下要贴在盘上的那一面", systemImage: "hand.tap").padding(.horizontal, 18).frame(height: 44).glassEffect()
                } else if !document.selection.isEmpty {
                    ToolValues()
                }
                HStack(spacing: 4) {
                    if document.selection.isEmpty, document.tool != .paint { idleButtons } else { toolButtons }
                }
                .padding(5)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        // The two sets of buttons share nothing, so blending them only blurs the bar.
        .transaction { $0.animation = nil }
    }

    @ViewBuilder private var idleButtons: some View {
        BarButton("添加", "plus") { app.importModel() }
        BarButton("自动摆放", "square.grid.2x2") { document.arrange() }.disabled(document.state.objects.isEmpty)
        BarButton("绘制", "paintbrush.pointed") { document.tool = .paint }.disabled(document.state.objects.isEmpty)
        Divider().frame(height: 26)
        ViewMenu(viewport: viewport)
    }

    @ViewBuilder private var toolButtons: some View {
        ForEach(EditTool.allCases) { tool in
            BarButton(tool.title, tool.symbol, isOn: document.tool == tool) { document.tool = document.tool == tool ? .move : tool }
        }
        Divider().frame(height: 26)
        if document.tool == .paint {
            BarButton("完成", "checkmark") { document.tool = .move }
        } else {
            BarButton("删除", "trash", role: .destructive) { document.deleteSelection() }
            Menu { ObjectMenuItems() } label: { BarLabel(title: "更多", symbol: "ellipsis") }.menuOrder(.fixed).buttonStyle(.plain)
        }
    }
}

struct BarLabel: View {
    var title: LocalizedStringKey
    var symbol: String
    var isOn = false

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).frame(height: 24)
            Text(title).font(.caption2)
        }
        .frame(minWidth: 62, minHeight: 50)
        .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background { if isOn { Capsule().fill(.tint) } }
        .contentShape(.capsule)
    }
}

struct BarButton: View {
    var title: LocalizedStringKey
    var symbol: String
    var isOn = false
    var role: ButtonRole?
    var action: () -> Void

    init(_ title: LocalizedStringKey, _ symbol: String, isOn: Bool = false, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.isOn = isOn; self.role = role; self.action = action
    }

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(role: role, action: action) { BarLabel(title: title, symbol: symbol, isOn: isOn) }
            .buttonStyle(.plain)
            .foregroundStyle(role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            .opacity(isEnabled ? 1 : 0.35)
            .hoverEffect(.highlight)
            .help(title)
    }
}

struct ViewMenu: View {
    let viewport: ViewportModel

    var body: some View {
        Menu {
            Button { viewport.requestedView = .perspective } label: { Label("默认视角", systemImage: "cube") }
            Button { viewport.requestedView = .top } label: { Label("从上看", systemImage: "arrow.down.to.line") }
            Button { viewport.requestedView = .front } label: { Label("从前看", systemImage: "square") }
            Button { viewport.requestedView = .left } label: { Label("从左看", systemImage: "arrow.right.to.line") }
            Button { viewport.requestedView = .right } label: { Label("从右看", systemImage: "arrow.left.to.line") }
        } label: { BarLabel(title: "视角", symbol: "rotate.3d") }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
    }
}

/// Exact numbers for move, rotate and scale.
private struct ToolValues: View {
    @Environment(SliceDocument.self) private var document
    @State private var keepsProportions = true

    private static let names = ["X", "Y", "Z"]
    private static let colors: [Color] = [.red, .green, .blue]

    var body: some View {
        if let box = document.selectionBounds {
            HStack(spacing: 14) {
                switch document.tool {
                case .move: moveFields(box)
                case .rotate: rotateFields
                case .scale: scaleFields(box)
                default: EmptyView()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
        }
    }

    private func axisLabel(_ axis: Int) -> some View { Text(Self.names[axis]).font(.headline).foregroundStyle(Self.colors[axis]) }

    @ViewBuilder private func moveFields(_ box: Bounds) -> some View {
        let origin = document.state.plate.offset
        ForEach(0..<3, id: \.self) { axis in
            let value = axis == 2 ? box.min.z : box.center[axis] - origin[axis]
            HStack(spacing: 6) {
                axisLabel(axis)
                NumberField(value: value, unit: "mm", decimals: 2, range: -1000...1000, width: 84, arrow: .bottom) { next in
                    var delta = SIMD3<Double>.zero
                    delta[axis] = next - value
                    document.move(by: delta)
                }
            }
        }
        Button("落到盘面", systemImage: "arrow.down.to.line") { document.onSelection("drop") }
            .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
            .disabled(abs(box.min.z) < 0.005)
    }

    @ViewBuilder private var rotateFields: some View {
        ForEach(0..<3, id: \.self) { axis in
            HStack(spacing: 6) {
                axisLabel(axis)
                Button("逆时针 90°", systemImage: "rotate.left") { document.rotate(90, axis: HandleSet.axes[axis]) }
                Button("顺时针 90°", systemImage: "rotate.right") { document.rotate(-90, axis: HandleSet.axes[axis]) }
                NumberField(value: 0, unit: "°", decimals: 1, range: -360...360, step: 15, width: 46, arrow: .bottom) { document.rotate($0, axis: HandleSet.axes[axis]) }
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
    }

    @ViewBuilder private func scaleFields(_ box: Bounds) -> some View {
        ForEach(0..<3, id: \.self) { axis in
            HStack(spacing: 6) {
                axisLabel(axis)
                NumberField(value: box.size[axis], unit: "mm", decimals: 2, range: 0.1...2000, width: 84, arrow: .bottom) { next in
                    let ratio = next / max(1e-6, box.size[axis])
                    var factor = SIMD3<Double>(repeating: keepsProportions ? ratio : 1)
                    factor[axis] = ratio
                    document.scale(by: factor)
                }
            }
        }
        // After a stretch the three axes differ, so there is no single percentage of
        // the original; the field then scales what is there.
        let percent = (uniformScale ?? 1) * 100
        NumberField(value: percent, unit: "%", decimals: 1, range: 1...5000, step: 5, width: 74, arrow: .bottom) { document.scale(by: SIMD3(repeating: $0 / percent)) }
        Toggle("锁定比例", systemImage: keepsProportions ? "lock" : "lock.open", isOn: $keepsProportions)
            .toggleStyle(.button).labelStyle(.iconOnly).buttonBorderShape(.circle)
        Button("恢复原始大小", systemImage: "arrow.counterclockwise") { document.resetScale() }
            .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle).disabled(isOriginalSize)
    }

    private var scales: [Double] { document.selectedInstances.first?.instance.scale ?? [1] }
    private var uniformScale: Double? {
        guard let first = scales.first, first > 0, scales.allSatisfy({ abs($0 - first) < 1e-4 }) else { return nil }
        return first
    }
    private var isOriginalSize: Bool { document.selectedInstances.allSatisfy { $0.instance.scale.allSatisfy { abs($0 - 1) < 1e-4 } } }
}

private struct PaintControls: View {
    @Environment(SliceDocument.self) private var document

    var body: some View {
        // Some languages need more room than there is; symbols say the same.
        ViewThatFits(in: .horizontal) {
            bar { brushes }
            bar { brushes.labelStyle(.iconOnly) }
        }
        .padding(.horizontal, 72) // the plates and the object list are to the left of it
        .onChange(of: document.paintLayer) { document.brushState = 1 }
    }

    private func bar(@ViewBuilder brushes: () -> some View) -> some View {
        @Bindable var document = document
        return HStack(spacing: 16) {
            Picker("绘制内容", selection: $document.paintLayer) {
                Text("支撑").tag(PaintLayer.support)
                Text("接缝").tag(PaintLayer.seam)
                Text("颜色").tag(PaintLayer.colour)
            }
            .pickerStyle(.segmented).fixedSize()
            Divider().frame(height: 26)
            brushes()
            Picker("工具", selection: $document.fillsFaces) {
                Label("画笔", systemImage: "paintbrush.pointed").tag(false)
                Label("油漆桶", systemImage: "drop.fill").tag(true)
            }
            .pickerStyle(.segmented).labelStyle(.iconOnly).fixedSize()
            if document.fillsFaces {
                HStack(spacing: 8) {
                    Image(systemName: "angle").foregroundStyle(.secondary)
                    Slider(value: $document.fillAngle, in: 1...90, step: 1).frame(width: 130).accessibilityLabel("填充到多陡的棱边为止")
                    Text(verbatim: "\(Int(document.fillAngle))°").monospacedDigit().font(.footnote).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                }
            } else { HStack(spacing: 8) {
                Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.secondary)
                Slider(value: $document.brushRadius, in: 0.4...12).frame(width: 130)
                Image(systemName: "circle.fill").font(.system(size: 17)).foregroundStyle(.secondary)
                Text("\(NumberField.text(document.brushRadius, 1)) mm").monospacedDigit().font(.footnote).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            } }
            Button("清除全部", systemImage: "trash") { document.run("paint.clear", ["layer": document.paintLayer.rawValue]) }
                .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder private var brushes: some View {
        @Bindable var document = document
        switch document.paintLayer {
        case .colour:
            let filaments = document.state.presets.filaments
            HStack(spacing: 6) {
                ForEach(filaments) { filament in
                    brush(filament.slot + 1, "\(filament.label)") { FilamentSwatch(colour: filament.colour, number: filament.slot + 1, size: 28) }
                }
                if filaments.count < 2 {
                    Button("添加耗材", systemImage: "plus") {
                        if document.run("filament.add", ["colour": FilamentSwatch.next(filaments.count)]) != nil { document.brushState = filaments.count + 1 }
                    }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
                brush(0, "擦除") { Image(systemName: "eraser").frame(width: 28, height: 28) }
            }
        default:
            Picker("画笔", selection: $document.brushState) {
                Label(document.paintLayer == .seam ? "接缝放这里" : "添加支撑", systemImage: "plus").tag(1)
                Label(document.paintLayer == .seam ? "避开这里" : "禁止支撑", systemImage: "nosign").tag(2)
                Label("擦除", systemImage: "eraser").tag(0)
            }
            .pickerStyle(.segmented).fixedSize()
        }
    }

    private func brush(_ state: Int, _ title: LocalizedStringKey, @ViewBuilder icon: () -> some View) -> some View {
        Button { document.brushState = state } label: {
            icon().padding(4).overlay { if document.brushState == state { Circle().strokeBorder(.tint, lineWidth: 2.5) } }.contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(document.brushState == state ? .isSelected : [])
    }
}
