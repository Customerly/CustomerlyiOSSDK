import WebKit

/// Identifies the page the SDK loads in its WebView, and what that page is allowed to do.
enum MessengerPage {
    static let host = "customerly.io"
    static let url = URL(string: "https://\(host)/")!

    private static let externalSchemes: Set<String> = ["http", "https", "mailto", "tel", "sms"]

    /// Messages and articles can embed third-party iframes, and WebKit exposes the native bridge to them too.
    static func isSender(of message: WKScriptMessage) -> Bool {
        let origin = message.frameInfo.securityOrigin
        return message.frameInfo.isMainFrame && origin.protocol == "https" && origin.host == host
    }

    static func canOpenExternally(_ url: URL) -> Bool {
        url.scheme.map { externalSchemes.contains($0.lowercased()) } ?? false
    }
}
