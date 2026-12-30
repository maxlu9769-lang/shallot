import SwiftUI

@main
struct ShallotApp: App {
    @UIApplicationDelegateAdaptor(MenuSetup.self) private var menus
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .environment(app.document)
                .tint(app.appearance.theme.color)
                .task { await app.start() }
                .onOpenURL { app.open($0) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { DebugLog.shared.isInFront(false); app.printer.appLeft(); Task { await app.autosave() } }
                    if phase == .active { DebugLog.shared.isInFront(true); app.library.reload(); app.printer.appReturned() }
                }
        }
        .commands { AppMenus(app: app) }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.page) {
            Tab("主页", systemImage: "house", value: AppModel.Page.home) { HomeView() }
            Tab("模型库", systemImage: "square.grid.2x2", value: AppModel.Page.models) { MakerWorldView() }
            Tab("切片", systemImage: "cube", value: AppModel.Page.workspace) { WorkspaceView() }
            Tab("设备", systemImage: "printer", value: AppModel.Page.device) { DeviceView() }
        }
        .background { Button("打开项目") { app.openProject() }.keyboardShortcut("o").opacity(0).accessibilityHidden(true) }
        .sheet(isPresented: $app.showsAbout) { AboutView() }
        .sheet(isPresented: $app.showsAppearance) { AppearanceView() }
        .sheet(isPresented: $app.showsControls) { ControlsView() }
        .sheet(isPresented: $app.showsLog) { LogView() }
        .sheet(isPresented: $app.showsWelcome) { WelcomeView() }
        .alert("另存为", isPresented: $app.isNaming) {
            TextField("项目名称", text: $app.newName)
            Button("取消", role: .cancel) {}
            Button("存储") { app.saveProject(as: app.newName) }
        } message: { Text("原来的项目保持不变，之后的修改存进新项目。") }
    }
}
