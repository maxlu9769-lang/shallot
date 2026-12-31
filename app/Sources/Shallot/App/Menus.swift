import SwiftUI
import UIKit

/// The menu bar at the top of the screen (swipe down, or move the pointer there)
/// and, with it, the shortcuts of a hardware keyboard.
struct AppMenus: Commands {
    let app: AppModel
    private var document: SliceDocument { app.document }
    private var isEmpty: Bool { document.state.objects.isEmpty }
    private var isSliced: Bool { document.state.plate.validSlice != nil }
    private var isEditing: Bool { app.page == .workspace && document.mode == .model && document.slicing == nil }
    private var hasSelection: Bool { isEditing && !document.selection.isEmpty }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 \(Brand.name)", systemImage: "info.circle") { app.showsAbout = true }
            Button("外观和语言…", systemImage: "paintpalette") { app.showsAppearance = true }
        }
        // The whole file menu; see `MenuSetup` for why it is one group. ⌘O is in
        // `RootView`: the system has its own "Open" with that shortcut.
        CommandGroup(replacing: .saveItem) {
            Button("新建项目", systemImage: "doc.badge.plus") { app.newProject() }.keyboardShortcut("n")
            Button("打开项目…", systemImage: "folder") { app.openProject() }
            Menu("打开最近", systemImage: "clock") {
                ForEach(app.library.projects.prefix(12)) { project in
                    Button(project.name) { app.open(project) }
                }
            }
            .disabled(app.library.projects.isEmpty)
            Button("添加模型…", systemImage: "plus") { app.page = .workspace; app.importModel() }.keyboardShortcut("i")
            Divider()
            Button("保存", systemImage: "square.and.arrow.down") { app.saveProject() }.keyboardShortcut("s").disabled(isEmpty)
            Button("另存为…", systemImage: "square.and.arrow.down.on.square") { app.askForName() }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(isEmpty)
            Divider()
            Button("导出项目到「文件」…", systemImage: "folder.badge.plus") { app.exportProject() }.disabled(isEmpty)
            Button("导出打印文件…", systemImage: "cube.transparent") { app.exportPrintFile() }.keyboardShortcut("e").disabled(!isSliced)
            Button("分享项目…", systemImage: "square.and.arrow.up") { app.shareProject() }.disabled(isEmpty)
            Divider()
            Button("打印…", systemImage: "printer") { app.printCurrentPlate() }.keyboardShortcut("p").disabled(!isSliced)
        }
        CommandGroup(replacing: .undoRedo) {
            Button(document.state.undo.map { loc("撤销\($0)") } ?? loc("撤销"), systemImage: "arrow.uturn.backward") { document.undo() }
                .keyboardShortcut("z").disabled(!isEditing || document.state.undo == nil)
            Button(document.state.redo.map { loc("重做\($0)") } ?? loc("重做"), systemImage: "arrow.uturn.forward") { document.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!isEditing || document.state.redo == nil)
        }
        CommandGroup(replacing: .sidebar) {
            Button(app.showsPanel ? "隐藏参数栏" : "显示参数栏", systemImage: "sidebar.leading") { withAnimation(.snappy) { app.showsPanel.toggle() } }
                .keyboardShortcut("s", modifiers: [.command, .control])
            Divider()
            view("默认视角", "cube", .perspective, "0")
            view("从上看", "arrow.down.to.line", .top, "1")
            view("从前看", "square", .front, "2")
            view("从左看", "arrow.right.to.line", .left, "3")
            view("从右看", "arrow.left.to.line", .right, "4")
        }
        CommandMenu("对象") {
            Group {
                Button("复制一份", systemImage: "plus.square.on.square") { document.duplicateSelection() }.keyboardShortcut("d")
                Button("组合", systemImage: "rectangle.3.group") { document.combineSelection() }.keyboardShortcut("g").disabled(document.selection.count < 2)
                Button("放到盘中心", systemImage: "scope") { document.onSelection("center") }
                Button("落到盘面", systemImage: "arrow.down.to.line") { document.onSelection("drop") }
                Button("自动朝向", systemImage: "wand.and.sparkles") { document.onSelection("orient") }
                Button("恢复原始大小", systemImage: "arrow.counterclockwise") { document.resetScale() }
                Divider()
                Button("导出为 STL…", systemImage: "square.and.arrow.up") { document.exportSelectionAsSTL() }
                Button("每个模型导出一个 STL…", systemImage: "doc.on.doc") { document.exportSelectionAsSTL(separately: true) }.disabled(document.selection.count < 2)
                Divider()
                Button("删除", systemImage: "trash", role: .destructive) { document.deleteSelection() }
            }
            .disabled(!hasSelection)
            Divider()
            Button("自动摆放", systemImage: "square.grid.2x2") { document.arrange() }.keyboardShortcut("l").disabled(!isEditing || isEmpty)
        }
        CommandMenu("切片") {
            Button("切片当前盘", systemImage: "square.3.layers.3d") { app.page = .workspace; document.slice() }
                .keyboardShortcut("r").disabled(document.slicing != nil || document.state.plate.instances.isEmpty)
            Button("取消切片", systemImage: "xmark") { document.cancelSlice() }.keyboardShortcut(".").disabled(document.slicing == nil)
            Divider()
            Button("模型", systemImage: "cube") { app.page = .workspace; document.show(.model) }.disabled(document.slicing != nil)
            Button("预览", systemImage: "eye") { app.page = .workspace; document.show(.preview) }.disabled(document.slicing != nil || isEmpty)
            Divider()
            Button("添加盘", systemImage: "plus.rectangle.on.rectangle") { document.run("plate.add") }.disabled(!isEditing)
        }
        CommandGroup(replacing: .help) { HelpButtons(app: app) }
    }

    private func view(_ title: LocalizedStringKey, _ symbol: String, _ direction: OrbitCamera.Direction, _ key: KeyEquivalent) -> some View {
        Button(title, systemImage: symbol) { app.viewport.requestedView = direction }
            .keyboardShortcut(key, modifiers: [.command, .option]).disabled(app.page != .workspace)
    }
}

/// The same in the menu bar and on the home page.
struct HelpButtons: View {
    let app: AppModel

    var body: some View {
        Button("操作指南", systemImage: "hand.tap") { app.showsControls = true }
        Button("用示例模型试一遍", systemImage: "cube") { app.startTour() }.disabled(!app.document.isReady)
        Button("欢迎页", systemImage: "sparkles") { app.showsWelcome = true }
        Divider()
        Button("诊断日志", systemImage: "doc.text.magnifyingglass") { app.showsLog = true }
        Link(destination: Brand.issues) { Label("报告问题", systemImage: "exclamationmark.bubble") }
    }
}

/// Chooses which system items are in the menu bar at all.
///
/// UIKit throws an exception at launch when a shortcut appears twice, and which items
/// it adds by itself depends on the system version. So everything this app does not
/// use is switched off, and the groups it does use exist only to be replaced.
final class MenuSetup: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let configuration = UIMainMenuSystem.Configuration()
        configuration.newScenePreference = .removed
        configuration.sidebarPreference = .included
        configuration.findingPreference = .removed
        configuration.toolbarPreference = .removed
        configuration.inspectorPreference = .removed
        configuration.textFormattingPreference = .removed
        UIMainMenuSystem.shared.setBuildConfiguration(configuration)
        return true
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system === UIMainMenuSystem.shared else { return }
        builder.remove(menu: .open)
    }
}
