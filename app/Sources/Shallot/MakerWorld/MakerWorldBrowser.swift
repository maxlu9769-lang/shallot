import Observation
import SwiftUI
import UIKit
import WebKit

/// MakerWorld inside the app: the page the site offers for embedding in Bambu Studio
/// (`/studio/webview`), which talks to the program around it through `window.wx`.
///
/// Signing in happens on Bambu Lab's own page. The desktop app gets the session through
/// its closed network plug-in; here the site signs in by itself and the web view keeps
/// its cookies. The app reads neither the password nor the cookies.
@Observable
@MainActor
final class MakerWorldBrowser: NSObject {
    enum Region: String, CaseIterable, Identifiable {
        case global, china
        var id: String { rawValue }
        var title: String { self == .global ? loc("全球站") : loc("中国大陆站") }
        var host: String { self == .global ? "makerworld.com" : "makerworld.com.cn" }
        var home: URL { URL(string: "https://\(host)/\(Language.site)/studio/webview?from=bambustudio")! }
        /// Where the site's own "Log in" button leads: Bambu Lab's account page, told to
        /// hand a ticket to MakerWorld, which turns it into a session.
        var signIn: URL {
            func encoded(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text }
            let account = self == .global ? "https://bambulab.com" : "https://bambulab.cn"
            let ticket = "https://\(host)/api/sign-in/ticket?to=" + encoded(home.absoluteString)
            return URL(string: "\(account)/\(Language.site)/sign-in?ticket=1&to=" + encoded(ticket))!
        }
    }

    /// Part of a model page that is on its way into the workspace.
    struct Transfer: Equatable { var name: String; var fraction: Double? }

    /// Host and path, so that it is clear who asks for a password.
    private(set) var address = ""
    private(set) var progress = 1.0
    private(set) var isLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var transfer: Transfer?
    private(set) var failure: String?
    var region: Region {
        didSet {
            guard region != oldValue else { return }
            UserDefaults.standard.set(region.rawValue, forKey: "makerworld.region")
            goHome()
        }
    }
    /// A second window opened by the page, e.g. to sign in with another service.
    var popup: WKWebView?

    /// Receives finished downloads.
    @ObservationIgnored var onModel: ((URL) -> Void)?
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []
    @ObservationIgnored private var downloads: [ObjectIdentifier: URL] = [:]
    @ObservationIgnored private var transferTask: Task<Void, Never>?
    @ObservationIgnored private weak var signInWindow: WKWebView?

    @ObservationIgnored private(set) lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default() // keeps the sign-in between launches
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        // As in `WebView::CreateWebView`: tells the site to use its layout for the program
        // instead of the one for browsers, and which language and appearance to show.
        let isDark = UITraitCollection.current.userInterfaceStyle == .dark
        configuration.applicationNameForUserAgent = "BBL-Slicer/v02.09.02.62 (\(isDark ? "dark" : "light")) BBL-Language/\(Language.site)"
        // The name of the bridge that Bambu Studio's web views have.
        configuration.userContentController.addUserScript(WKUserScript(source: "window.wx = window.webkit.messageHandlers.wx;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(source: Self.tapScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.add(self, name: "wx")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        #if targetEnvironment(simulator)
        view.isInspectable = true
        #endif
        observers = [
            view.observe(\.url) { [weak self] view, _ in MainActor.assumeIsolated { self?.address = Self.address(view.url) } },
            view.observe(\.estimatedProgress) { [weak self] view, _ in MainActor.assumeIsolated { self?.progress = view.estimatedProgress } },
            view.observe(\.isLoading) { [weak self] view, _ in MainActor.assumeIsolated { self?.isLoading = view.isLoading } },
            view.observe(\.canGoBack) { [weak self] view, _ in MainActor.assumeIsolated { self?.canGoBack = view.canGoBack } },
            view.observe(\.canGoForward) { [weak self] view, _ in MainActor.assumeIsolated { self?.canGoForward = view.canGoForward } },
        ]
        return view
    }()

    override init() {
        let stored = UserDefaults.standard.string(forKey: "makerworld.region").flatMap(Region.init)
        region = stored ?? (Locale.current.region == .chinaMainland ? .china : .global)
        super.init()
    }

    func start() { if webView.url == nil { goHome() } }
    func goHome() { failure = nil; webView.load(URLRequest(url: region.home)) }

    /// Opens the site's own sign-in in a separate window, as the desktop app does. It
    /// shares the cookies with the main view but not its identification: for the
    /// program's layout the site expects the program to have signed in already.
    func signIn() {
        failure = nil
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        let window = WKWebView(frame: .zero, configuration: configuration)
        window.navigationDelegate = self
        window.uiDelegate = self
        #if targetEnvironment(simulator)
        window.isInspectable = true
        #endif
        signInWindow = window
        popup = window
        window.load(URLRequest(url: region.signIn))
    }

    /// The account page leads back to MakerWorld, which sets its cookie on the way; as
    /// soon as a page of MakerWorld opens, the sign-in is complete.
    private func followSignIn(_ view: WKWebView) {
        guard view === signInWindow, let url = view.url, let host = url.host()?.lowercased(),
              Region.allCases.contains(where: { host == $0.host || host.hasSuffix("." + $0.host) }),
              !url.path().contains("agree-terms") else { return } // new accounts confirm the terms first
        signInWindow = nil
        popup = nil
        reload() // still at the model that was being looked at
    }

    private static func address(_ url: URL?) -> String {
        guard let url, let host = url.host() else { return "" }
        return host + (url.path().count > 1 ? url.path() : "")
    }
    func reload() { failure = nil; if webView.url == nil { goHome() } else { webView.reload() } }

    func search(_ text: String) {
        var parts = URLComponents(string: "https://\(region.host)/\(Language.site)/studio/webview/search")!
        parts.queryItems = [URLQueryItem(name: "from", value: "bambustudio"), URLQueryItem(name: "keyword", value: text)]
        if let url = parts.url { webView.load(URLRequest(url: url)) }
    }

    /// Forgets the account and everything else the site has stored.
    func signOut() {
        Task {
            await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            goHome()
        }
    }

    /// The page is made for a mouse: its cards change under the pointer, and WebKit then
    /// takes the first tap of a finger for pointing only. A tap on a link that caused no
    /// click within a moment is followed by one.
    private static let tapScript = """
    (() => {
      let start = null;
      addEventListener('touchstart', e => { const t = e.touches[0]; start = e.touches.length === 1 ? { x: t.clientX, y: t.clientY, at: Date.now() } : null; }, { passive: true, capture: true });
      addEventListener('touchmove', e => { const t = e.touches[0]; if (start && Math.hypot(t.clientX - start.x, t.clientY - start.y) > 10) start = null; }, { passive: true, capture: true });
      addEventListener('touchend', e => {
        const link = start && Date.now() - start.at < 400 && e.target.closest && e.target.closest('a[href]');
        start = null;
        if (!link) return;
        let clicked = false;
        const seen = () => { clicked = true; };
        addEventListener('click', seen, { once: true, capture: true });
        setTimeout(() => { removeEventListener('click', seen, true); if (!clicked) link.click(); }, 450);
      }, { passive: true, capture: true });
    })();
    """

    // MARK: Models

    /// Hosts that serve MakerWorld's files; the same list as in Bambu Studio. A page
    /// must not be able to make the app fetch anything else.
    static let trustedHosts: Set<String> = [
        "makerworld.bblmw.com", "makerworld.bblmw.cn", "public-cdn.bblmw.com",
        "or-cloud-makerlab-prod.s3-accelerate.amazonaws.com", "sh-makerlab-prod.oss-cn-shanghai.aliyuncs.com",
    ]

    /// "Open in Bambu Studio" links: `bambustudio://open?file=<url>` and
    /// `bambustudioopen://<url>`, optionally followed by `&name=<file name>`.
    nonisolated static func modelLink(_ url: URL) -> (url: URL, name: String?)? {
        let text = url.absoluteString
        var encoded: Substring
        if text.lowercased().hasPrefix("bambustudioopen://") { encoded = text.dropFirst("bambustudioopen://".count) }
        else if text.lowercased().hasPrefix("bambustudio://"), let start = text.range(of: "file=") { encoded = text[start.upperBound...] }
        else { return nil }
        // The address is percent-encoded as a whole; its own query must stay encoded.
        guard var address = encoded.contains("://") ? String(encoded) : encoded.removingPercentEncoding else { return nil }
        var name: String?
        if let range = address.range(of: "&name=") {
            let text = String(address[range.upperBound...])
            name = text.removingPercentEncoding ?? text
            address = String(address[..<range.lowerBound])
        }
        guard var parts = URLComponents(string: address), parts.scheme == "https" || parts.scheme == "http", parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = "https"
        return parts.url.map { ($0, name) }
    }

    /// Fetches the model of an "Open in Bambu Studio" link, from the page or from Safari.
    func open(_ link: URL) {
        guard let (url, name) = Self.modelLink(link) else { failure = loc("这个链接里没有模型文件"); return }
        fetch(url, name: name)
    }

    private func fetch(_ url: URL, name: String?) {
        guard let host = url.host()?.lowercased(), Self.trustedHosts.contains(host) else {
            failure = loc("已拦截：下载地址不属于 MakerWorld（\(url.host() ?? "?")）")
            return
        }
        let title = name ?? url.lastPathComponent
        failure = nil
        transfer = Transfer(name: title, fraction: nil)
        transferTask?.cancel()
        transferTask = Task {
            defer { transfer = nil }
            do {
                let watcher = DownloadWatcher { [weak self] fraction in
                    Task { @MainActor in if self?.transfer != nil { self?.transfer?.fraction = fraction } }
                }
                let (file, response) = try await URLSession.shared.download(from: url, delegate: watcher)
                guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else { failure = loc("下载失败，链接可能已过期，请在页面上重试"); return }
                let target = try Self.target(name ?? response.suggestedFilename ?? url.lastPathComponent)
                try FileManager.default.moveItem(at: file, to: target)
                onModel?(target)
            } catch is CancellationError {} catch let error as URLError where error.code == .cancelled {} catch {
                failure = loc("下载失败：\(error.localizedDescription)")
            }
        }
    }

    func cancelTransfer() { transferTask?.cancel(); transfer = nil }
    func dismissFailure() { failure = nil }

    /// A fresh folder per file, so the name of the model survives.
    nonisolated private static func target(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("makerworld/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var clean = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "_")
        if clean.isEmpty { clean = loc("模型") + ".3mf" }
        if (clean as NSString).pathExtension.isEmpty { clean += ".3mf" }
        return folder.appendingPathComponent(clean)
    }

    nonisolated private static let modelTypes: Set<String> = ["3mf", "stl", "obj"]
}

private final class DownloadWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?
    init(report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in report(progress.fractionCompleted) }
    }
}

// MARK: - Messages from the page

extension MakerWorldBrowser: WKScriptMessageHandler {
    /// The commands are those of `GUI_App::handle_web_request`. Only MakerWorld itself may send them.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let host = message.frameInfo.securityOrigin.host.lowercased()
        guard message.frameInfo.isMainFrame, Region.allCases.contains(where: { host == $0.host || host.hasSuffix("." + $0.host) }) else { return }
        guard let text = message.body as? String, let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let command = object["command"] as? String else { return }
        switch command {
        case "makerworld_model_open":
            guard let model = object["model"] as? [String: Any], let encoded = model["url"] as? String else { return }
            // Same form as in the links, without the scheme.
            guard let link = URL(string: "bambustudioopen://" + encoded), let (url, name) = Self.modelLink(link) else { failure = loc("这个链接里没有模型文件"); return }
            fetch(url, name: name ?? model["name"] as? String)
        case "homepage_login_or_register": signIn()
        case "common_openurl":
            if let text = object["url"] as? String, let url = URL(string: text), url.scheme == "https" || url.scheme == "http" { UIApplication.shared.open(url) }
        default:
            #if targetEnvironment(simulator)
            NSLog("MakerWorld: unhandled command %@", command)
            #endif
        }
    }
}

// MARK: - Page events

extension MakerWorldBrowser: WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        switch scheme {
        case "bambustudio", "bambustudioopen": open(url); return .cancel
        case "http", "https", "about", "blob", "data": return action.shouldPerformDownload ? .download : .allow
        default: return .cancel // no other apps from here
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let isModel = response.response.suggestedFilename.map { Self.modelTypes.contains(($0 as NSString).pathExtension.lowercased()) } ?? false
        return isModel || !response.canShowMIMEType ? .download : .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { followSignIn(webView) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let error = error as NSError
        // Cancelled, or turned into a download: nothing went wrong.
        if error.code == NSURLErrorCancelled || (error.domain == "WebKitErrorDomain" && error.code == 102) { return }
        failure = loc("无法打开 MakerWorld：\(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Links to a new tab stay in this view. Windows that a script opens at a given
        // size (sign-in with other services) need their own to report back.
        if windowFeatures.width == nil, let url = action.request.url, url.scheme != "about" {
            if url.scheme?.hasPrefix("bambustudio") == true { open(url) } else { webView.load(action.request) }
            return nil
        }
        let window = WKWebView(frame: .zero, configuration: configuration)
        window.navigationDelegate = self
        window.uiDelegate = self
        popup = window
        return window
    }

    func webViewDidClose(_ webView: WKWebView) { if webView === popup { popup = nil } }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard Self.modelTypes.contains((suggestedFilename as NSString).pathExtension.lowercased()) else {
            failure = loc("不支持「\(suggestedFilename)」，可以打开 3MF、STL 和 OBJ")
            return nil
        }
        guard let target = try? Self.target(suggestedFilename) else { return nil }
        downloads[ObjectIdentifier(download)] = target
        transfer = Transfer(name: suggestedFilename, fraction: nil)
        return target
    }

    func downloadDidFinish(_ download: WKDownload) {
        transfer = nil
        if let url = downloads.removeValue(forKey: ObjectIdentifier(download)) { onModel?(url) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        transfer = nil
        if downloads.removeValue(forKey: ObjectIdentifier(download)) != nil { failure = loc("下载失败：\(error.localizedDescription)") }
    }
}
