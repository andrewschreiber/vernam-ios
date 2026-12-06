//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import UserNotifications

/// What the NSE hands back for a gateway push, without the
/// `com.apple.developer.usernotifications.filtering` entitlement (stripped: request-only).
///
/// Without that entitlement iOS always shows the content the NSE returns, so an empty content
/// (upstream's way to stay silent) would show a blank alert. Rules:
/// - If this NSE run posted notifications (new messages, or the "phone locked" / low-storage
///   notices), the newest one becomes the push's own content and its separate copy is removed,
///   so the user sees each notification once.
/// - Otherwise (nothing could be fetched: no network, DB locked and already announced, timeout,
///   or only receipts and sync traffic) a generic "New message" is shown.
///
/// The text comes from the app's `NEW_MESSAGE` string, the same key the gateway's APNs payload
/// uses (`{"aps":{"alert":{"loc-key":"NEW_MESSAGE"},"mutable-content":1}}`).
enum VernamNotificationContent {
    static func generic(badge: NSNumber? = nil) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.body = NSString.localizedUserNotificationString(forKey: "NEW_MESSAGE", arguments: nil)
        content.sound = .default
        content.badge = badge
        return content
    }

    /// `content` is what upstream's NSE would return (usually only a badge).
    static func visibleContent(
        for content: UNNotificationContent,
        postedSince start: Date,
        pushRequestIdentifier: String,
    ) async -> UNNotificationContent {
        if !content.title.isEmpty || !content.body.isEmpty {
            return content
        }
        let center = UNUserNotificationCenter.current()
        let posted = await center.deliveredNotifications()
            .filter { $0.date >= start && $0.request.identifier != pushRequestIdentifier }
            .max { $0.date < $1.date }
        guard
            let posted,
            !posted.request.content.body.isEmpty || !posted.request.content.title.isEmpty,
            let copy = posted.request.content.mutableCopy() as? UNMutableNotificationContent
        else {
            return generic(badge: content.badge)
        }
        if let badge = content.badge { copy.badge = badge }
        center.removeDeliveredNotifications(withIdentifiers: [posted.request.identifier])
        return copy
    }
}
