import AppKit
import Foundation
import WebKit

/// Presents an in-app WKWebView window for Amazon OAuth sign-in and intercepts the `/ap/maplanding` callback.
@MainActor
final class AmazonLoginWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private var window: NSWindow?
    private var webView: WKWebView?
    private var oauthSession: AlexaOAuthSession?
    private var onComplete: ((Result<(code: String, cookies: [HTTPCookie]), Error>) -> Void)?
    private var hasCompleted = false

    func present(
        oauthSession: AlexaOAuthSession,
        onComplete: @escaping (Result<(code: String, cookies: [HTTPCookie]), Error>) -> Void
    ) {
        close()

        self.oauthSession = oauthSession
        self.onComplete = onComplete
        self.hasCompleted = false

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 460, height: 640), configuration: config)
        webView.navigationDelegate = self
        webView.customUserAgent = AlexaAuthManager.webUserAgent
        self.webView = webView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign in with Amazon"
        window.contentView = webView
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        self.window = window

        // Seed frc and map-md cookies before loading the OAuth URL
        let cookieStore = config.websiteDataStore.httpCookieStore
        let domain = ".\(oauthSession.baseAmazonPage)"
        let seedCookies: [HTTPCookie] = [
            HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: "frc",
                .value: oauthSession.frc,
                .secure: "TRUE",
            ]),
            HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: "map-md",
                .value: oauthSession.mapMD,
                .secure: "TRUE",
            ]),
        ].compactMap { $0 }

        Task { @MainActor in
            for cookie in seedCookies {
                await cookieStore.setCookie(cookie)
            }
            var request = URLRequest(url: oauthSession.signInURL)
            request.setValue(oauthSession.acceptLanguage, forHTTPHeaderField: "Accept-Language")
            webView.load(request)

            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    func bringToFront() {
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        hasCompleted = true
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        window?.delegate = nil
        window?.close()
        window = nil
        oauthSession = nil
        onComplete = nil
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        if !hasCompleted {
            finish(.failure(AlexaAuthError.cancelled))
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url, handlePossibleCallback(url: url, webView: webView) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if let url = webView.url {
            _ = handlePossibleCallback(url: url, webView: webView)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url {
            _ = handlePossibleCallback(url: url, webView: webView)
        }
    }

    // MARK: - Callback Extraction

    private func handlePossibleCallback(url: URL, webView: WKWebView) -> Bool {
        guard !hasCompleted else { return false }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }

        let isMapLanding = components.path.contains("/ap/maplanding")
        let code = components.queryItems?.first(where: { $0.name == "openid.oa2.authorization_code" })?.value

        guard isMapLanding || (code != nil && !(code?.isEmpty ?? true)) else {
            return false
        }

        guard let authCode = code, !authCode.isEmpty else {
            finish(.failure(AlexaAuthError.missingAuthorizationCode))
            return true
        }

        hasCompleted = true
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        Task { @MainActor in
            let cookies = await cookieStore.allCookies()
            self.finish(.success((code: authCode, cookies: cookies)))
        }
        return true
    }

    private func finish(_ result: Result<(code: String, cookies: [HTTPCookie]), Error>) {
        let callback = onComplete
        close()
        callback?(result)
    }
}
