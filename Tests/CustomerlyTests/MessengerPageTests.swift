import WebKit
import XCTest
@testable import CustomerlySDK

/// Drives the SDK's bridge and navigation delegate from a real WebView that embeds a third-party frame.
@MainActor
final class MessengerPageTests: XCTestCase {
    private let sdk = Customerly()
    private lazy var navigation = NavigationRecorder(sdk: sdk)
    private var webView: WKWebView!
    private var openedURLs: [URL] = []
    private var leads: [String?] = []

    override func setUp() async throws {
        try await super.setUp()
        sdk.openURL = { [unowned self] in openedURLs.append($0) }
        sdk.setOnLeadGenerated { [unowned self] in leads.append($0) }

        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(sdk, name: "customerlyNative")
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 300), configuration: configuration)
        webView.navigationDelegate = navigation
        sdk.messengerNavigation = webView.loadHTMLString(Self.html, baseURL: MessengerPage.url)
        try await waitUntil { self.leads.contains("host") }
        navigation.policies = []
    }

    override func tearDown() async throws {
        sdk.removeAllCallbacks()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "customerlyNative")
        try await super.tearDown()
    }

    func testOnlyTheMessengerPageReachesTheBridge() async throws {
        // The frame posts to the bridge first and to the page after, so once "relayed" is in, "frame" was handled.
        try await run("frame.contentWindow.postMessage('bridge', '*')")
        try await waitUntil { self.leads.contains("relayed") }
        XCTAssertEqual(leads, ["host", "relayed"])
    }

    func testClickedLinksOpenOnlyWithAllowedSchemes() async throws {
        for href in ["https://example.com/a", "mailto:a@example.com", "myapp://action", "ftp://example.com"] {
            try await navigate("link.href = '\(href)'; link.click()")
        }
        XCTAssertEqual(openedURLs.map(\.absoluteString),
                       ["https://example.com/a", "mailto:a@example.com"])
        XCTAssertEqual(navigation.policies, Array(repeating: .cancel, count: 4))
    }

    func testExternalSchemes() throws {
        for url in ["http://a.com", "HTTPS://a.com", "mailto:a@a.com", "tel:123", "sms:123"] {
            XCTAssertTrue(MessengerPage.canOpenExternally(try XCTUnwrap(URL(string: url))), url)
        }
        for url in ["myapp://a", "file:///etc/hosts", "javascript:alert(1)", "ftp://a.com", "relative"] {
            XCTAssertFalse(MessengerPage.canOpenExternally(try XCTUnwrap(URL(string: url))), url)
        }
    }

    func testFramesCannotReplaceTheMessengerPageOrOpenAppLinks() async throws {
        try await navigate("frame.contentWindow.postMessage('home', '*')")
        try await navigate("frame.contentWindow.postMessage('scheme', '*')")
        XCTAssertEqual(navigation.policies, [.cancel, .cancel])
        XCTAssertEqual(openedURLs, [])
    }

    // MARK: - Helpers

    private func run(_ script: String) async throws {
        _ = try await webView.evaluateJavaScript("""
            var frame = document.getElementById('frame'), link = document.getElementById('link'); \(script); 1
            """)
    }

    /// Runs a script that navigates, and waits for the SDK to decide on that navigation.
    private func navigate(_ script: String) async throws {
        let count = navigation.policies.count
        try await run(script)
        try await waitUntil { self.navigation.policies.count > count }
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static let html = """
        <body>
          <a id="link" target="_blank">link</a>
          <script>
            function lead(email) {
              window.webkit.messageHandlers.customerlyNative.postMessage(
                JSON.stringify({type: 'onLeadGenerated', data: {email: email}}));
            }
            addEventListener('message', function() { lead('relayed'); });
          </script>
          <iframe id="frame" sandbox="allow-scripts allow-top-navigation" onload="lead('host')" srcdoc="
            <a id='a' target='_top' href='myapp://action'>x</a>
            <script>
              addEventListener('message', function(e) {
                if (e.data == 'bridge') {
                  window.webkit.messageHandlers.customerlyNative.postMessage(
                    JSON.stringify({type: 'onLeadGenerated', data: {email: 'frame'}}));
                  parent.postMessage('done', '*');
                }
                if (e.data == 'home') top.location = 'https://customerly.io/';
                if (e.data == 'scheme') document.getElementById('a').click();
              });
            </script>"></iframe>
        </body>
        """
}

/// Forwards navigation decisions to the SDK and records them.
@MainActor
private final class NavigationRecorder: NSObject, WKNavigationDelegate {
    private let sdk: Customerly
    var policies: [WKNavigationActionPolicy] = []

    init(sdk: Customerly) {
        self.sdk = sdk
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        sdk.webView(webView, didCommit: navigation)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        sdk.webView(webView, decidePolicyFor: navigationAction) { policy in
            self.policies.append(policy)
            decisionHandler(policy)
        }
    }
}
