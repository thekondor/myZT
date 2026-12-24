// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import UserNotifications
import os

/// Unified-log diagnostics (subsystem `xyz.kondor.myzt`, category `diag`). Readable even for
/// `open`-launched apps, where plain NSLog is not; used to trace panel-show and App Intents activity.
let diagLog = Logger(subsystem: "xyz.kondor.myzt", category: "diag")

/// Where copy tiles put their text. Injected so automated runs never touch the user's pasteboard
/// (clipboard managers and synced clipboards would see test values and real addresses).
protocol ClipboardWriting: AnyObject {
    func copy(_ string: String)
}

final class SystemClipboard: ClipboardWriting {
    private let pasteboard: NSPasteboard

    /// `pasteboard` defaults to the general one; tests pass a uniquely named pasteboard.
    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func copy(_ string: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}

/// Keeps copies in memory. Used by both self-test modes and the screenshot run.
final class RecordingClipboard: ClipboardWriting {
    private(set) var copied: [String] = []
    var last: String? { copied.last }
    func copy(_ string: String) { copied.append(string) }
}

enum NotificationAuthorization: Equatable {
    case notDetermined, granted, denied, unavailable
}

enum SystemSettings {
    static let appBundleID = "xyz.kondor.myzt"
    private static let notificationsPane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"

    /// The Notifications pane (macOS 13+), asking for myZT's own entry via `?id=<bundle id>`.
    /// Apple does not document the `id` part; if the system ignores it, the plain pane opens.
    static var notifications: URL {
        URL(string: notificationsPane + "?id=" + appBundleID)!
    }

    /// Fallback form without the app id.
    static var notificationsPlain: URL { URL(string: notificationsPane)! }
}

protocol Notifier {
    func post(title: String, body: String)
    /// Opens the system notification settings so the user can allow myZT.
    func openSystemNotificationSettings()
    /// Current macOS permission, without prompting.
    func authorizationState() async -> NotificationAuthorization
    /// Shows the macOS permission prompt (once per install). Returns whether notifications are allowed.
    func requestAuthorization() async -> Bool
}

/// Real notifications. Permission is never requested from `post`; only `requestAuthorization`
/// (called when the user turns a notification setting on) may prompt.
final class LiveNotifier: NSObject, Notifier, UNUserNotificationCenterDelegate {
    private var usable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    override init() {
        super.init()
        if usable { UNUserNotificationCenter.current().delegate = self }
    }

    func post(title: String, body: String) {
        guard usable else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: nil)
            center.add(request)
        }
    }

    func openSystemNotificationSettings() {
        NSWorkspace.shared.open(SystemSettings.notifications)
    }

    func authorizationState() async -> NotificationAuthorization {
        guard usable else { return .unavailable }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        default: return .granted
        }
    }

    func requestAuthorization() async -> Bool {
        guard usable else { return false }
        let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        return granted ?? false
    }

    /// Closing the panel with Esc leaves myZT as the active app, and macOS hides banners of the
    /// active app unless the delegate asks for them.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner])
    }
}

/// Stand-in for hermetic runs (`--fake-service`, `--screenshots`): grants permission on request
/// and records posts instead of talking to Notification Center.
final class RecordingNotifier: Notifier {
    private(set) var posts: [(title: String, body: String)] = []
    private(set) var authorizationRequests = 0
    private(set) var settingsOpened = 0
    var state: NotificationAuthorization

    init(state: NotificationAuthorization = .notDetermined) {
        self.state = state
    }

    func post(title: String, body: String) {
        guard state == .granted else { return }
        posts.append((title, body))
    }

    func openSystemNotificationSettings() { settingsOpened += 1 }

    func authorizationState() async -> NotificationAuthorization { state }

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        if state == .notDetermined { state = .granted }
        return state == .granted
    }
}
