import AppKit
import WebKit
import FileFlussCore

/// A service's own sign-in page in a window of its own, for services that
/// guard their sign-in with a captcha (IDrive, TeraBox). The user signs in
/// there, on the service's page; FileFluss only reads what `read` takes from
/// the page once `isSignedIn` says the sign-in is done. Nothing typed on the
/// page passes through FileFluss.
///
/// Each sign-in starts from an empty, throwaway web store, so one account's
/// session never carries over into the next.
@MainActor
final class WebSignInWindow: NSObject, NSWindowDelegate, WKNavigationDelegate {
    /// The sign-in on screen, kept alive until it ends.
    private static var current: WebSignInWindow?

    private let window: NSWindow
    private let webView: WKWebView
    private let isSignedIn: (URL) -> Bool
    private let read: @MainActor (WKWebView, URL) async -> (any Sendable)?
    private var continuation: CheckedContinuation<(any Sendable)?, Never>?
    private var poll: Task<Void, Never>?
    private var isReading = false

    /// Shows `startURL` and returns what `read` took from the page once the
    /// user has signed in, or nil when they close the window first.
    static func signIn<Result: Sendable>(
        title: String,
        startURL: URL,
        isSignedIn: @escaping (URL) -> Bool,
        read: @escaping @MainActor (WKWebView, URL) async -> Result?
    ) async -> Result? {
        current?.finish(with: nil)
        let signIn = WebSignInWindow(title: title, isSignedIn: isSignedIn) { webView, url in
            await read(webView, url)
        }
        current = signIn
        let result = await withCheckedContinuation { continuation in
            signIn.continuation = continuation
            signIn.show(startURL)
        }
        return result as? Result
    }

    private init(title: String, isSignedIn: @escaping (URL) -> Bool, read: @escaping @MainActor (WKWebView, URL) async -> (any Sendable)?) {
        self.isSignedIn = isSignedIn
        self.read = read
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Sign-in pages expect a browser; WKWebView alone doesn't say it's Safari.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 980, height: 760), configuration: configuration)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = title
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        webView.navigationDelegate = self
    }

    private func show(_ url: URL) {
        webView.load(URLRequest(url: url))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Web apps store what we wait for a moment after they open, and move
        // between their pages without a navigation, so look every second.
        // The task holds the window until `finish` cancels it.
        poll = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                await self.lookForResult()
            }
        }
    }

    private func lookForResult() async {
        guard continuation != nil, !isReading, let url = webView.url, isSignedIn(url) else { return }
        isReading = true
        defer { isReading = false }
        if let result = await read(webView, url) {
            finish(with: result)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { await lookForResult() }
    }

    private func finish(with result: (any Sendable)?) {
        poll?.cancel()
        poll = nil
        guard let continuation else { return }
        self.continuation = nil
        window.delegate = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        window.close()
        if Self.current === self { Self.current = nil }
        continuation.resume(returning: result)
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: nil)
    }
}

// MARK: - Services

enum IDriveLoginWindow {
    /// IDrive's login page; the account token its web app stores once it has opened.
    static func signIn() async -> String? {
        await WebSignInWindow.signIn(
            title: L10n.text("Sign in to IDrive"),
            startURL: IDriveAPIClient.loginURL,
            isSignedIn: { url in
                url.host?.lowercased() == "www.idrive.com" && url.path.hasPrefix(IDriveAPIClient.webAppPathPrefix)
            },
            read: { webView, _ in
                let token = try? await webView.evaluateJavaScript("window.localStorage.getItem('Token')") as? String
                return token?.isEmpty == false ? token : nil
            }
        )
    }
}

enum TeraBoxLoginWindow {
    /// TeraBox's login page; its sign-in cookies once the user is signed in.
    /// TeraBox opens its AI start page after a sign-in, not the drive, so
    /// any of its pages but the login page counts once the cookie is there.
    static func signIn() async -> TeraBoxCredentials? {
        await WebSignInWindow.signIn(
            title: L10n.text("Sign in to TeraBox"),
            startURL: TeraBoxAPIClient.loginURL,
            isSignedIn: { url in !url.path.hasPrefix("/login") },
            read: { webView, url in
                let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                return TeraBoxAPIClient.credentials(
                    fromCookies: cookies.map { TeraBoxBrowserCookie(name: $0.name, value: $0.value, domain: $0.domain) },
                    pageURL: url
                )
            }
        )
    }
}
