import SwiftUI
import WebKit

struct MakerWorldView: View {
    @Environment(AppModel.self) private var app
    @State private var asksSignOut = false

    private var browser: MakerWorldBrowser { app.makerWorld }

    var body: some View {
        @Bindable var browser = browser
        NavigationStack {
            WebViewHost(view: browser.webView)
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) {
                    if browser.isLoading { ProgressView(value: browser.progress).progressViewStyle(.linear).frame(height: 2) }
                }
                .overlay(alignment: .bottom) { status.padding(.bottom, 24) }
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button("后退", systemImage: "chevron.backward") { browser.webView.goBack() }.disabled(!browser.canGoBack)
                        Button("前进", systemImage: "chevron.forward") { browser.webView.goForward() }.disabled(!browser.canGoForward)
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Text(browser.address).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).frame(maxWidth: 260).padding(.horizontal, 8)
                        Button("模型库首页", systemImage: "house") { browser.goHome() }
                        Button("重新载入", systemImage: "arrow.clockwise") { browser.reload() }
                        Menu("更多", systemImage: "ellipsis") {
                            Button("登录 Bambu Lab 账号…", systemImage: "person.crop.circle") { browser.signIn() }
                            Picker("站点", selection: $browser.region) { ForEach(MakerWorldBrowser.Region.allCases) { Text($0.title).tag($0) } }
                            if let url = browser.webView.url { Link(destination: url) { Label("在 Safari 中打开", systemImage: "safari") } }
                            Button("退出登录…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { asksSignOut = true }
                        }
                    }
                }
                .tint(.primary)
                .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear { browser.start() }
        .sheet(isPresented: Binding(get: { browser.popup != nil }, set: { if !$0 { browser.popup = nil } })) {
            if let popup = browser.popup {
                NavigationStack {
                    PopupPage(view: popup)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭", systemImage: "xmark") { browser.popup = nil } } }
                }
                .presentationSizing(.page)
            }
        }
        .confirmationDialog("退出 MakerWorld 账号？", isPresented: $asksSignOut, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { browser.signOut() }
        } message: { Text("会清除这个 app 里保存的网站登录信息。") }
    }

    @ViewBuilder private var status: some View {
        if let transfer = browser.transfer {
            HStack(spacing: 14) {
                if let fraction = transfer.fraction { ProgressView(value: fraction).frame(width: 140) } else { ProgressView() }
                Text("正在下载 \(transfer.name)").lineLimit(1).truncationMode(.middle).frame(maxWidth: 360)
                Button("取消", systemImage: "xmark") { browser.cancelTransfer() }.labelStyle(.iconOnly).buttonStyle(.plain)
            }
            .padding(.horizontal, 20).frame(height: 54).glassEffect(.regular, in: .capsule)
        } else if let failure = browser.failure {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(failure).frame(maxWidth: 520, alignment: .leading)
                Button("关闭", systemImage: "xmark") { browser.dismissFailure() }.labelStyle(.iconOnly).buttonStyle(.plain)
            }
            .padding(.horizontal, 20).padding(.vertical, 14).glassEffect(.regular, in: .rect(cornerRadius: 24))
        }
    }
}

/// Shows a web view that is owned elsewhere and survives switching tabs.
private struct WebViewHost: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// Shows the address, because this is where passwords are entered.
private struct PopupPage: View {
    let view: WKWebView
    @State private var host = ""

    var body: some View {
        WebViewHost(view: view).ignoresSafeArea(edges: .bottom)
            .navigationTitle(host).navigationBarTitleDisplayMode(.inline)
            .onReceive(view.publisher(for: \.url)) { url in host = url?.host() ?? "" }
    }
}
