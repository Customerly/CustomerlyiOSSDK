import UIKit
@preconcurrency import WebKit
import UserNotifications
import os

@MainActor
public class Customerly: NSObject {
    /// Shared singleton instance
    public static let shared = Customerly()

    /// The Customerly iOS SDK version. Kept in sync with `Customerly.podspec` and `README.md`.
    public static let version = "1.3.0"

    /// Enables verbose SDK logging. Off by default so the SDK stays silent in host apps' consoles.
    nonisolated(unsafe) public static var isLoggingEnabled: Bool = false

    nonisolated private static let logSubsystem = "io.customerly.sdk"

    /// Routes SDK diagnostics through the unified logging system, gated by `isLoggingEnabled`.
    /// `nonisolated` so it can be called from any context (e.g. background completion handlers).
    nonisolated static func log(_ message: String) {
        guard isLoggingEnabled else { return }
        if #available(iOS 14.0, *) {
            Logger(subsystem: logSubsystem, category: "Customerly").notice("\(message, privacy: .public)")
        } else {
            NSLog("[Customerly] %@", message)
        }
    }

    private(set) var webView: WKWebView?
    // Container view controller presenting the messenger
    private var controller: UIViewController?
    // Parent view controller for presenting the messenger
    private weak var parentViewController: UIViewController?
    private var settings: CustomerlySettings?
    private var callbacks = CustomerlyCallbacks()
    private var isPresenting: Bool = false
    private var isClosing = false
    // A `show()` received while the messenger is closing, honoured once it's closed.
    private var showAfterClosing: (() -> Void)?
    private var webViewBottomConstraint: NSLayoutConstraint?
    // The view the WebView is laid out in, used to measure the keyboard overlap while presented
    private weak var webViewContainer: UIView?
    private var scrollOffsetObservation: NSKeyValueObservation?
    // The keyboard's last known end frame, in screen coordinates. Kept so the overlap can be
    // recomputed when the container's geometry changes under a keyboard that hasn't moved.
    private var lastKeyboardFrameInScreen: CGRect?
    var openURL: (URL) -> Void = { UIApplication.shared.open($0, options: [:], completionHandler: nil) }

    var launcherURL = "https://messenger.customerly.io/launcher.js"
    var removeDeliveredNotifications: () -> Void = MessengerSession.removeDeliveredNotifications

    // The contact of the current session, and the one last passed to `load(settings:)`.
    private var identity = ContactIdentity.anonymous
    private var loadedIdentity = ContactIdentity.anonymous

    // The page being shown. Until its navigation commits, the WebView still runs the previous page.
    var messengerNavigation: WKNavigation?
    private var isPageCommitted = false
    private var isMessengerReady = false
    // The messenger never retries a failed start: the page has to be loaded again.
    private var hasLoadFailed = false
    private var pageLoadDate = Date()
    var maxStartDuration: TimeInterval = 30
    private var hasNotifiedInitialized = false
    private var pendingCommands: [PendingCommand] = []
    private static let maxPendingCommands = 100

    private struct PendingCommand {
        let script: String
        let onlyWhilePresented: Bool
        let attribute: String?
    }

    private var sessionResetsInFlight = 0
    private var clearsSessionOnLoad = false

    override init() {
        super.init()
    }

    deinit {
        // Removes every observation registered for this object, keyboard notifications included.
        NotificationCenter.default.removeObserver(self)
    }

    /// Loads and initializes the SDK with the provided settings
    ///
    /// Once the SDK is loaded, calling it again only sets the parent, unless the settings carry another user:
    /// the messenger then switches to that user. Settings with no user never sign out the current one.
    /// - Parameters:
    ///   - settings: Configuration settings for the SDK
    ///   - parent: The view controller from which to present the messenger modally
    public func load(settings: CustomerlySettings, parent: UIViewController? = nil) {
        guard webView == nil else {
            // The webview is reused, but a new parent must still be honoured: the previous one is held
            // weakly and may be gone (e.g. a `CustomerlyView` recreated by SwiftUI), leaving `show()` with none.
            if let parent = parent {
                self.parentViewController = parent
            }
            let newIdentity = ContactIdentity(settings)
            if newIdentity != .anonymous, newIdentity != loadedIdentity || !identity.continues(as: newIdentity) {
                loadedIdentity = newIdentity
                update(settings: settings)
            } else {
                reloadIfStartFailed()
            }
            return
        }

        warnIfUnverified(settings)
        self.settings = settings
        self.identity = ContactIdentity(settings)
        self.loadedIdentity = identity
        self.parentViewController = parent

        let config = WKWebViewConfiguration()
        let userContent = config.userContentController
        userContent.add(self, name: "customerlyNative")

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isHidden = true
        wv.backgroundColor = .systemBackground
        wv.isOpaque = false
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        pinScrollOffset(of: wv.scrollView)

        self.webView = wv

        MessengerSession.clearSharedCookies()
        loadMessengerHTML()
    }

    /// Sets a new parent view controller for presenting the messenger
    /// - Parameter parent: The new view controller from which to present the messenger modally
    public func setParent(_ parent: UIViewController) {
        self.parentViewController = parent
    }

    /// Requests notification permissions if needed
    public func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, error in
            if let error = error {
                Customerly.log("Failed to request notification permission: \(error)")
            }
        }
    }

    private func getDeviceInfo() -> [String: Any] {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ??
                     Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ??
                     "Unknown App"
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown Version"
        let deviceName = UIDevice.current.name
        let osVersion = UIDevice.current.systemVersion

        return [
            "os": "ios",
            "app_name": appName,
            "app_version": appVersion,
            "device": "Apple \(deviceName)",
            "os_version": osVersion,
            "sdk_version": Customerly.version
        ]
    }

    private func loadMessengerHTML() {
        guard webView != nil, sessionResetsInFlight == 0 else { return }

        guard let settings = settings else {
            Customerly.log("Error - Settings not available")
            return
        }

        // Create a mutable copy of settings dictionary and add device info
        var settingsWithDevice = settings.dictionary
        settingsWithDevice["device"] = getDeviceInfo()

        let settingsJson = try? JSONSerialization.data(withJSONObject: settingsWithDevice)
        let settingsString = String(data: settingsJson ?? Data(), encoding: .utf8) ?? "{}"

        // The previous page can still store its session after the native cleanup, so its cookies are cleared
        // again here, once that page is gone.
        let clearSessionScript = clearsSessionOnLoad ? """
            document.cookie.split("; ").forEach(function(cookie) {
              var name = cookie.split("=")[0];
              if (name.indexOf("\(MessengerSession.cookiePrefix)") === 0) {
                document.cookie = name + "=; domain=\(MessengerPage.host); path=/; max-age=0; secure; samesite=none";
              }
            });
            """ : ""

        let html = """
        <!DOCTYPE html>
        <html>
          <head>
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <!-- The messenger renders as a position:fixed, full-viewport layer, so the host document
                 itself must never scroll. Without this the UA's default body margin leaves the page
                 marginally scrollable, which is room WebKit uses to displace the content when the
                 keyboard opens. -->
            <style>html,body{margin:0;padding:0;height:100%;overflow:hidden;}</style>
          </head>
          <body>
            <script>
                \(clearSessionScript)
                !function(){var e=window,i=document,t="customerly",n="queue",o="load",r="settings",u=e[t]=e[t]||[];if(u.t){return void u.i("[customerly] SDK already initialized. Snippet included twice.")}u.t=!0;u.loaded=!1;u.o=["event","attribute","update","show","hide","open","close"];u[n]=[];u.i=function(t){e.console&&!u.debug&&console.error&&console.error(t)};u.u=function(e){return function(){var t=Array.prototype.slice.call(arguments);return t.unshift(e),u[n].push(t),u}};u[o]=function(t){u[r]=t||{};if(u.loaded){return void u.i("[customerly] SDK already loaded. Use `customerly.update` to change settings.")}u.loaded=!0;var e=i.createElement("script");e.type="text/javascript",e.async=!0,e.src="\(launcherURL)",e.onerror=function(){u.onMessengerLoadFailed({message:"The messenger script could not be loaded"})};var n=i.getElementsByTagName("script")[0];n.parentNode.insertBefore(e,n)};u.o.forEach(function(t){u[t]=u.u(t)})}();

                // Register callbacks
                customerly.onMessengerInitialized = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onMessengerInitialized"}));
                };

                customerly.onMessengerLoadFailed = function(failure) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onMessengerLoadFailed",
                    data: failure
                }));
                };

                customerly.onChatClosed = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onChatClosed"}));
                };

                customerly.onChatOpened = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onChatOpened"}));
                };

                customerly.onHelpCenterArticleOpened = function(article) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onHelpCenterArticleOpened",
                    data: article
                }));
                };

                customerly.onLeadGenerated = function(email) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onLeadGenerated",
                    data: {email: email}
                }));
                };

                customerly.onMessageRead = function(conversationId, conversationMessageId) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onMessageRead",
                    data: {conversationId: conversationId, conversationMessageId: conversationMessageId}
                }));
                };

                customerly.onNewConversation = function(message, attachments) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onNewConversation",
                    data: {message: message, attachments: attachments}
                }));
                };

                customerly.onNewMessageReceived = function(message) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onNewMessageReceived",
                    data: message
                }));
                };

                customerly.onNewConversationReceived = function(conversationId) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onNewConversationReceived",
                    data: {conversationId: conversationId}
                }));
                };

                customerly.onProfilingQuestionAnswered = function(attribute, value) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onProfilingQuestionAnswered",
                    data: {attribute: attribute, value: value}
                }));
                };

                customerly.onProfilingQuestionAsked = function(attribute) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onProfilingQuestionAsked",
                    data: {attribute: attribute}
                }));
                };

                customerly.onRealtimeVideoAnswered = function(call) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({
                    type: "onRealtimeVideoAnswered",
                    data: call
                }));
                };

                customerly.onRealtimeVideoCanceled = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onRealtimeVideoCanceled"}));
                };

                customerly.onRealtimeVideoReceived = function(call) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onRealtimeVideoReceived", data: call}));
                };

                customerly.onRealtimeVideoRejected = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onRealtimeVideoRejected"}));
                };

                customerly.onSurveyAnswered = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onSurveyAnswered"}));
                };

                customerly.onSurveyPresented = function(survey) {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onSurveyPresented", data: survey}));
                };

                customerly.onSurveyRejected = function() {
                window.webkit.messageHandlers.customerlyNative.postMessage(JSON.stringify({type: "onSurveyRejected"}));
                };

                // Load Customerly Messenger
                customerly.load(\(settingsString));
            </script>
          </body>
        </html>
        """

        isMessengerReady = false
        isPageCommitted = false
        hasLoadFailed = false
        pageLoadDate = Date()
        messengerNavigation = webView?.loadHTMLString(html, baseURL: MessengerPage.url)
    }

    /// Ends the current session on the device and starts the page again with the current settings.
    private func resetSession() {
        isMessengerReady = false
        isPageCommitted = false
        messengerNavigation = nil
        clearsSessionOnLoad = true
        pendingCommands.removeAll()
        openIfPresented()
        removeDeliveredNotifications()

        sessionResetsInFlight += 1
        MessengerSession.clearCookies { [weak self] in
            guard let self = self else { return }
            self.sessionResetsInFlight -= 1
            self.loadMessengerHTML()
        }
    }

    /// Loads the page again if its last start failed, or is taking too long to be still alive.
    private func reloadIfStartFailed() {
        guard !isMessengerReady, hasLoadFailed || Date().timeIntervalSince(pageLoadDate) > maxStartDuration else { return }
        loadMessengerHTML()
    }

    private func openIfPresented() {
        guard controller != nil || isPresenting, !isClosing else { return }
        runCommand("customerly.open()", onlyWhilePresented: true)
    }

    private func messengerDidBecomeReady() {
        isMessengerReady = true
        hasLoadFailed = false
        // Delivered with the page: a reload must not record the events twice or restore old attribute values.
        settings?.events = nil
        settings?.attributes = nil
        let commands = pendingCommands
        pendingCommands.removeAll()
        commands.forEach { evaluateJavascript($0.script) }
    }

    private func warnIfUnverified(_ settings: CustomerlySettings) {
        guard ContactIdentity(settings).isUnverified(emailHash: settings.email_hash) else { return }
        Customerly.log("Warning - User set without email_hash. Create it on your server: see \"Identity verification\" in the README.")
    }

    /// Runs a messenger command, or keeps it until the messenger can receive it.
    /// - Parameter onlyWhilePresented: Drops the waiting command if the user closes the messenger first.
    private func runCommand(_ script: String, onlyWhilePresented: Bool = false, attribute: String? = nil) {
        guard webView != nil else {
            Customerly.log("Error - WebView not loaded")
            return
        }
        guard isMessengerReady else {
            let command = PendingCommand(script: script, onlyWhilePresented: onlyWhilePresented, attribute: attribute)
            pendingCommands = (pendingCommands + [command]).suffix(Self.maxPendingCommands)
            return
        }
        evaluateJavascript(script)
    }

    private func evaluateJavascript(_ script: String, resultCallback: ((Any?, Error?) -> Void)? = nil) {
        guard let webView = webView, isPageCommitted else {
            Customerly.log("Error - WebView not loaded")
            resultCallback?(nil, nil)
            return
        }

        webView.evaluateJavaScript(script) { result, error in
            resultCallback?(result, error)
        }
    }

    /// Presents the messenger by showing the preloaded WebView
    /// - Parameters:
    ///   - withoutNavigation: Whether to navigate to messenger home page
    public func show(withoutNavigation: Bool = false) {
        guard let wv = webView else {
            Customerly.log("Error - WebView not loaded")
            assertionFailure("Messenger not loaded. Call load() first.")
            return
        }

        guard let parent = parentViewController else {
            Customerly.log("Error - No parent view controller set")
            assertionFailure("No parent view controller set. Call load() or setParent() first.")
            return
        }

        if isClosing {
            pendingCommands.removeAll { $0.onlyWhilePresented }
            showAfterClosing = { [weak self] in self?.show(withoutNavigation: withoutNavigation) }
            return
        }

        if self.controller != nil || self.isPresenting {
            Customerly.log("Messenger is already presented or being presented.")
            return
        }

        self.isPresenting = true

        let containerVC = UIViewController()
        containerVC.view.backgroundColor = .systemBackground

        let containerView = MessengerContainerView()
        containerView.backgroundColor = .systemBackground
        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.onSafeAreaInsetsChange = { [weak self] in
            self?.reapplyKeyboardInset()
        }
        containerVC.view.addSubview(containerView)

        NSLayoutConstraint.activate([
            containerView.topAnchor.constraint(equalTo: containerVC.view.topAnchor),
            containerView.leadingAnchor.constraint(equalTo: containerVC.view.leadingAnchor),
            containerView.trailingAnchor.constraint(equalTo: containerVC.view.trailingAnchor),
            containerView.bottomAnchor.constraint(equalTo: containerVC.view.bottomAnchor)
        ])

        wv.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(wv)

        if #available(iOS 11.0, *) {
            let bottomConstraint = wv.bottomAnchor.constraint(equalTo: containerView.safeAreaLayoutGuide.bottomAnchor)
            NSLayoutConstraint.activate([
                wv.topAnchor.constraint(equalTo: containerView.safeAreaLayoutGuide.topAnchor),
                wv.leadingAnchor.constraint(equalTo: containerView.safeAreaLayoutGuide.leadingAnchor),
                wv.trailingAnchor.constraint(equalTo: containerView.safeAreaLayoutGuide.trailingAnchor),
                bottomConstraint
            ])
            self.webViewBottomConstraint = bottomConstraint
        } else {
            let bottomConstraint = wv.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
            NSLayoutConstraint.activate([
                wv.topAnchor.constraint(equalTo: containerView.topAnchor),
                wv.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
                wv.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
                bottomConstraint
            ])
            self.webViewBottomConstraint = bottomConstraint
        }

        wv.isHidden = false
        self.webViewContainer = containerView

        // Register for keyboard notifications
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)

        reloadIfStartFailed()
        runCommand("customerly.open()", onlyWhilePresented: true)
        // A page that is still starting opens on the home, or on a survey that the navigation would replace.
        if !withoutNavigation, isMessengerReady {
            runCommand("_customerly_sdk.navigate('/', true)", onlyWhilePresented: true)
        }

        containerVC.presentationController?.delegate = self

        parent.present(containerVC, animated: true) {
            self.controller = containerVC
            self.isPresenting = false
            if self.isClosing {
                self.dismissController()
            }
        }
    }

    private func afterHide(withBack: Bool = false) {
        if withBack, isMessengerReady {
            self.back()
        }

        let showAgain = showAfterClosing
        showAfterClosing = nil
        if showAgain == nil {
            self.pendingCommands.removeAll { $0.onlyWhilePresented }
        }
        self.isClosing = false
        self.controller = nil
        self.webView?.isHidden = true
        self.isPresenting = false
        self.webViewContainer = nil
        // The constraint dies with the dismissed container; clear it so a stale keyboard inset
        // can't be carried into the next presentation.
        self.webViewBottomConstraint = nil
        self.lastKeyboardFrameInScreen = nil

        // Remove keyboard observers
        NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillHideNotification, object: nil)

        if parentViewController != nil {
            showAgain?()
        }
    }

    /// Hides the messenger
    public func hide() {
        showAfterClosing = nil
        guard controller != nil || isPresenting, !isClosing else { return }
        isClosing = true
        dismissController()
    }

    private func dismissController() {
        controller?.dismiss(animated: true) {
            self.afterHide()
        }
    }

    /// Logs out the current user
    ///
    /// Removes the user's session and message notifications from the device, also when the messenger is not
    /// loaded yet, and closes the messenger if it is open.
    public func logout() {
        showAfterClosing = nil
        settings = settings?.withoutContact()
        identity = .anonymous
        loadedIdentity = .anonymous

        let closesMessenger = (controller != nil || isPresenting) && !isClosing
        if closesMessenger {
            hide()
        }
        resetSession()
        if closesMessenger {
            callbacks.onChatClosed?()
        }
    }

    /// Tracks an event with the given name
    /// - Parameter name: The name of the event to track
    public func event(name: String) {
        runCommand("customerly.event(\(JSValue.literal(name)))")
    }

    /// Sets a user attribute
    /// - Parameters:
    ///   - name: The name of the attribute
    ///   - value: The value of the attribute
    public func attribute(name: String, value: Any) {
        runCommand("customerly.attribute(\(JSValue.literal(name)), \(JSValue.literal(value)))", attribute: name)
    }

    /// Updates the SDK settings
    ///
    /// The omitted settings keep their value, the user included: only `logout()` signs a user out. A different
    /// `user_id`, or a different `email` without a `user_id`, is another user and starts a new session.
    /// - Parameter settings: The new settings to apply
    public func update(settings: CustomerlySettings) {
        let newIdentity = ContactIdentity(settings)

        guard identity.continues(as: newIdentity) else {
            let newSettings = self.settings?.withoutContact().merging(settings) ?? settings
            warnIfUnverified(newSettings)
            self.settings = newSettings
            identity = newIdentity
            resetSession()
            return
        }

        let previousSettings = self.settings?.dictionary ?? [:]
        var newSettings = self.settings?.merging(settings) ?? settings
        warnIfUnverified(newSettings)
        identity = identity.merging(newIdentity)

        guard isMessengerReady else {
            self.settings = newSettings
            pendingCommands.removeAll { $0.attribute.map { settings.attributes?[$0] != nil } ?? false }
            if !NSDictionary(dictionary: previousSettings).isEqual(to: newSettings.dictionary) {
                loadMessengerHTML()
            } else {
                reloadIfStartFailed()
            }
            return
        }
        newSettings.events = nil
        newSettings.attributes = nil
        self.settings = newSettings
        evaluateJavascript("customerly.update(\(JSValue.literal(settings.dictionary)))")
    }

    /// Shows the messenger with a new message
    /// - Parameter message: The new message to prepopulate in the messenger
    public func showNewMessage(message: String) {
        show()
        runCommand("customerly.showNewMessage(\(JSValue.literal(message)))", onlyWhilePresented: true)
    }

    /// Sends a new message
    /// - Parameter message: The new message to send
    public func sendNewMessage(message: String) {
        show()
        runCommand("customerly.sendNewMessage(\(JSValue.literal(message)))")
    }

    /// Shows a specific article
    /// - Parameters:
    ///   - collectionSlug: The collection slug
    ///   - articleSlug: The article slug
    public func showArticle(collectionSlug: String, articleSlug: String) {
        show()
        runCommand(
            "customerly.showArticle(\(JSValue.literal(collectionSlug)), \(JSValue.literal(articleSlug)))",
            onlyWhilePresented: true
        )
    }

    /// Registers a new lead
    /// - Parameters:
    ///   - email: The email of the lead
    ///   - attributes: Optional attributes for the lead
    public func registerLead(email: String, attributes: [String: String]? = nil) {
        let attributesJson = attributes.map { JSValue.literal($0) } ?? "null"
        reloadIfStartFailed()
        runCommand("customerly.registerLead(\(JSValue.literal(email)), \(attributesJson))")
    }

    /// Navigates back in the messenger
    public func back() {
        runCommand("_customerly_sdk.back()")
    }

    /// Navigates to a specific conversation
    /// - Parameter conversationId: The ID of the conversation to navigate to
    public func navigateToConversation(conversationId: Int) {
        // The messenger's `_customerly_sdk.navigateToConversation` expects a string argument.
        runCommand("_customerly_sdk.navigateToConversation(\(JSValue.literal(String(conversationId))))")
    }

    /// Gets the count of unread messages
    /// - Parameter completion: Callback with the count of unread messages
    public func getUnreadMessagesCount(completion: @escaping (Int) -> Void) {
        evaluateJavascript("customerly.unreadMessagesCount") { result, _ in
            completion((result as? NSNumber)?.intValue ?? 0)
        }
    }

    /// Gets the count of unread conversations
    /// - Parameter completion: Callback with the count of unread conversations
    public func getUnreadConversationsCount(completion: @escaping (Int) -> Void) {
        evaluateJavascript("customerly.unreadConversationsCount") { result, _ in
            if let count = (result as? NSNumber)?.intValue {
                completion(count)
            } else {
                completion(0)
            }
        }
    }

    /// Sets a callback for when the chat is closed
    /// - Parameter callback: The callback to handle the event
    public func setOnChatClosed(_ callback: @escaping () -> Void) {
        callbacks.onChatClosed = callback
    }

    /// Sets a callback for when the chat is opened
    /// - Parameter callback: The callback to handle the event
    public func setOnChatOpened(_ callback: @escaping () -> Void) {
        callbacks.onChatOpened = callback
    }

    /// Sets a callback for when a help center article is opened
    /// - Parameter callback: The callback to handle the event
    public func setOnHelpCenterArticleOpened(_ callback: @escaping (HelpCenterArticle) -> Void) {
        callbacks.onHelpCenterArticleOpened = callback
    }

    /// Sets a callback for when a lead is generated
    /// - Parameter callback: The callback to handle the event
    public func setOnLeadGenerated(_ callback: @escaping (String?) -> Void) {
        callbacks.onLeadGenerated = callback
    }

    /// Sets a callback for when a message is read
    /// - Parameter callback: The callback to handle the event
    public func setOnMessageRead(_ callback: @escaping (Int, Int) -> Void) {
        callbacks.onMessageRead = callback
    }

    /// Sets a callback for when the messenger is initialized
    /// - Parameter callback: The callback to handle the event
    public func setOnMessengerInitialized(_ callback: @escaping () -> Void) {
        callbacks.onMessengerInitialized = callback
    }

    /// Sets a callback for when the messenger fails to load (e.g. identity verification rejects the user)
    /// - Parameter callback: The callback to handle the event
    public func setOnMessengerLoadFailed(_ callback: @escaping (MessengerLoadFailure) -> Void) {
        callbacks.onMessengerLoadFailed = callback
    }

    /// Sets a callback for when a new conversation is created
    /// - Parameter callback: The callback to handle the event
    public func setOnNewConversation(_ callback: @escaping (String, [AttachmentPayload]) -> Void) {
        callbacks.onNewConversation = callback
    }

    /// Sets a callback for when a new message is received
    /// - Parameter callback: The callback to handle the event
    public func setOnNewMessageReceived(_ callback: @escaping (UnreadMessage) -> Void) {
        callbacks.onNewMessageReceived = callback
    }

    /// Sets a callback for when a new conversation is received
    /// - Parameter callback: The callback to handle the event
    public func setOnNewConversationReceived(_ callback: @escaping (Int) -> Void) {
        callbacks.onNewConversationReceived = callback
    }

    /// Sets a callback for when a profiling question is answered
    /// - Parameter callback: The callback to handle the event
    public func setOnProfilingQuestionAnswered(_ callback: @escaping (String, String) -> Void) {
        callbacks.onProfilingQuestionAnswered = callback
    }

    /// Sets a callback for when a profiling question is asked
    /// - Parameter callback: The callback to handle the event
    public func setOnProfilingQuestionAsked(_ callback: @escaping (String) -> Void) {
        callbacks.onProfilingQuestionAsked = callback
    }

    /// Sets a callback for when a realtime video call is answered
    /// - Parameter callback: The callback to handle the event
    public func setOnRealtimeVideoAnswered(_ callback: @escaping (RealtimeCall) -> Void) {
        callbacks.onRealtimeVideoAnswered = callback
    }

    /// Sets a callback for when a realtime video call is canceled
    /// - Parameter callback: The callback to handle the event
    public func setOnRealtimeVideoCanceled(_ callback: @escaping () -> Void) {
        callbacks.onRealtimeVideoCanceled = callback
    }

    /// Sets a callback for when a realtime video call is received
    /// - Parameter callback: The callback to handle the event
    public func setOnRealtimeVideoReceived(_ callback: @escaping (RealtimeCall) -> Void) {
        callbacks.onRealtimeVideoReceived = callback
    }

    /// Sets a callback for when a realtime video call is rejected
    /// - Parameter callback: The callback to handle the event
    public func setOnRealtimeVideoRejected(_ callback: @escaping () -> Void) {
        callbacks.onRealtimeVideoRejected = callback
    }

    /// Sets a callback for when a survey is answered
    /// - Parameter callback: The callback to handle the event
    public func setOnSurveyAnswered(_ callback: @escaping () -> Void) {
        callbacks.onSurveyAnswered = callback
    }

    /// Sets a callback for when a survey is presented
    /// - Parameter callback: The callback to handle the event
    public func setOnSurveyPresented(_ callback: @escaping (Survey) -> Void) {
        callbacks.onSurveyPresented = callback
    }

    /// Sets a callback for when a survey is rejected
    /// - Parameter callback: The callback to handle the event
    public func setOnSurveyRejected(_ callback: @escaping () -> Void) {
        callbacks.onSurveyRejected = callback
    }

    /// Removes the callback for when the chat is closed
    public func removeOnChatClosed() {
        callbacks.onChatClosed = nil
    }

    /// Removes the callback for when the chat is opened
    public func removeOnChatOpened() {
        callbacks.onChatOpened = nil
    }

    /// Removes the callback for when a help center article is opened
    public func removeOnHelpCenterArticleOpened() {
        callbacks.onHelpCenterArticleOpened = nil
    }

    /// Removes the callback for when a lead is generated
    public func removeOnLeadGenerated() {
        callbacks.onLeadGenerated = nil
    }

    /// Removes the callback for when a message is read
    public func removeOnMessageRead() {
        callbacks.onMessageRead = nil
    }

    /// Removes the callback for when the messenger is initialized
    public func removeOnMessengerInitialized() {
        callbacks.onMessengerInitialized = nil
    }

    /// Removes the callback for when the messenger fails to load
    public func removeOnMessengerLoadFailed() {
        callbacks.onMessengerLoadFailed = nil
    }

    /// Removes the callback for when a new conversation is created
    public func removeOnNewConversation() {
        callbacks.onNewConversation = nil
    }

    /// Removes the callback for when a new message is received
    public func removeOnNewMessageReceived() {
        callbacks.onNewMessageReceived = nil
    }

    /// Removes the callback for when a new conversation is received
    public func removeOnNewConversationReceived() {
        callbacks.onNewConversationReceived = nil
    }

    /// Removes the callback for when a profiling question is answered
    public func removeOnProfilingQuestionAnswered() {
        callbacks.onProfilingQuestionAnswered = nil
    }

    /// Removes the callback for when a profiling question is asked
    public func removeOnProfilingQuestionAsked() {
        callbacks.onProfilingQuestionAsked = nil
    }

    /// Removes the callback for when a realtime video call is answered
    public func removeOnRealtimeVideoAnswered() {
        callbacks.onRealtimeVideoAnswered = nil
    }

    /// Removes the callback for when a realtime video call is canceled
    public func removeOnRealtimeVideoCanceled() {
        callbacks.onRealtimeVideoCanceled = nil
    }

    /// Removes the callback for when a realtime video call is received
    public func removeOnRealtimeVideoReceived() {
        callbacks.onRealtimeVideoReceived = nil
    }

    /// Removes the callback for when a realtime video call is rejected
    public func removeOnRealtimeVideoRejected() {
        callbacks.onRealtimeVideoRejected = nil
    }

    /// Removes the callback for when a survey is answered
    public func removeOnSurveyAnswered() {
        callbacks.onSurveyAnswered = nil
    }

    /// Removes the callback for when a survey is presented
    public func removeOnSurveyPresented() {
        callbacks.onSurveyPresented = nil
    }

    /// Removes the callback for when a survey is rejected
    public func removeOnSurveyRejected() {
        callbacks.onSurveyRejected = nil
    }

    /// Removes all registered callbacks
    public func removeAllCallbacks() {
        callbacks = CustomerlyCallbacks()
    }

    private func abstractify(_ html: String?) -> String {
        guard let html = html, !html.isEmpty else {
            return "📎 Attachment"
        }

        // Decode HTML entities and strip tags
        let decoded: String
        if let data = html.data(using: .utf8),
           let attributed = try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.html,
                          .characterEncoding: String.Encoding.utf8.rawValue],
                documentAttributes: nil) {
            decoded = attributed.string
        } else {
            decoded = html
        }

        let trimmed = decoded.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            return "🖼 Image"
        }

        if trimmed.count > 100 {
            let index = trimmed.index(trimmed.startIndex, offsetBy: 100)
            return "\(trimmed[..<index])..."
        } else {
            return trimmed
        }
    }

    /// Keeps the WebView's own scroll view parked at the origin.
    ///
    /// When a text field is focused, WebKit scrolls the WebView's scroll view to lift the caret
    /// clear of the keyboard. The SDK already resizes the WebView for the keyboard, so that second
    /// compensation stacks on the first and pushes the messenger — a `position: fixed` full-viewport
    /// layout — off the top of the screen. `isScrollEnabled = false` only blocks user panning;
    /// WebKit still sets `contentOffset` programmatically, and with scrolling disabled the user has
    /// no way to bring the content back. Resetting the offset cancels only WebKit's displacement:
    /// the messenger's own message list scrolls inside the DOM, not here.
    private func pinScrollOffset(of scrollView: UIScrollView) {
        // The write below re-enters this observer; the flag keeps that to a single hop rather than
        // relying on WebKit not answering our reset with another scroll.
        var isResetting = false
        scrollOffsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { scrollView, _ in
            // The resting offset is the negated adjusted inset, not the origin: forcing `.zero`
            // would shift the content up by whatever inset WebKit applied and then fight it.
            let resting = CGPoint(x: -scrollView.adjustedContentInset.left,
                                  y: -scrollView.adjustedContentInset.top)
            guard !isResetting, scrollView.contentOffset != resting else { return }
            isResetting = true
            scrollView.contentOffset = resting
            isResetting = false
        }
    }

    /// Resizes the WebView so the keyboard never covers the messenger's composer.
    ///
    /// Handles show, hide and every frame change in between (emoji keyboard, hardware keyboard,
    /// predictive bar appearing) from a single notification.
    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let keyboardFrame = userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }

        lastKeyboardFrameInScreen = keyboardFrame
        applyKeyboardInset(screenFrame: keyboardFrame, userInfo: userInfo)
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        lastKeyboardFrameInScreen = nil
        setWebViewBottomInset(0, userInfo: notification.userInfo ?? [:])
    }

    /// Recomputes the keyboard inset against the container's current geometry.
    ///
    /// The overlap is measured against the safe-area bottom edge, which the notification handler
    /// samples *before* UIKit lays out for the keyboard. If the container's safe-area insets then
    /// change — because the keyboard docking altered them, or on rotation — the applied inset would
    /// be stale by exactly that difference, so it is recomputed from the last known keyboard frame.
    private func reapplyKeyboardInset() {
        guard let keyboardFrame = lastKeyboardFrameInScreen else { return }
        applyKeyboardInset(screenFrame: keyboardFrame, userInfo: [:])
    }

    private func applyKeyboardInset(screenFrame: CGRect, userInfo: [AnyHashable: Any]) {
        guard let container = webViewContainer, let window = container.window else { return }

        // The notification reports the keyboard in screen coordinates. Convert it into the
        // container's space so a partially-covering or off-screen keyboard measures correctly.
        let frameInWindow = window.convert(screenFrame, from: nil)
        let frameInContainer = container.convert(frameInWindow, from: window)

        let inset = KeyboardLayout.bottomInset(keyboardFrame: frameInContainer,
                                               containerBounds: container.bounds,
                                               safeAreaBottomInset: container.safeAreaInsets.bottom)
        setWebViewBottomInset(inset, userInfo: userInfo)
    }

    private func setWebViewBottomInset(_ inset: CGFloat, userInfo: [AnyHashable: Any]) {
        guard let constraint = webViewBottomConstraint, constraint.constant != -inset else { return }
        constraint.constant = -inset

        // Lay out via the container rather than `controller`, which is only assigned once the
        // presentation animation finishes — the keyboard can arrive before that.
        guard let container = webViewContainer else { return }

        // No animation metadata: schedule the pass instead of forcing one, since this path is also
        // reached from `safeAreaInsetsDidChange`, i.e. from inside a layout pass already underway.
        guard let duration = userInfo[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double,
              let curve = userInfo[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt else {
            container.setNeedsLayout()
            return
        }

        UIView.animate(withDuration: duration, delay: 0, options: UIView.AnimationOptions(rawValue: curve << 16), animations: {
            container.layoutIfNeeded()
        }, completion: nil)
    }
}

/// The view the messenger WebView is laid out in.
///
/// A plain `UIView` apart from reporting its own safe-area changes. The keyboard inset is measured
/// against this view's safe-area bottom edge, so it has to be recomputed whenever that edge moves —
/// and the hook belongs here rather than on the view controller, whose
/// `viewSafeAreaInsetsDidChange` can run before the value has propagated down to this subview.
private final class MessengerContainerView: UIView {
    var onSafeAreaInsetsChange: (() -> Void)?

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        onSafeAreaInsetsChange?()
    }
}

extension Customerly: WKScriptMessageHandler {
    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "customerlyNative",
              isPageCommitted,
              MessengerPage.isSender(of: message),
              let messageBody = message.body as? String else { return }

        do {
            guard let data = messageBody.data(using: .utf8),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String else {
                Customerly.log("Error - Invalid message format")
                return
            }

            let messageData = json["data"] as? [String: Any]

            switch type {
            case "onChatClosed":
                hide()
                callbacks.onChatClosed?()

            case "onChatOpened":
                callbacks.onChatOpened?()

            case "onHelpCenterArticleOpened":
                guard let data = messageData,
                      let article = try? HelpCenterArticle(from: data) else { return }
                callbacks.onHelpCenterArticleOpened?(article)

            case "onLeadGenerated":
                let email = messageData?["email"] as? String
                callbacks.onLeadGenerated?(email)

            case "onMessageRead":
                guard let data = messageData,
                      let conversationId = data["conversationId"] as? Int,
                      let conversationMessageId = data["conversationMessageId"] as? Int else { return }
                callbacks.onMessageRead?(conversationId, conversationMessageId)

            case "onMessengerInitialized":
                messengerDidBecomeReady()
                if !hasNotifiedInitialized {
                    hasNotifiedInitialized = true
                    callbacks.onMessengerInitialized?()
                }

            case "onMessengerLoadFailed":
                hasLoadFailed = !isMessengerReady
                callbacks.onMessengerLoadFailed?(MessengerLoadFailure(from: messageData ?? [:]))

            case "onNewConversation":
                guard let data = messageData,
                      let message = data["message"] as? String else { return }

                let attachments = (data["attachments"] as? [[String: Any]])?.compactMap { dict -> AttachmentPayload? in
                    guard let name = dict["name"] as? String,
                          let size = dict["size"] as? Int,
                          let base64 = dict["base64"] as? String else {
                        return nil
                    }
                    return AttachmentPayload(name: name, size: size, base64: base64)
                } ?? []

                callbacks.onNewConversation?(message, attachments)

            case "onNewMessageReceived":
                guard let data = messageData,
                      let conversationId = data["conversationId"] as? Int else {
                    return
                }

                // Create UnreadMessage object
                let unreadMessage = UnreadMessage(
                    accountId: data["accountId"] as? Int64,
                    accountName: data["accountName"] as? String,
                    message: data["message"] as? String,
                    timestamp: UnreadMessage.timestamp(from: data["timestamp"]),
                    userId: data["userId"] as? Int64,
                    conversationId: Int64(conversationId)
                )

                // Only surface a local notification when the messenger isn't already on screen —
                // otherwise the user would get a redundant banner for a chat they're actively viewing.
                if controller == nil {
                    let content = UNMutableNotificationContent()
                    let abstractedMessage = abstractify(unreadMessage.message ?? "")

                    // Set title and message based on accountName availability
                    if let accountName = unreadMessage.accountName, !accountName.isEmpty {
                        content.title = accountName
                        content.body = abstractedMessage
                    } else {
                        content.title = abstractedMessage
                    }

                    content.sound = .default
                    content.userInfo = [
                        "conversationId": conversationId,
                        "accountId": unreadMessage.accountId ?? 0,
                        "accountName": unreadMessage.accountName ?? "",
                        "userId": unreadMessage.userId ?? 0,
                        "timestamp": unreadMessage.timestamp,
                        "message": unreadMessage.message ?? ""
                    ]
                    let request = UNNotificationRequest(
                        identifier: "\(MessengerSession.notificationPrefix)\(conversationId)_\(unreadMessage.timestamp)",
                        content: content,
                        trigger: nil // deliver immediately
                    )
                    UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
                }

                callbacks.onNewMessageReceived?(unreadMessage)

            case "onNewConversationReceived":
                guard let data = messageData,
                      let conversationId = data["conversationId"] as? Int else { return }
                callbacks.onNewConversationReceived?(conversationId)

            case "onProfilingQuestionAnswered":
                guard let data = messageData,
                      let attribute = data["attribute"] as? String,
                      let value = data["value"] as? String else { return }
                callbacks.onProfilingQuestionAnswered?(attribute, value)

            case "onProfilingQuestionAsked":
                guard let data = messageData,
                      let attribute = data["attribute"] as? String else { return }
                callbacks.onProfilingQuestionAsked?(attribute)

            case "onRealtimeVideoAnswered":
                guard let data = messageData,
                      let call = try? RealtimeCall(from: data) else { return }
                callbacks.onRealtimeVideoAnswered?(call)

            case "onRealtimeVideoCanceled":
                callbacks.onRealtimeVideoCanceled?()

            case "onRealtimeVideoReceived":
                guard let data = messageData,
                      let call = try? RealtimeCall(from: data) else { return }
                show()
                callbacks.onRealtimeVideoReceived?(call)

            case "onRealtimeVideoRejected":
                callbacks.onRealtimeVideoRejected?()

            case "onSurveyAnswered":
                callbacks.onSurveyAnswered?()

            case "onSurveyPresented":
                guard let data = messageData,
                      let survey = try? Survey(from: data) else { return }
                show(withoutNavigation: true)
                callbacks.onSurveyPresented?(survey)

            case "onSurveyRejected":
                callbacks.onSurveyRejected?()

            default:
                Customerly.log("Unhandled message type: \(type)")
            }
        } catch {
            Customerly.log("Error processing message: \(messageBody) - \(error)")
        }
    }
}

extension Customerly: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === messengerNavigation else { return }
        isPageCommitted = true
        clearsSessionOnLoad = false
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // A page that dies before it is ready is reloaded only on the next use, so that a crash can't loop.
        guard isMessengerReady else {
            hasLoadFailed = true
            return
        }
        loadMessengerHTML()
        openIfPresented()
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Customerly.log("WebView finished loading")
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Customerly.log("WebView error: \(error)")
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Customerly.log("WebView provisional navigation failed: \(error)")
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let targetFrame = navigationAction.targetFrame, !targetFrame.isMainFrame {
            decisionHandler(.allow)
            return
        }

        let url = navigationAction.request.url

        // Once the SDK's own page is in place, any other main-frame navigation comes from the content.
        if !isPageCommitted, url == MessengerPage.url {
            decisionHandler(.allow)
            return
        }

        if let url = url, navigationAction.navigationType == .linkActivated, MessengerPage.canOpenExternally(url) {
            openURL(url)
        } else {
            logBlockedNavigation(to: url)
        }
        decisionHandler(.cancel)
    }

    /// Logs only the scheme and the host: the rest of a URL can carry personal data or tokens.
    private func logBlockedNavigation(to url: URL?) {
        Customerly.log("Blocked navigation to \(url?.scheme ?? "unknown"):\(url?.host ?? "")")
    }
}

extension Customerly: WKUIDelegate {
    /// Handles `window.open`, which the messenger uses for video calls, articles and calendars.
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, MessengerPage.canOpenExternally(url) {
            openURL(url)
        } else {
            logBlockedNavigation(to: navigationAction.request.url)
        }
        return nil
    }
}

extension Customerly: UIAdaptivePresentationControllerDelegate {
    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        self.afterHide(withBack: true)
    }
}
