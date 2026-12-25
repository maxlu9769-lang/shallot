import SwiftUI
import simd

/// Leads through a first print with the example model. A step is over when the user has
/// really done it, not when a button was pressed.
@Observable
@MainActor
final class Tour {
    enum Step: Int, CaseIterable { case select, move, look, slice, layers, print }

    private(set) var step: Step?
    fileprivate var isDone = false
    @ObservationIgnored private var transforms: [simd_double4x4] = []
    @ObservationIgnored private var cameraMoves = 0
    @ObservationIgnored private var layer = 0

    func start(_ app: AppModel) { enter(.select, app) }
    func stop() { step = nil }

    fileprivate func next(_ app: AppModel) {
        guard let step, let next = Step(rawValue: step.rawValue + 1) else { return stop() }
        // Whoever has sliced already is past the steps before it.
        enter(next.rawValue <= Step.slice.rawValue && Self.isSliced(app) ? .layers : next, app)
    }

    private func enter(_ step: Step, _ app: AppModel) {
        isDone = false
        transforms = Self.transforms(app)
        cameraMoves = app.viewport.cameraMoves
        layer = app.document.layer
        self.step = step
    }

    private static func transforms(_ app: AppModel) -> [simd_double4x4] { app.document.state.objects.flatMap { $0.instances.map(\.transform) } }

    private static func isSliced(_ app: AppModel) -> Bool {
        app.document.mode == .preview && app.document.slicing == nil && app.document.state.plate.validSlice != nil
    }

    fileprivate func isMet(_ app: AppModel) -> Bool {
        let document = app.document
        if let step, step.rawValue <= Step.slice.rawValue, Self.isSliced(app) { return true }
        return switch step {
        case .select: !document.selection.isEmpty
        case .move: Self.transforms(app) != transforms
        case .look: app.viewport.cameraMoves != cameraMoves
        case .layers: document.layer != layer
        case .slice, .print, nil: false
        }
    }
}

/// The current step, on top of the 3D view.
struct TourCard: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let tour = app.tour
        if let step = tour.step {
            HStack(spacing: 16) {
                Image(systemName: tour.isDone ? "checkmark.circle.fill" : symbol(step))
                    .font(.system(size: 28)).foregroundStyle(tour.isDone ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                    .contentTransition(.symbolEffect(.replace)).frame(width: 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(step)).font(.headline)
                    Text(text(step)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 8) {
                    Text(verbatim: "\(step.rawValue + 1) / \(Tour.Step.allCases.count)").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                    if step == .print { Button("完成") { withAnimation { tour.stop() } }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule) }
                    else {
                        HStack(spacing: 6) {
                            Button("下一步") { withAnimation { tour.next(app) } }
                            Button("结束教程", systemImage: "xmark") { withAnimation { tour.stop() } }.labelStyle(.iconOnly)
                        }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    }
                }
                .fixedSize()
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .frame(maxWidth: 600)
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
            .transition(.move(edge: .top).combined(with: .opacity))
            .onChange(of: tour.isMet(app)) { _, met in if met { withAnimation { tour.isDone = true } } }
            .task(id: tour.isDone) {
                guard tour.isDone else { return }
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { withAnimation { tour.next(app) } }
            }
        }
    }

    private func symbol(_ step: Tour.Step) -> String {
        switch step {
        case .select: "hand.tap"
        case .move: "hand.draw"
        case .look: "rotate.3d"
        case .slice: "square.3.layers.3d"
        case .layers: "slider.vertical.3"
        case .print: "printer"
        }
    }

    private func title(_ step: Tour.Step) -> LocalizedStringKey {
        switch step {
        case .select: "点一下模型"
        case .move: "拖动模型"
        case .look: "转动视角"
        case .slice: "点右上角的「切片」"
        case .layers: "拖动右侧的滑块"
        case .print: "可以打印了"
        }
    }

    private func text(_ step: Tour.Step) -> LocalizedStringKey {
        switch step {
        case .select: "选中后会出现控制柄，底部换成编辑工具。左下角的列表里有全部对象。"
        case .move: "按住模型就能在盘面上移动，拖动箭头可以抬高。"
        case .look: "一根手指拖空白处转动，两根手指平移和缩放。"
        case .slice: "左侧的参数先用默认值就行。"
        case .layers: "逐层查看喷嘴的路线。左侧是预计时间和耗材用量。"
        case .print: "连接打印机后，点右上角的「打印」选择耗材并发送。点「模型」回到编辑。"
        }
    }
}
