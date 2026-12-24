import SwiftUI
import UniformTypeIdentifiers

/// The one page for preparing and previewing. The 3D view never goes away; the
/// column on the left and the controls at the edges follow the mode.
struct WorkspaceView: View {
    @Environment(AppModel.self) private var app
    @Environment(SliceDocument.self) private var document
    private var viewport: ViewportModel { app.viewport }
    private var showsPanel: Bool { app.showsPanel }

    private static let panelWidth: CGFloat = 340

    var body: some View {
        @Bindable var app = app
        // A plain navigation stack keeps the toolbar on the same row as the tab
        // bar, which leaves the full height to the plate.
        NavigationStack {
            stage
                .overlay(alignment: .topLeading) {
                    if showsPanel { panel.transition(.move(edge: .leading).combined(with: .opacity)) }
                }
                .toolbar { toolbar }
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        }
        .sheet(item: $app.printRequest) { PrintSheet(plate: $0.plate) }
        .alert("放弃未保存的修改？", isPresented: Binding(get: { document.question != nil }, set: { if !$0 { document.question = nil } }), presenting: document.question) { question in
            Button("放弃并继续", role: .destructive) { question.retry() }
            Button("取消", role: .cancel) {}
        } message: { Text("\($0.message)。可以先在左侧「工艺」或耗材里另存为预设。") }
        .background { shortcuts }
    }

    // MARK: Stage

    private var stage: some View {
        GeometryReader { geometry in
            Viewport(document: document, model: viewport, accent: app.appearance.theme.accent)
                .ignoresSafeArea()
                .onChange(of: geometry.safeAreaInsets, initial: true) { _, insets in safeArea = insets; updateInsets() }
                .onChange(of: showsPanel) { updateInsets() }
                .onChange(of: document.focusRequest) { viewport.requestedView = .perspective }
                .onChange(of: document.state.source) { document.selection = []; viewport.requestedView = .perspective }
        }
        .background(Color(.systemGroupedBackground), ignoresSafeAreaEdges: .all)
        .overlay(alignment: .top) { VStack(spacing: 10) { TourCard(); NoticeBanner() }.padding(.top, 8).padding(.leading, freeLeading).padding(.trailing, 90) }
        .overlay(alignment: .bottom) { bottomControls.padding(.bottom, 12).padding(.leading, freeLeading) }
        .overlay(alignment: .bottomLeading) { PlateStrip().padding(12).padding(.leading, freeLeading) }
        .overlay(alignment: .trailing) {
            if document.mode == .preview { LayerSlider().padding(.trailing, 14).padding(.vertical, 60).transition(.move(edge: .trailing).combined(with: .opacity)) }
        }
        .overlay { readout }
        .overlay { emptyHint.padding(.leading, freeLeading) }
        .dropDestination(for: URL.self) { urls, _ in app.importFiles(urls, asProject: false); return !urls.isEmpty }
        .animation(.snappy, value: document.mode)
        .animation(.snappy, value: showsPanel)
    }

    @State private var safeArea = EdgeInsets()
    private var freeLeading: CGFloat { showsPanel ? Self.panelWidth + 12 : 0 }

    /// Tells the 3D view which part of it is covered, so the plate is centred in the rest.
    private func updateInsets() {
        viewport.insets = EdgeInsets(top: safeArea.top, leading: safeArea.leading + freeLeading, bottom: safeArea.bottom + 70, trailing: safeArea.trailing)
    }

    /// Floating column on the left: settings while editing, results in the preview.
    private var panel: some View {
        let isPreview = document.mode == .preview
        return ZStack {
            // Stays alive behind the results: building its lists is slow, and coming
            // back it still shows the page and row it was left at.
            SettingsSidebar(close: { app.showsPanel = false })
                .opacity(isPreview ? 0 : 1).allowsHitTesting(!isPreview).accessibilityHidden(isPreview)
            if isPreview { ResultSidebar(close: { app.showsPanel = false }) }
        }
        .frame(width: Self.panelWidth)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .clipShape(.rect(cornerRadius: 26))
        .padding(.leading, 12).padding(.bottom, 12).padding(.top, 4)
    }

    @ViewBuilder private var bottomControls: some View {
        if let progress = document.slicing {
            SliceProgressView(progress: progress) { document.cancelSlice() }
        } else if document.mode == .preview {
            MoveSlider()
        } else {
            SelectionBar(viewport: viewport)
        }
    }

    @ViewBuilder private var readout: some View {
        if let readout = viewport.readout {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .global)
                Text(readout.text)
                    .font(.headline).monospacedDigit()
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassEffect()
                    .fixedSize()
                    // Above the finger, where the hand does not hide it.
                    .position(x: readout.point.x - frame.minX, y: max(60, readout.point.y - frame.minY - 74))
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var emptyHint: some View {
        if document.isReady, document.state.objects.isEmpty, document.loading == nil {
            VStack(spacing: 14) {
                Text("把模型放到盘上").font(.title2.weight(.semibold))
                Text("支持 STL、OBJ、3MF，也可以从「文件」直接拖进来").foregroundStyle(.secondary)
                Button("添加模型", systemImage: "plus") { app.importModel() }.buttonStyle(.glassProminent).controlSize(.large)
            }
            .padding(28)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
        }
        if let loading = document.loading {
            ProgressView(loading).padding(28).glassEffect(.regular, in: .rect(cornerRadius: 24))
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if !showsPanel {
            ToolbarItem(placement: .topBarLeading) { Button("显示参数", systemImage: "sidebar.leading") { app.showsPanel = true }.tint(.primary) }
            ToolbarSpacer(.fixed, placement: .topBarLeading)
        }
        ToolbarItemGroup(placement: .topBarLeading) {
            Button("撤销", systemImage: "arrow.uturn.backward") { document.undo() }.disabled(document.state.undo == nil || document.mode == .preview).tint(.primary)
            Button("重做", systemImage: "arrow.uturn.forward") { document.redo() }.disabled(document.state.redo == nil || document.mode == .preview).tint(.primary)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu("当前项目", systemImage: "doc") {
                Section(document.state.title) {
                    Button("新建", systemImage: "doc.badge.plus") { app.newProject() }
                    Button("打开…", systemImage: "folder") { app.openProject() }
                    Button("保存", systemImage: "square.and.arrow.down") { app.saveProject() }.disabled(document.state.objects.isEmpty)
                    Button("另存为…", systemImage: "square.and.arrow.down.on.square") { app.askForName() }.disabled(document.state.objects.isEmpty)
                    Button("分享项目…", systemImage: "square.and.arrow.up") { app.shareProject() }.disabled(document.state.objects.isEmpty)
                }
                Section {
                    Button("导出打印文件…", systemImage: "cube.transparent") { app.exportPrintFile() }.disabled(document.state.plate.validSlice == nil)
                }
            }
            .tint(.primary)
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Picker("视图", selection: Binding(get: { document.mode }, set: { document.show($0) })) {
                Text("模型").tag(WorkspaceMode.model)
                Text("预览").tag(WorkspaceMode.preview)
            }
            .pickerStyle(.segmented)
            .frame(minWidth: 140).fixedSize()
            .disabled(document.slicing != nil)
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) { mainButton }
    }

    /// One button, two states: slice while editing, print once sliced.
    @ViewBuilder private var mainButton: some View {
        if document.mode == .preview {
            Button("打印") { app.printCurrentPlate() }
                .buttonStyle(.glassProminent)
        } else {
            Button("切片") { document.slice() }
                .buttonStyle(.glassProminent)
                .disabled(document.slicing != nil || document.state.plate.instances.isEmpty)
        }
    }

    // MARK: Hardware keyboard

    /// Keys without a menu entry; the rest is in `AppMenus`.
    private var shortcuts: some View {
        Group {
            Button("全选") { document.selectAll() }.keyboardShortcut("a")
            Button("删除") { document.deleteSelection() }.keyboardShortcut(.delete, modifiers: [])
            Button("取消选择") { document.selection = [] }.keyboardShortcut(.escape, modifiers: [])
        }
        .modifier(HiddenShortcuts())
        .overlay {
            if document.mode == .model, !document.selection.isEmpty {
                Group {
                    Button("左移") { document.move(by: SIMD3(-1, 0, 0)) }.keyboardShortcut(.leftArrow, modifiers: [])
                    Button("右移") { document.move(by: SIMD3(1, 0, 0)) }.keyboardShortcut(.rightArrow, modifiers: [])
                    Button("后移") { document.move(by: SIMD3(0, 1, 0)) }.keyboardShortcut(.upArrow, modifiers: [])
                    Button("前移") { document.move(by: SIMD3(0, -1, 0)) }.keyboardShortcut(.downArrow, modifiers: [])
                    Button("移动") { document.tool = .move }.keyboardShortcut("m", modifiers: [])
                    Button("旋转") { document.tool = .rotate }.keyboardShortcut("r", modifiers: [])
                    Button("缩放") { document.tool = .scale }.keyboardShortcut("s", modifiers: [])
                    Button("放平") { document.tool = .layFlat }.keyboardShortcut("f", modifiers: [])
                }
                .modifier(HiddenShortcuts())
            }
        }
    }
}

struct PrintRequest: Identifiable { let id = UUID(); var plate: Int }

private struct HiddenShortcuts: ViewModifier {
    func body(content: Content) -> some View { content.opacity(0).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true) }
}

/// Plates of the project as a column in the corner, growing upwards, so that any
/// number of them stays clear of the bar in the middle. Below it the object list.
private struct PlateStrip: View {
    @Environment(SliceDocument.self) private var document
    @State private var renaming: PlateInfo?
    @State private var name = ""
    @State private var showsObjects = false

    var body: some View {
        let plates = document.state.plates
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 2) {
                if plates.count > 1 {
                    ScrollView {
                        VStack(spacing: 2) { ForEach(plates) { button($0) } }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    .defaultScrollAnchor(.bottom)
                    .frame(maxHeight: min(CGFloat(plates.count) * 42, 336))
                    .clipShape(.rect(cornerRadius: 20))
                }
                Button("添加盘", systemImage: "plus.rectangle.on.rectangle") { document.run("plate.add") }
                    .labelStyle(.iconOnly).buttonStyle(.plain).frame(minWidth: 44, minHeight: 40).contentShape(.rect)
            }
            .padding(4)
            .fixedSize(horizontal: true, vertical: false)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
            Button("对象", systemImage: "list.bullet.indent") { showsObjects = true }
                .labelStyle(.iconOnly).buttonStyle(.plain).frame(width: 52, height: 48).contentShape(.capsule)
                .glassEffect(.regular.interactive(), in: .capsule)
                .popover(isPresented: $showsObjects, arrowEdge: .leading) { ObjectList() }
        }
        .opacity(document.state.objects.isEmpty ? 0 : 1)
        .alert("盘名称", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { plate in
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("好") { document.run("plate.edit", ["index": plate.index, "name": name]) }
        }
    }

    private func button(_ plate: PlateInfo) -> some View {
        let isCurrent = plate.index == document.state.currentPlate
        return Button { document.selectPlate(plate.index) } label: {
            HStack(spacing: 6) {
                Text(plate.title).lineLimit(1).truncationMode(.tail).frame(maxWidth: 120)
                if plate.blocked { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(isCurrent ? .white : .orange) }
                else if plate.validSlice != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(isCurrent ? .white : .green) }
            }
            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
            .foregroundStyle(isCurrent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 14).frame(height: 40).frame(maxWidth: .infinity)
            .background { if isCurrent { Capsule().fill(.tint) } }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("重命名", systemImage: "pencil") { name = plate.name; renaming = plate }
            Button(plate.locked ? "解锁" : "锁定（不参与自动摆放）", systemImage: plate.locked ? "lock.open" : "lock") { document.run("plate.edit", ["index": plate.index, "locked": !plate.locked]) }
            Button("删除这个盘", systemImage: "trash", role: .destructive) { document.run("plate.delete", ["index": plate.index]) }
        }
    }
}

private struct SliceProgressView: View {
    let progress: SliceDocument.SliceProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(progress.text).lineLimit(1)
                    Spacer()
                    Text("\(progress.percent)%").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.subheadline)
                ProgressView(value: Double(progress.percent), total: 100)
            }
            Button("取消", systemImage: "xmark") { cancel() }.labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
        }
        .padding(.horizontal, 20)
        .frame(width: 420, height: 66)
        .glassEffect(.regular, in: .capsule)
    }
}

struct NoticeBanner: View {
    @Environment(SliceDocument.self) private var document

    var body: some View {
        if let notice = document.notice {
            HStack(spacing: 10) {
                Image(systemName: notice.kind == .info ? "info.circle.fill" : notice.kind == .warning ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(notice.kind == .info ? AnyShapeStyle(.tint) : AnyShapeStyle(notice.kind == .warning ? .orange : .red))
                Text(notice.text).font(.subheadline)
                Button("关闭", systemImage: "xmark") { document.notice = nil }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).font(.footnote)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: 620)
            .fixedSize(horizontal: false, vertical: true)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: notice.id) {
                try? await Task.sleep(for: .seconds(notice.kind == .info ? 3.5 : 8))
                if !Task.isCancelled, document.notice?.id == notice.id { withAnimation { document.notice = nil } }
            }
            .accessibilityAddTraits(.isStaticText)
        }
    }
}
