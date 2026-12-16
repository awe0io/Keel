import KeelCore
import SwiftUI
import WebKit

/// An email body in a web view that cannot run the email's script or reach
/// the network on its own. It sizes itself to its content so it scrolls with
/// the rest of the reader.
struct MessageBodyView: UIViewRepresentable {
    let html: String
    /// The blobs the body may load: this email's own parts.
    let blobs: [String: BlobFile]
    @Binding var height: CGFloat
    let loadBlob: @MainActor (String, String, String) async throws -> Data
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> BodyWebView {
        let configuration = WKWebViewConfiguration()
        // The email's own JavaScript never runs; the sizing script below is
        // the app's and still does.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        configuration.dataDetectorTypes = [.link, .phoneNumber]
        configuration.setURLSchemeHandler(context.coordinator.blobs, forURLScheme: MessageRenderer.blobScheme)

        let webView = BodyWebView(frame: .zero, configuration: configuration)
        // Rotated, or the iPad window resized: fitted to the new width.
        webView.onWidthChange = { [weak coordinator = context.coordinator, weak webView] in
            guard let coordinator, let webView else { return }
            coordinator.fit(webView)
        }
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.navigationDelegate = context.coordinator
        context.coordinator.watch(webView)
        context.coordinator.load(html, in: webView)
        return webView
    }

    func updateUIView(_ webView: BodyWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.blobs.allowed = blobs
        context.coordinator.load(html, in: webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: MessageBodyView
        let blobs: BlobSchemeHandler
        private var loadedHTML: String?
        private var observation: NSKeyValueObservation?

        init(parent: MessageBodyView) {
            self.parent = parent
            blobs = BlobSchemeHandler(load: parent.loadBlob)
            blobs.allowed = parent.blobs
        }

        func load(_ html: String, in webView: WKWebView) {
            guard html != loadedHTML else { return }
            loadedHTML = html
            webView.loadHTMLString(html, baseURL: nil)
        }

        func watch(_ webView: WKWebView) {
            observation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] scrollView, _ in
                let height = scrollView.contentSize.height
                Task { @MainActor in self?.setHeight(height) }
            }
        }

        private func setHeight(_ height: CGFloat) {
            let rounded = ceil(height)
            guard rounded > 0, abs(rounded - parent.height) > 1 else { return }
            parent.height = rounded
        }

        /// Wide newsletters are scaled down to fit, as the system mail app does.
        private static let fitScript = """
            (function () {
              var root = document.documentElement, body = document.body;
              body.style.zoom = '';
              var width = root.scrollWidth, viewport = window.innerWidth;
              if (width > viewport + 2) { body.style.zoom = String(viewport / width); }
              return Math.ceil(root.scrollHeight);
            })();
            """

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            fit(webView)
        }

        func fit(_ webView: WKWebView) {
            webView.evaluateJavaScript(Self.fitScript) { [weak self] result, _ in
                if let height = result as? Double {
                    Task { @MainActor in self?.setHeight(CGFloat(height)) }
                }
            }
        }

        /// The system can kill the web content process (memory pressure, or a
        /// busy simulator); the view then stays blank. Load the body again.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let html = loadedHTML else { return }
            loadedHTML = nil
            load(html, in: webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async
            -> WKNavigationActionPolicy
        {
            guard let url = navigationAction.request.url else { return .cancel }
            // A link to a place in the mail itself ("#section"): not a page
            // to open, and not an error (#73).
            if url.scheme == "about", url.fragment != nil { return .allow }
            if navigationAction.navigationType == .linkActivated {
                parent.open(url)
                return .cancel
            }
            // The initial loadHTMLString navigation and nothing else.
            return url.scheme == "about" ? .allow : .cancel
        }
    }
}

/// Serves `keel-blob://blob/<blobId>` from the JMAP download endpoint, so
/// inline images show without the web view ever touching the network. Only
/// the email's own parts: a blob id the email wrote into its HTML itself
/// would otherwise fetch anything in the account with its credentials.
@MainActor
final class BlobSchemeHandler: NSObject, WKURLSchemeHandler {
    private let load: @MainActor (String, String, String) async throws -> Data
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    var allowed: [String: BlobFile] = [:]

    init(load: @escaping @MainActor (String, String, String) async throws -> Data) {
        self.load = load
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, let reference = MessageRenderer.blobReference(from: url),
            let file = allowed[reference.blobId]
        else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        // Type and name from the email's own part, not from the URL.
        let blob = (blobId: reference.blobId, type: file.type, name: file.name)
        let key = ObjectIdentifier(urlSchemeTask)
        tasks[key] = Task { [weak self] in
            do {
                let data = try await self?.load(blob.blobId, blob.type, blob.name) ?? Data()
                guard let self, self.tasks[key] != nil else { return }
                let response = URLResponse(
                    url: url, mimeType: blob.type, expectedContentLength: data.count, textEncodingName: nil)
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard let self, self.tasks[key] != nil else { return }
                urlSchemeTask.didFailWithError(error)
            }
            self?.tasks[key] = nil
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        tasks[key]?.cancel()
        tasks[key] = nil
    }
}

/// Tells when its width changes, so a wide email is fitted again.
final class BodyWebView: WKWebView {
    var onWidthChange: (() -> Void)?
    private var width: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let now = bounds.width
        guard abs(now - width) > 1 else { return }
        let first = width == 0
        width = now
        if !first { onWidthChange?() }
    }
}
