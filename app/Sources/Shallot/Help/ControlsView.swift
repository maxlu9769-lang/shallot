import SwiftUI

/// How to handle the 3D view, by touch and with keyboard and pointer.
struct ControlsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView { ControlsList().padding(24) }
                .background(Color(.systemGroupedBackground))
                .navigationTitle("操作指南").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .presentationSizing(.page)
    }
}

struct ControlsList: View {
    private struct Row: Identifiable { var symbol: String; var title: LocalizedStringKey; var text: LocalizedStringKey; var id: String { symbol } }

    private let touch = [
        Row(symbol: "hand.tap", title: "点一下模型", text: "选中它。点空白处取消。"),
        Row(symbol: "hand.draw", title: "拖动选中的模型", text: "在盘面上移动。"),
        Row(symbol: "arrow.up.and.down.and.arrow.left.and.right", title: "拖动控制柄", text: "抬高、旋转或缩放，旁边显示数值。"),
        Row(symbol: "rotate.3d", title: "一根手指拖空白处", text: "转动视角。"),
        Row(symbol: "hand.pinch", title: "两根手指", text: "拖动平移，捏合缩放。"),
        Row(symbol: "scope", title: "点两下", text: "对准模型；在空白处回到整个盘。"),
        Row(symbol: "ellipsis.circle", title: "按住模型", text: "复制、镜像、拆分等更多操作。"),
        Row(symbol: "textformat.123", title: "点底部的数字", text: "输入准确的位置、角度和尺寸。"),
        Row(symbol: "list.bullet.indent", title: "左下角的列表", text: "所有对象和零件，可以改名、换耗材。"),
        Row(symbol: "plus.rectangle.on.rectangle", title: "左下角的盘", text: "添加盘，或切换到别的盘。"),
    ]
    private let desk = [
        Row(symbol: "cursorarrow", title: "拖动模型", text: "直接移动，不用先选中。"),
        Row(symbol: "computermouse", title: "滚轮", text: "缩放视角。"),
        Row(symbol: "rectangle.and.hand.point.up.left", title: "触控板双指", text: "拖动平移，捏合缩放。"),
        Row(symbol: "shift", title: "Shift + 拖动", text: "平移视角。"),
        Row(symbol: "command", title: "⌘ + 点击", text: "选中多个模型。"),
        Row(symbol: "keyboard", title: "M  R  S  F", text: "移动、旋转、缩放、放平。"),
        Row(symbol: "arrowkeys", title: "方向键", text: "每次移动 1 mm。"),
        Row(symbol: "menubar.rectangle", title: "菜单栏", text: "从屏幕顶部下拉，里面有全部命令和快捷键。"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            section("触摸", touch)
            section("键盘、鼠标和触控板", desk)
        }
    }

    private func section(_ title: LocalizedStringKey, _ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).padding(.leading, 16)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .topLeading), count: 2), spacing: 18) {
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: row.symbol).font(.title3).foregroundStyle(.tint).frame(width: 34).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(.subheadline.weight(.semibold))
                            Text(row.text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(20)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 24))
        }
    }
}
