import WebKit
import XCTest

/// Waits with a limit, so that a WebView that doesn't answer fails the test instead of blocking the run.
@MainActor
enum WebViewTesting {
    struct TimedOut: Error {
        let what: String
    }

    private static var warmedUpWebView: WKWebView?

    /// Starts WebKit once per run: on a fresh simulator the first page can take minutes.
    static func warmUp() async throws {
        guard warmedUpWebView == nil else { return }
        let webView = WKWebView(frame: .zero)
        webView.loadHTMLString("<p>warm</p>", baseURL: nil)
        try await waitUntil("WebKit to start", timeout: 300) { !webView.isLoading }
        _ = try await evaluate("1", in: webView, timeout: 60)
        warmedUpWebView = webView
    }

    static func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw TimedOut(what: what) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    static func evaluate(_ script: String, in webView: WKWebView, timeout: TimeInterval = 20) async throws -> Any? {
        var result: Result<Any?, Error>?
        let start = {
            webView.evaluateJavaScript(script) { value, error in
                result = error.map { .failure($0) } ?? .success(value)
            }
        }
        start()
        try await waitUntil("the script's result", timeout: timeout) { result != nil }
        return try result?.get()
    }
}
