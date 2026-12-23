import Foundation
import UserNotifications
import WebKit

/// The contact the host app signed in to the messenger.
struct ContactIdentity: Equatable {
    static let anonymous = ContactIdentity(userId: nil, email: nil)

    let userId: String?
    let email: String?

    private init(userId: String?, email: String?) {
        self.userId = userId
        self.email = email
    }

    init(_ settings: CustomerlySettings) {
        func normalized(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        self.init(userId: normalized(settings.user_id), email: normalized(settings.email)?.lowercased())
    }

    /// Whether the current session can go on with `next`. An anonymous visitor can sign in and keep their
    /// conversations, while an identified contact goes on only when `next` is provably the same one.
    func continues(as next: ContactIdentity) -> Bool {
        if self == .anonymous { return true }
        if let userId = userId, let nextUserId = next.userId { return userId == nextUserId }
        if let email = email, let nextEmail = next.email { return email == nextEmail }
        return false
    }

    func isUnverified(emailHash: String?) -> Bool {
        self != .anonymous && (emailHash ?? "").isEmpty
    }

    func merging(_ next: ContactIdentity) -> ContactIdentity {
        ContactIdentity(userId: next.userId ?? userId, email: next.email ?? email)
    }
}

/// What the messenger leaves on the device for a contact.
enum MessengerSession {
    static let cookiePrefix = "customerly_"
    static let notificationPrefix = "customerly_new_message_"

    static func clearCookies(completion: @escaping () -> Void) {
        clearSharedCookies()

        let dataStore = WKWebsiteDataStore.default()
        // Before the first WebView of the process, the cookie store reads as empty until the data records are fetched.
        dataStore.fetchDataRecords(ofTypes: [WKWebsiteDataTypeCookies]) { _ in
            deleteMessengerCookies(in: dataStore.httpCookieStore, completion: completion)
        }
    }

    private static func deleteMessengerCookies(in store: WKHTTPCookieStore, completion: @escaping () -> Void) {
        store.getAllCookies { cookies in
            let group = DispatchGroup()
            for cookie in cookies where isMessengerCookie(cookie) {
                group.enter()
                store.delete(cookie) { group.leave() }
            }
            group.notify(queue: .main, execute: completion)
        }
    }

    /// Versions up to 1.3.0 also copied the messenger cookies here.
    static func clearSharedCookies() {
        let storage = HTTPCookieStorage.shared
        storage.cookies?.filter(isMessengerCookie).forEach(storage.deleteCookie)
    }

    static func removeDeliveredNotifications() {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            let identifiers = notifications.map(\.request.identifier).filter { $0.hasPrefix(notificationPrefix) }
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    static func isMessengerCookie(_ cookie: HTTPCookie) -> Bool {
        cookie.name.hasPrefix(cookiePrefix) && ".\(cookie.domain)".hasSuffix(".\(MessengerPage.host)")
    }
}
