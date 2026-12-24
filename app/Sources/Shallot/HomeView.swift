import SwiftUI

/// Printer status on top, then the projects on this iPad.
struct HomeView: View {
    @Environment(AppModel.self) private var app
    @State private var renaming: ProjectFile?
    @State private var name = ""
    @State private var showsSetup = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    // The system's large title sits at the edge of the screen; this one
                    // shares the left edge of the centred content below it.
                    VStack(alignment: .leading, spacing: 18) {
                        Text("主页").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        PrinterCard(showsSetup: $showsSetup)
                    }
                    projects
                }
                .padding(.horizontal, 28).padding(.top, 4).padding(.bottom, 20)
                .frame(maxWidth: 1200)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                // All of this is also in the menu bar, which not everyone finds.
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("外观和语言", systemImage: "paintpalette") { app.showsAppearance = true }.tint(.primary)
                    Menu("帮助", systemImage: "questionmark") {
                        HelpButtons(app: app)
                        Button("关于 \(Brand.name)", systemImage: "info.circle") { app.showsAbout = true }
                    }
                    .tint(.primary)
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("打开", systemImage: "folder") { app.openProject() }.tint(.primary)
                    Button("新建", systemImage: "plus") { app.newProject() }.tint(.primary)
                }
            }
        }
        // The Files app can change the project folder at any time.
        .onAppear { app.library.reload() }
        .onChange(of: scenePhase) { if scenePhase == .active { app.library.reload() } }
        .sheet(isPresented: $showsSetup) { PrinterSetup() }
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { project in
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("好") { app.rename(project, to: name) }
        }
    }

    private var projects: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("项目").font(.title2.weight(.bold))
            if app.library.projects.isEmpty {
                ContentUnavailableView {
                    Label("还没有项目", systemImage: "cube")
                } description: { Text("新建一个空盘，或打开 STL、OBJ、3MF 文件") } actions: {
                    HStack(spacing: 12) {
                        Button("打开文件") { app.openProject() }.buttonStyle(.borderedProminent)
                        Button("用示例模型试一遍") { app.startTour() }.buttonStyle(.bordered).disabled(!app.document.isReady)
                    }
                    .buttonBorderShape(.capsule)
                }
                .frame(minHeight: 260)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 20)], spacing: 24) {
                    ForEach(app.library.projects) { project in card(project) }
                }
            }
        }
    }

    private func card(_ project: ProjectFile) -> some View {
        Button { app.open(project) } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18).fill(Color(.secondarySystemGroupedBackground))
                    if let picture = app.library.picture(project) { Image(uiImage: picture).resizable().scaledToFit().padding(14) }
                    else { Image(systemName: "cube").font(.system(size: 44, weight: .light)).foregroundStyle(.tertiary) }
                }
                .aspectRatio(1.25, contentMode: .fit)
                Text(project.name).font(.headline).lineLimit(1)
                Text(project.modified, format: .relative(presentation: .named)).font(.subheadline).foregroundStyle(.secondary)
            }
            .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .hoverEffect(.lift)
        .contextMenu {
            Button("重命名", systemImage: "pencil") { name = project.name; renaming = project }
            Button("制作副本", systemImage: "plus.square.on.square") { app.library.duplicate(project) }
            ShareLink(item: project.url) { Label("分享", systemImage: "square.and.arrow.up") }
            Button("删除", systemImage: "trash", role: .destructive) { app.delete(project) }
        }
    }
}

private struct PrinterCard: View {
    @Environment(AppModel.self) private var app
    @Binding var showsSetup: Bool

    var body: some View {
        let printer = app.printer
        HStack(spacing: 20) {
            Image(systemName: "printer.fill").font(.system(size: 34)).foregroundStyle(.tint).frame(width: 64, height: 64)
                .background(.tint.opacity(0.12), in: .rect(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 4) {
                Text(printer.profile.isConfigured ? printer.displayName : loc("连接打印机")).font(.title3.weight(.semibold))
                Text(printer.stateText).foregroundStyle(.secondary)
                if printer.isJobActive {
                    ProgressView(value: Double(printer.snapshot.progress), total: 100) {
                        HStack {
                            Text(printer.snapshot.jobName).lineLimit(1)
                            Spacer()
                            Text("\(printer.snapshot.progress)% · 剩余 \(ResultSidebar.duration(Double(printer.snapshot.remainingMinutes) * 60))").monospacedDigit()
                        }
                        .font(.subheadline)
                    }
                    .frame(maxWidth: 420)
                }
            }
            Spacer()
            if printer.isLive {
                Gauges(snapshot: printer.snapshot)
                Button("打开") { app.page = .device }.buttonStyle(.bordered).buttonBorderShape(.capsule)
            } else if printer.profile.isConfigured {
                Button("连接") { printer.connect() }.buttonStyle(.bordered).buttonBorderShape(.capsule).disabled(printer.link == .connecting)
            } else {
                Button("添加") { showsSetup = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            }
        }
        .padding(20)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 24))
    }

    private struct Gauges: View {
        let snapshot: PrinterSnapshot
        var body: some View {
            HStack(spacing: 24) {
                reading("喷嘴", snapshot.nozzleTemp)
                reading("热床", snapshot.bedTemp)
            }
        }
        private func reading(_ title: LocalizedStringKey, _ value: Double) -> some View {
            VStack(spacing: 2) {
                Text("\(Int(value.rounded()))°").font(.title3.weight(.semibold)).monospacedDigit()
                Text(title).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
