import SwiftUI
import UIKit

/// One entry of the object menu. The same list feeds the long-press menu in the
/// 3D view, the "more" button and the object list.
struct ObjectAction: Identifiable {
    var title: String
    var symbol: String
    /// Shown as a dot in this colour instead of the symbol.
    var colour: String?
    var destructive = false
    var checked = false
    var children: [ObjectAction] = []
    var run: () -> Void = {}
    var id: String { title }

    var image: UIImage? { colour.map(Self.dot) ?? UIImage(systemName: symbol) }

    /// Menus tint symbols, so the colour has to come as a picture. The rim keeps white visible.
    static func dot(_ hex: String) -> UIImage {
        let size = CGSize(width: 22, height: 22)
        return UIGraphicsImageRenderer(size: size).image { context in
            let circle = UIBezierPath(ovalIn: CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1))
            UIColor(RGBA(hex: hex).color).setFill(); circle.fill()
            UIColor.systemGray.setStroke(); circle.lineWidth = 1; circle.stroke()
        }
        .withRenderingMode(.alwaysOriginal)
    }
}

@MainActor
enum ObjectActions {
    /// Actions for the current selection, grouped by separators.
    static func groups(_ document: SliceDocument) -> [[ObjectAction]] {
        let selected = document.selectedInstances
        guard let first = selected.first else { return emptyGroups(document) }
        let single = selected.count == 1
        var groups: [[ObjectAction]] = [[
            ObjectAction(title: loc("复制"), symbol: "plus.square.on.square") { document.duplicateSelection() },
            ObjectAction(title: loc("复制多份"), symbol: "square.grid.3x3", children: [2, 4, 9, 19].map { count in
                ObjectAction(title: loc("\(count) 份"), symbol: "number") { document.duplicateSelection(count: count) }
            }),
            ObjectAction(title: loc("放到盘中心"), symbol: "scope") { document.onSelection("center") },
        ]]
        groups.append([
            ObjectAction(title: loc("自动朝向"), symbol: "wand.and.sparkles") { document.onSelection("orient") },
            ObjectAction(title: loc("选择底面"), symbol: "square.3.layers.3d.bottom.filled") { document.tool = .layFlat },
            ObjectAction(title: loc("镜像"), symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", children: [("X", "x"), ("Y", "y"), ("Z", "z")].map { name, axis in
                ObjectAction(title: loc("沿 \(name) 轴"), symbol: "arrow.left.and.right") { document.onSelection("mirror", ["axis": axis]) }
            }),
        ])
        var assign: [ObjectAction] = []
        if document.state.presets.filaments.count > 1 {
            assign.append(ObjectAction(title: loc("耗材"), symbol: "circle.lefthalf.filled", children: document.state.presets.filaments.map { filament in
                ObjectAction(title: "\(filament.slot + 1) · \(filament.label)", symbol: "circle.fill", colour: filament.colour, checked: single && first.object.extruder == filament.slot + 1) {
                    document.setFilament(filament.slot + 1, for: selected.map(\.object.id))
                }
            }))
        }
        if document.state.plates.count > 1 {
            assign.append(ObjectAction(title: loc("移到盘"), symbol: "rectangle.stack", children: document.state.plates.map { plate in
                ObjectAction(title: plate.title, symbol: "square", checked: plate.index == first.instance.plate) { document.onSelection("plate.move", ["index": plate.index]) }
            }))
        }
        if single {
            assign.append(ObjectAction(title: loc("拆分"), symbol: "square.split.2x1", children: [
                ObjectAction(title: loc("拆成多个对象"), symbol: "square.on.square") { document.run("split", ["id": first.object.id]) },
                ObjectAction(title: loc("拆成多个零件"), symbol: "puzzlepiece") { document.run("split", ["id": first.object.id, "parts": true]) },
            ]))
        } else {
            assign.append(ObjectAction(title: loc("组合"), symbol: "rectangle.3.group") { document.combineSelection() })
        }
        assign.append(ObjectAction(title: first.instance.printable ? loc("不打印") : loc("打印"), symbol: first.instance.printable ? "eye.slash" : "eye") {
            document.onSelection("printable", ["value": !first.instance.printable])
        })
        groups.append(assign)
        groups.append([single
            ? ObjectAction(title: loc("导出为 STL…"), symbol: "square.and.arrow.up") { document.exportSelectionAsSTL() }
            : ObjectAction(title: loc("导出为 STL"), symbol: "square.and.arrow.up", children: [
                ObjectAction(title: loc("合成一个文件…"), symbol: "doc") { document.exportSelectionAsSTL() },
                ObjectAction(title: loc("每个模型一个文件…"), symbol: "doc.on.doc") { document.exportSelectionAsSTL(separately: true) },
            ])])
        groups.append([ObjectAction(title: loc("删除"), symbol: "trash", destructive: true) { document.deleteSelection() }])
        return groups
    }

    private static func emptyGroups(_ document: SliceDocument) -> [[ObjectAction]] {
        [[
            ObjectAction(title: loc("全选"), symbol: "checkmark.circle") { document.selectAll() },
            ObjectAction(title: loc("自动摆放"), symbol: "square.grid.2x2") { document.arrange() },
        ]]
    }

    static func menu(_ document: SliceDocument) -> UIMenu {
        func element(_ action: ObjectAction) -> UIMenuElement {
            if !action.children.isEmpty {
                return UIMenu(title: action.title, image: UIImage(systemName: action.symbol), children: action.children.map(element))
            }
            return UIAction(title: action.title, image: action.image, attributes: action.destructive ? .destructive : [],
                            state: action.checked ? .on : .off) { _ in action.run() }
        }
        return UIMenu(children: groups(document).map { UIMenu(options: .displayInline, children: $0.map(element)) })
    }
}

/// SwiftUI form of the same menu.
struct ObjectMenuItems: View {
    @Environment(SliceDocument.self) private var document

    var body: some View {
        let groups = ObjectActions.groups(document)
        ForEach(groups.indices, id: \.self) { index in
            Section { ForEach(groups[index]) { ObjectMenuItem(action: $0) } }
        }
    }
}

private struct ObjectMenuItem: View {
    let action: ObjectAction

    var body: some View {
        if action.children.isEmpty {
            Button(role: action.destructive ? .destructive : nil, action: action.run) {
                Label(action.title, systemImage: action.checked ? "checkmark" : action.symbol)
            }
        } else {
            Menu {
                ForEach(action.children) { child in
                    if let colour = child.colour { FilamentChoice(title: child.title, colour: colour, isOn: child.checked, choose: child.run) }
                    else { Button(action: child.run) { Label(child.title, systemImage: child.checked ? "checkmark" : child.symbol) } }
                }
            } label: { Label(action.title, systemImage: action.symbol) }
        }
    }
}

/// Menu entry with the filament's colour and a tick at the current one.
struct FilamentChoice: View {
    let title: String
    let colour: String
    let isOn: Bool
    let choose: () -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in choose() })) {
            Label { Text(title) } icon: { Image(uiImage: ObjectAction.dot(colour)) }
        }
    }
}
