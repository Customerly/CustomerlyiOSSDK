import WebKit
import XCTest
@testable import CustomerlySDK

/// Runs the SDK against a stand-in for launcher.js that stores a session cookie and records the commands it gets.
@MainActor
final class MessengerSessionTests: XCTestCase {
    private var sdk: Customerly!
    private var initializedCount = 0
    private var notificationCleanups = 0

    private let userA = CustomerlySettings(app_id: "app", user_id: "A", email: "a@example.com", email_hash: "hash-a",
                                           accentColor: "#123456", company: Company(company_id: "1", name: "Acme"))
    private let userB = CustomerlySettings(app_id: "app", user_id: "B")
    private let anonymous = CustomerlySettings(app_id: "app")

    override func setUp() async throws {
        try await super.setUp()
        try await WebViewTesting.warmUp()
        await clearCookies()
        makeSDK()
    }

    override func tearDown() async throws {
        sdk.webView?.configuration.userContentController.removeScriptMessageHandler(forName: "customerlyNative")
        sdk = nil
        await clearCookies()
        try await super.tearDown()
    }

    // MARK: - logout

    func testLogoutEndsTheSessionAndKeepsTheAppearance() async throws {
        sdk.load(settings: userA)
        try await waitForSession(of: "A")

        sdk.logout()
        try await waitForSession(of: "anonymous")

        let settings = try await pageSettings()
        XCTAssertNil(settings["user_id"])
        XCTAssertNil(settings["email"])
        XCTAssertNil(settings["email_hash"])
        XCTAssertNil(settings["company"])
        XCTAssertEqual(settings["accentColor"] as? String, "#123456")
        try await assertStartedWithoutSession()
        XCTAssertEqual(notificationCleanups, 1)
        XCTAssertEqual(initializedCount, 1, "onMessengerInitialized must not fire again after a logout")
    }

    func testLogoutBeforeTheMessengerIsReady() async throws {
        makeSDK(readyDelay: 700)
        sdk.load(settings: userA)
        sdk.logout()
        try await waitForSession(of: "anonymous")
        try await assertStartedWithoutSession()
    }

    func testLogoutBeforeLoadEndsTheStoredSession() async throws {
        sdk.load(settings: userA)
        try await waitForSession(of: "A")

        makeSDK()
        sdk.logout()
        sdk.load(settings: anonymous)
        try await waitForSession(of: "anonymous")
        try await assertStartedWithoutSession()
    }

    func testSessionSurvivesARestartWithoutLogout() async throws {
        sdk.load(settings: userA)
        try await waitForSession(of: "A")

        makeSDK()
        sdk.load(settings: anonymous)
        try await waitUntil { self.initializedCount == 1 }
        let initialCookie = try await evaluate("window.initialCookie") as? String
        XCTAssertEqual(initialCookie?.contains("customerly_jwt=A"), true)
    }

    func testLogoutFromOnChatClosedClosesOnce() async throws {
        let parent = PresentingViewController()
        var closedCount = 0
        sdk.load(settings: userA, parent: parent)
        try await waitForSession(of: "A")
        sdk.setOnChatClosed { [unowned self] in
            closedCount += 1
            sdk.logout()
        }

        sdk.show()
        parent.finishPresentation()
        sdk.logout()

        XCTAssertEqual(closedCount, 1)
        try await waitForSession(of: "anonymous")
    }

    func testLogoutWhileTheMessengerIsBeingPresented() async throws {
        let parent = PresentingViewController()
        var closedCount = 0
        sdk.load(settings: userA, parent: parent)
        try await waitForSession(of: "A")
        sdk.setOnChatClosed { closedCount += 1 }

        sdk.show()
        sdk.logout()
        XCTAssertEqual(closedCount, 1)

        parent.finishPresentation()
        try await waitForSession(of: "anonymous")
        let commands = try await self.commands()
        XCTAssertEqual(commands, [])
    }

    func testOnlyLogoutSignsTheUserOut() async throws {
        sdk.load(settings: userA)
        try await waitForSession(of: "A")
        _ = try await evaluate("window.marker = 1")

        sdk.update(settings: CustomerlySettings(app_id: "app", accentColor: "#000000"))
        sdk.load(settings: anonymous)

        let marker = try await evaluate("window.marker") as? Int
        XCTAssertEqual(marker, 1)
        XCTAssertEqual(notificationCleanups, 0)

        sdk.webViewWebContentProcessDidTerminate(try XCTUnwrap(sdk.webView))
        try await waitForSession(of: "A")
        let settings = try await pageSettings()
        XCTAssertEqual(settings["email_hash"] as? String, "hash-a")
        XCTAssertEqual(settings["accentColor"] as? String, "#000000")
    }

    func testALateCommitOfThePreviousPageKeepsTheCookieCleanup() async throws {
        sdk.load(settings: userA)
        let previous = try XCTUnwrap(sdk.messengerNavigation)
        sdk.logout()
        sdk.webView(try XCTUnwrap(sdk.webView), didCommit: previous)
        try await waitForSession(of: "anonymous")
        let scripts = try await evaluate("Array.from(document.scripts).map(s => s.text).join('')") as? String
        XCTAssertEqual(scripts?.contains("document.cookie.split"), true)
    }

    // MARK: - Presentation

    func testShowWhileTheMessengerIsClosingPresentsItAgain() async throws {
        let parent = PresentingViewController()
        sdk.load(settings: userA, parent: parent)
        try await waitForSession(of: "A")

        sdk.show()
        sdk.hide()
        sdk.show()
        XCTAssertEqual(parent.presentationCount, 1)
        parent.finishPresentation()
        XCTAssertEqual(parent.presentationCount, 2)

        sdk.hide()
        sdk.show()
        sdk.hide()
        parent.finishPresentation()
        XCTAssertEqual(parent.presentationCount, 2, "the last hide() wins")
    }

    func testSwitchingUserWhilePresentedOpensTheNewPage() async throws {
        let parent = PresentingViewController()
        sdk.load(settings: userA, parent: parent)
        try await waitForSession(of: "A")
        sdk.show()
        parent.finishPresentation()

        sdk.update(settings: userB)
        try await waitForSession(of: "B")
        try await waitUntilCommands(["open"])
    }

    // MARK: - Failed start

    func testShowReloadsAMessengerWhoseLauncherDidNotLoad() async throws {
        let launcherURL = sdk.launcherURL
        var failures: [MessengerLoadFailure] = []
        let parent = PresentingViewController()
        sdk.setOnMessengerLoadFailed { failures.append($0) }
        sdk.launcherURL = "http://127.0.0.1:1/launcher.js"
        sdk.load(settings: userA, parent: parent)
        sdk.event(name: "early")
        try await waitUntil { !failures.isEmpty }
        XCTAssertNil(failures[0].status)

        sdk.launcherURL = launcherURL
        sdk.show()
        try await waitForSession(of: "A")
        try await waitUntilCommands(["event", "open"])
        XCTAssertEqual(failures.count, 1)
    }

    func testAPageThatNeverStartsIsReloadedOnTheNextUse() async throws {
        let launcherURL = sdk.launcherURL
        sdk.launcherURL = "data:text/javascript,"
        sdk.load(settings: userA)
        try await waitUntil { self.sdk.webView?.isLoading == false }

        sdk.launcherURL = launcherURL
        sdk.maxStartDuration = 0
        sdk.load(settings: userA)
        try await waitForSession(of: "A")
    }

    func testAPageThatDiesBeforeItIsReadyIsReloadedOnTheNextUse() async throws {
        makeSDK(readyDelay: 500)
        sdk.load(settings: userA)
        let firstPage = sdk.messengerNavigation
        sdk.webViewWebContentProcessDidTerminate(try XCTUnwrap(sdk.webView))
        XCTAssertTrue(sdk.messengerNavigation === firstPage)
        sdk.load(settings: userA)
        XCTAssertFalse(sdk.messengerNavigation === firstPage)
        try await waitForSession(of: "A")
    }

    // MARK: - Messenger process

    func testAReloadDoesNotSendEventsAndAttributesAgain() async throws {
        sdk.load(settings: CustomerlySettings(app_id: "app", user_id: "A", attributes: ["plan": "free"], events: [Event(name: "signup")]))
        try await waitForSession(of: "A")
        let first = try await pageSettings()
        XCTAssertNotNil(first["events"])
        sdk.update(settings: CustomerlySettings(app_id: "app", attributes: ["plan": "pro"], events: [Event(name: "upgrade")]))
        _ = try await evaluate("window.ready = false")

        sdk.webViewWebContentProcessDidTerminate(try XCTUnwrap(sdk.webView))
        try await waitForSession(of: "A")
        let settings = try await pageSettings()
        XCTAssertNil(settings["events"])
        XCTAssertNil(settings["attributes"])
    }

    func testMessengerIsReloadedWhenItsProcessEnds() async throws {
        sdk.load(settings: userA)
        try await waitForSession(of: "A")
        _ = try await evaluate("window.marker = 1")

        sdk.webViewWebContentProcessDidTerminate(try XCTUnwrap(sdk.webView))
        sdk.event(name: "after")

        try await waitUntilCommands(["event"])
        let marker = try await evaluate("window.marker ?? null")
        XCTAssertTrue(marker is NSNull)
        XCTAssertEqual(initializedCount, 1)
    }

    // MARK: - Switching contact

    func testUpdateWithAnotherUserStartsANewSession() async throws {
        sdk.load(settings: userA)
        try await waitForSession(of: "A")

        sdk.update(settings: userB)
        try await waitForSession(of: "B")

        let settings = try await pageSettings()
        XCTAssertNil(settings["email"])
        XCTAssertNil(settings["email_hash"])
        XCTAssertNil(settings["company"])
        try await assertStartedWithoutSession()
    }

    func testUpdateBeforeTheMessengerIsReadyIsNotLost() async throws {
        makeSDK(readyDelay: 700)
        sdk.load(settings: anonymous)
        sdk.event(name: "early")
        sdk.update(settings: userB)
        try await waitForSession(of: "B")
        try await waitUntil { self.initializedCount == 1 }
        let commands = try await self.commands()
        XCTAssertEqual(commands, ["event"])
    }

    func testUpdatesBeforeTheMessengerIsReadyAddUp() async throws {
        makeSDK(readyDelay: 500)
        sdk.load(settings: CustomerlySettings(app_id: "app", user_id: "A", attributes: ["x": 1], events: [Event(name: "a")]))
        sdk.attribute(name: "y", value: "old")
        sdk.attribute(name: "z", value: "kept")
        sdk.update(settings: CustomerlySettings(app_id: "app", attributes: ["y": "new"], events: [Event(name: "b")]))
        try await waitForSession(of: "A")

        let settings = try await pageSettings()
        XCTAssertEqual((settings["events"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["a", "b"])
        let attributes = try XCTUnwrap(settings["attributes"] as? [String: Any])
        XCTAssertEqual(attributes["x"] as? Int, 1)
        XCTAssertEqual(attributes["y"] as? String, "new")
        try await waitUntilCommands(["attribute"])
    }

    func testUpdateOfTheSameUserAndLoginKeepThePage() async throws {
        sdk.load(settings: anonymous)
        try await waitForSession(of: "anonymous")
        _ = try await evaluate("window.marker = 1")

        sdk.update(settings: userA)
        sdk.update(settings: CustomerlySettings(app_id: "app", user_id: "A", name: "New name"))
        sdk.event(name: "test")

        let marker = try await evaluate("window.marker") as? Int
        XCTAssertEqual(marker, 1)
        let commands = try await self.commands()
        XCTAssertEqual(commands, ["update", "update", "event"])
        XCTAssertEqual(notificationCleanups, 0)
    }

    func testLoadSwitchesContactOnlyWhenItsSettingsChange() async throws {
        sdk.load(settings: anonymous)
        try await waitForSession(of: "anonymous")
        sdk.update(settings: userA)

        // A recreated CustomerlyView passes its original settings again: the login must survive.
        sdk.load(settings: anonymous)
        XCTAssertEqual(notificationCleanups, 0)

        sdk.load(settings: userB)
        try await waitForSession(of: "B")
        XCTAssertEqual(notificationCleanups, 1)

        sdk.update(settings: userA)
        try await waitForSession(of: "A")
        sdk.load(settings: userB)
        try await waitForSession(of: "B")
        XCTAssertEqual(notificationCleanups, 3)
    }

    func testCommandsOfThePreviousUserAreDropped() async throws {
        makeSDK(readyDelay: 500)
        sdk.load(settings: userA)
        sdk.attribute(name: "message", value: "from A")
        sdk.logout()
        sdk.event(name: "after")
        try await waitUntil { self.initializedCount == 1 }
        let commands = try await self.commands()
        XCTAssertEqual(commands, ["event"])
    }

    // MARK: - Rules

    func testContactIdentityRules() {
        func identity(_ userId: String?, _ email: String?) -> ContactIdentity {
            ContactIdentity(CustomerlySettings(app_id: "app", user_id: userId, email: email))
        }
        XCTAssertTrue(identity(nil, nil).continues(as: identity("A", nil)))
        XCTAssertTrue(identity("A", "a@x.com").continues(as: identity("A", "new@x.com")))
        XCTAssertTrue(identity("A", "a@x.com").continues(as: identity(nil, " A@X.com ")))
        XCTAssertFalse(identity("A", "a@x.com").continues(as: identity("B", "a@x.com")))
        XCTAssertFalse(identity(nil, "a@x.com").continues(as: identity("B", "b@x.com")))
        XCTAssertTrue(identity("A", nil).continues(as: identity(nil, "a@x.com")))
        XCTAssertTrue(identity("A", nil).continues(as: identity(nil, nil)))
        XCTAssertEqual(identity("", " "), .anonymous)
    }

    func testUserWithoutEmailHashIsUnverified() {
        XCTAssertTrue(ContactIdentity(userB).isUnverified(emailHash: nil))
        XCTAssertTrue(ContactIdentity(userA).isUnverified(emailHash: ""))
        XCTAssertFalse(ContactIdentity(userA).isUnverified(emailHash: "hash-a"))
        XCTAssertFalse(ContactIdentity(anonymous).isUnverified(emailHash: nil))

        let restyled = userA.merging(CustomerlySettings(app_id: "app", user_id: "A", accentColor: "#000000"))
        XCTAssertFalse(ContactIdentity(restyled).isUnverified(emailHash: restyled.email_hash))
        let renamed = userA.merging(CustomerlySettings(app_id: "app", user_id: "A", email: "new@example.com"))
        XCTAssertTrue(ContactIdentity(renamed).isUnverified(emailHash: renamed.email_hash))
    }

    func testMergingDropsTheHashOfAnotherEmail() {
        func hash(after update: CustomerlySettings) -> String? { userA.merging(update).email_hash }
        XCTAssertEqual(hash(after: anonymous), "hash-a")
        XCTAssertEqual(hash(after: CustomerlySettings(app_id: "app", email: " A@example.com")), "hash-a")
        XCTAssertNil(hash(after: CustomerlySettings(app_id: "app", user_id: "A", email: "new@example.com")))
        XCTAssertEqual(hash(after: CustomerlySettings(app_id: "app", email: "new@example.com", email_hash: "new")), "new")
    }

    func testLogoutForgetsTheLastPageViewed() {
        XCTAssertNil(CustomerlySettings(app_id: "app", last_page_viewed: "Orders").withoutContact().last_page_viewed)
    }

    func testOnlyMessengerCookiesAreCleared() throws {
        func cookie(_ name: String, _ domain: String) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: "1", .domain: domain, .path: "/"]))
        }
        XCTAssertTrue(MessengerSession.isMessengerCookie(try cookie("customerly_jwt", ".customerly.io")))
        XCTAssertTrue(MessengerSession.isMessengerCookie(try cookie("customerly_jwt", "customerly.io")))
        XCTAssertFalse(MessengerSession.isMessengerCookie(try cookie("customerly_jwt", "notcustomerly.io")))
        XCTAssertFalse(MessengerSession.isMessengerCookie(try cookie("session", "customerly.io")))
    }

    // MARK: - Helpers

    private func makeSDK(readyDelay: Int = 0) {
        sdk?.webView?.configuration.userContentController.removeScriptMessageHandler(forName: "customerlyNative")
        initializedCount = 0
        notificationCleanups = 0
        sdk = Customerly()
        sdk.launcherURL = "data:text/javascript;base64," + Data(Self.launcher(readyDelay: readyDelay).utf8).base64EncodedString()
        sdk.removeDeliveredNotifications = { [unowned self] in notificationCleanups += 1 }
        sdk.setOnMessengerInitialized { [unowned self] in initializedCount += 1 }
    }

    private func clearCookies() async {
        await withCheckedContinuation { continuation in
            MessengerSession.clearCookies { continuation.resume() }
        }
    }

    private func evaluate(_ script: String) async throws -> Any? {
        try await WebViewTesting.evaluate(script, in: XCTUnwrap(sdk.webView))
    }

    private func pageSettings() async throws -> [String: Any] {
        let settings = try await evaluate("window.settings") as? [String: Any]
        return try XCTUnwrap(settings)
    }

    private func commands() async throws -> [String] {
        let commands = try await evaluate("window.commands") as? [String]
        return try XCTUnwrap(commands)
    }

    private func assertStartedWithoutSession(file: StaticString = #filePath, line: UInt = #line) async throws {
        let cookie = try await evaluate("window.initialCookie") as? String
        XCTAssertEqual(cookie, "", file: file, line: line)
    }

    private func waitForSession(of user: String) async throws {
        let deadline = Date().addingTimeInterval(20)
        while true {
            if try await evaluate("window.ready ? document.cookie : ''") as? String == "customerly_jwt=\(user)" { return }
            if Date() > deadline { throw WebViewTesting.TimedOut(what: "the session of \(user)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            if Date() > deadline { throw WebViewTesting.TimedOut(what: "the condition") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitUntilCommands(_ expected: [String]) async throws {
        let deadline = Date().addingTimeInterval(20)
        while try await evaluate("window.commands ?? []") as? [String] != expected {
            if Date() > deadline { throw WebViewTesting.TimedOut(what: "the commands") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func launcher(readyDelay: Int) -> String {
        """
        window.initialCookie = document.cookie;
        window.settings = customerly.settings;
        window.commands = [];
        setTimeout(function() {
          ["event", "attribute", "open", "update", "sendNewMessage"].forEach(function(name) {
            customerly[name] = function() { commands.push(name); };
          });
          document.cookie = "customerly_jwt=" + (settings.user_id || "anonymous") +
            "; domain=customerly.io; path=/; max-age=3600; secure; samesite=none";
          window.ready = true;
          customerly.onMessengerInitialized();
        }, \(readyDelay));
        """
    }
}

/// Stands in for the host's view controller: the test decides when the presentation ends.
private final class PresentingViewController: UIViewController {
    private var completion: (() -> Void)?
    private(set) var presentationCount = 0

    override func present(_ viewController: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        self.completion = completion
        presentationCount += 1
    }

    func finishPresentation() {
        let completion = self.completion
        self.completion = nil
        completion?()
    }
}
