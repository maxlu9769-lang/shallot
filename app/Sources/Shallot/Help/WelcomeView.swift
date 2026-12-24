import SwiftUI

/// Shown at the first launch, and again from the help menu: what the app is, which
/// printer, how to reach it, how to handle the 3D view. Every page can be skipped.
struct WelcomeView: View {
    @Environment(AppModel.self) private var app
    @State private var path: [Page] = []
    private enum Page: Hashable { case printer, connection, controls }

    var body: some View {
        NavigationStack(path: $path) {
            welcome
                .toolbar { skip }
                .navigationDestination(for: Page.self) { page in
                    Group {
                        switch page {
                        case .printer: printer
                        case .connection: ConnectionPage { path.append(.controls) }
                        case .controls: controls
                        }
                    }
                    .toolbar { skip }
                }
        }
        .presentationSizing(.page)
        .interactiveDismissDisabled()
    }

    private var skip: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { Button("跳过") { app.showsWelcome = false }.tint(.primary) }
    }

    private var welcome: some View {
        ScrollView {
            VStack(spacing: 36) {
                VStack(spacing: 18) {
                    if let icon = app.appearance.icon.preview {
                        Image(uiImage: icon).resizable().frame(width: 104, height: 104).clipShape(.rect(cornerRadius: 24)).accessibilityHidden(true)
                    }
                    Text("欢迎使用 \(Brand.name)").font(.largeTitle.bold())
                }
                VStack(alignment: .leading, spacing: 26) {
                    feature("square.3.layers.3d", "完整的切片器", "Bambu Studio 的切片内核和官方预设，全部参数都能调整。切片在这台 iPad 上完成。")
                    feature("hand.draw", "为触摸设计", "直接用手指移动、旋转和缩放模型。接上键盘和鼠标，操作和桌面软件一样。")
                    feature("printer", "从切片到打印", "在同一个网络里直接发送到打印机，随时查看进度、温度和摄像头。")
                }
                .frame(maxWidth: 520)
            }
            .frame(maxWidth: .infinity).padding(.horizontal, 40).padding(.bottom, 24)
            .containerRelativeFrame(.vertical) { height, _ in height * 0.92 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaBar(edge: .bottom) { WelcomeButtons(title: "继续") { path.append(.printer) } }
    }

    private func feature(_ symbol: String, _ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 20) {
            Image(systemName: symbol).font(.system(size: 30)).foregroundStyle(.tint).frame(width: 48).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var printer: some View {
        ScrollView {
            PageHeader(title: "你用哪台打印机？", text: "选机型和喷嘴直径，之后可以在切片页左上角更换。")
            PrinterGrid().padding(.horizontal, 24).padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaBar(edge: .bottom) { WelcomeButtons(title: "继续") { path.append(.connection) } }
    }

    private var controls: some View {
        ScrollView {
            PageHeader(title: "怎么操作", text: "随时可以在主页右上角的问号里再看一遍。")
            ControlsList().padding(.horizontal, 32).padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaBar(edge: .bottom) {
            WelcomeButtons(title: "用示例模型试一遍", action: { app.showsWelcome = false; app.startTour() },
                           second: "直接开始", secondAction: { app.showsWelcome = false })
                .disabled(!app.document.isReady)
        }
    }
}

private struct PageHeader: View {
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.title.bold())
            Text(text).font(.body).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.horizontal, 40).padding(.bottom, 20)
    }
}

/// The main button at the bottom of a page and, if there is a choice, a second one below it.
private struct WelcomeButtons: View {
    let title: LocalizedStringKey
    var isDisabled = false
    let action: () -> Void
    var second: LocalizedStringKey?
    var secondAction: () -> Void = {}

    var body: some View {
        VStack(spacing: 10) {
            Button(action: action) { Text(title).font(.headline).frame(width: 320) }
                .buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction).disabled(isDisabled)
            if let second { Button(second, action: secondAction).buttonStyle(.borderless).frame(minHeight: 36) }
        }
        .padding(.vertical, 16).frame(maxWidth: .infinity)
    }
}

/// Address and access code; stays on the page until the printer has answered.
private struct ConnectionPage: View {
    @Environment(AppModel.self) private var app
    let next: () -> Void
    @State private var profile = PrinterProfile()
    @State private var hasTried = false

    var body: some View {
        let printer = app.printer
        Form {
            Section { PrinterFields(profile: $profile) } header: {
                PageHeader(title: "连接打印机", text: "可以先跳过，之后在设备页添加。").textCase(nil).foregroundStyle(.primary)
            } footer: { PrinterFields.help }
            if hasTried {
                Section {
                    HStack(spacing: 12) {
                        switch printer.link {
                        case .connected: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        default: ProgressView()
                        }
                        Text(printer.stateText)
                    }
                }
            }
        }
        .safeAreaBar(edge: .bottom) {
            if printer.isLive { WelcomeButtons(title: "继续", action: next) }
            else {
                WelcomeButtons(title: "连接", isDisabled: !profile.isConfigured, action: { hasTried = true; printer.update(profile) },
                               second: "以后再说", secondAction: next)
            }
        }
        .onAppear { profile = printer.profile }
    }
}
