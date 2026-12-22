import UIKit
import WebKit

/// 全屏 WebView 加载在线版，实现 OTA：网页在 GitHub Pages 更新后，
/// App 下次打开自动是新版（在线版自身也有版本检查逻辑）。
final class WebViewController: UIViewController {
    static let homeURL = URL(string: "https://kgdjcf624.github.io/haomaguan/")!

    private var webView: WKWebView!
    private let bluetoothBridge = BluetoothBridge()
    private let progressView = UIProgressView(progressViewStyle: .bar)
    private var progressObservation: NSKeyValueObservation?
    private var hasLoadedOnce = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let configuration = WKWebViewConfiguration()
        // 持久化数据存储：localStorage 工程数据保留在 App 内
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true

        let contentController = configuration.userContentController
        contentController.add(MessageHandler(bridge: bluetoothBridge),
                              name: "haomaguanBluetooth")
        if let polyfillURL = Bundle.main.url(forResource: "polyfill", withExtension: "js"),
           let polyfill = try? String(contentsOf: polyfillURL, encoding: .utf8) {
            contentController.addUserScript(WKUserScript(
                source: polyfill,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        }

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        progressView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progressView)
        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        progressObservation = webView.observe(\.estimatedProgress) { [weak self] webView, _ in
            guard let self else { return }
            self.progressView.progress = Float(webView.estimatedProgress)
            self.progressView.isHidden = webView.estimatedProgress >= 1
        }

        bluetoothBridge.webView = webView
        bluetoothBridge.presenterProvider = { [weak self] in self }

        loadHome()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    private func loadHome() {
        // 优先走网络拿最新版（OTA），离线时 WKWebView 会用已有缓存
        var request = URLRequest(url: Self.homeURL)
        request.cachePolicy = .reloadRevalidatingCacheData
        webView.load(request)
    }

    @objc private func appWillEnterForeground() {
        // 回到前台不强制刷新（避免打断录入）；在线版自身会查 version.json。
        // 只有首次加载失败过才重试。
        if !hasLoadedOnce {
            loadHome()
        }
    }

    private func showLoadError(_ error: Error) {
        let alert = UIAlertController(
            title: "打不开号码管在线版",
            message: "\(error.localizedDescription)\n请确认手机能上网后重试。工程数据存在 App 本地，不会丢。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "重试", style: .default) { [weak self] _ in
            self?.loadHome()
        })
        present(alert, animated: true)
    }
}

/// 弱引用转发，避免 WKUserContentController 强引用造成循环。
private final class MessageHandler: NSObject, WKScriptMessageHandler {
    private weak var bridge: BluetoothBridge?
    init(bridge: BluetoothBridge) { self.bridge = bridge }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        bridge?.handle(message: message)
    }
}

extension WebViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow); return
        }
        if url.scheme == "blob" || url.scheme == "data" || url.scheme == "about" {
            // 导出 JSON/Excel 的 blob 下载走 WKDownloadDelegate
            decisionHandler(.allow)
        } else if url.scheme == "http" || url.scheme == "https" {
            if url.host == Self.homeURL.host {
                decisionHandler(.allow)
            } else {
                // 外部链接用 Safari 打开，不离开号码管页面
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            }
        } else {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    func webView(_ webView: WKWebView,
                 navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasLoadedOnce = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if !hasLoadedOnce { showLoadError(error) }
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !hasLoadedOnce { showLoadError(error) }
    }
}

extension WebViewController: WKDownloadDelegate {
    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(suggestedFilename)
        try? FileManager.default.removeItem(at: url)
        completionHandler(url)
    }

    func downloadDidFinish(_ download: WKDownload) {
        // 导出文件（如 JSON/Excel 备份）下载完成后弹分享菜单存到文件/微信
        guard let url = download.progress.fileURL else { return }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = share.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY,
                                        width: 0, height: 0)
        }
        present(share, animated: true)
    }
}

extension WebViewController: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text)
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // target=_blank 链接：在本页打开同站页面，外站交 Safari
        if let url = navigationAction.request.url {
            if url.host == Self.homeURL.host {
                webView.load(navigationAction.request)
            } else {
                UIApplication.shared.open(url)
            }
        }
        return nil
    }

    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}
