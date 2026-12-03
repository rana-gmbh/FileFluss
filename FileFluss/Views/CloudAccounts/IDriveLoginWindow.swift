import AppKit
import WebKit
import FileFlussCore

/// IDrive's own login page in a window of its own. IDrive guards its sign-in
/// with a captcha, so the user signs in there, on IDrive's page, and FileFluss
/// only takes the account token the page leaves behind once IDrive's web app
/// has opened. Nothing typed on the page passes through FileFluss.
///
/// Each sign-in starts from an empty, throwaway web store, so one account's
/// session never carries over into the next.
@MainActor
final class IDriveLoginWindow: NSObject, NSWindowDelegate, WKNavigationDelegate {
    /// The sign-in on screen, kept alive until it ends.
    private static var current: IDriveLoginWindow?

    private let window: NSWindow
    private let webView: WKWebView
    private var continuation: CheckedContinuation<String?, Never>?
    private var pollTimer: Timer?

    /// Shows IDrive's login page and returns the account token once the user
    /// has signed in, or nil when they close the window first.
    static func signIn() async -> String? {
        current?.finish(with: nil)
        let login = IDriveLoginWindow()
        current = login
        return await withCheckedContinuation { continuation in
            login.continuation = continuation
            login.show()
        }
    }

    private override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // IDrive's pages expect a browser; WKWebView alone doesn't say it's Safari.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 980, height: 760), configuration: configuration)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = L10n.text("Sign in to IDrive")
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        webView.navigationDelegate = self
    }

    private func show() {
        webView.load(URLRequest(url: IDriveAPIClient.loginURL))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // The web app stores the token a moment after it opens, and may move
        // between its pages without a navigation, so look every second.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookForToken() }
        }
    }

    private func lookForToken() {
        guard continuation != nil,
              let url = webView.url,
              url.host?.lowercased() == "www.idrive.com",
              url.path.hasPrefix(IDriveAPIClient.webAppPathPrefix) else { return }
        webView.evaluateJavaScript("window.localStorage.getItem('Token')") { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self, let token = result as? String, !token.isEmpty else { return }
                self.finish(with: token)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        lookForToken()
    }

    private func finish(with token: String?) {
        pollTimer?.invalidate()
        pollTimer = nil
        guard let continuation else { return }
        self.continuation = nil
        window.delegate = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        window.close()
        if Self.current === self { Self.current = nil }
        continuation.resume(returning: token)
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: nil)
    }
}
