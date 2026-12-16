// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

final class PreferencesAndNotifierTests: XCTestCase {
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "xyz.kondor.myzt.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: Preferences

    func testFreshStoresReadAllOff() {
        let defaults = UserDefaults(suiteName: suiteName)!
        for store in [UserDefaultsPreferences(defaults: defaults) as PreferencesStore, InMemoryPreferences()] {
            for event in NotificationEvent.allCases {
                XCTAssertFalse(store.bool(forKey: event.defaultsKey), event.defaultsKey)
            }
        }
    }

    func testWrittenValuesReadBackFromSecondInstanceOnSameSuite() {
        let first = UserDefaultsPreferences(defaults: UserDefaults(suiteName: suiteName)!)
        first.set(true, forKey: NotificationEvent.disconnected.defaultsKey)
        let second = UserDefaultsPreferences(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertTrue(second.bool(forKey: NotificationEvent.disconnected.defaultsKey))
        XCTAssertFalse(second.bool(forKey: NotificationEvent.connected.defaultsKey))
        second.set(false, forKey: NotificationEvent.disconnected.defaultsKey)
        XCTAssertFalse(first.bool(forKey: NotificationEvent.disconnected.defaultsKey))
    }

    func testInMemoryStoreDoesNotShareStateBetweenInstances() {
        let a = InMemoryPreferences()
        a.set(true, forKey: "notify.connected")
        XCTAssertFalse(InMemoryPreferences().bool(forKey: "notify.connected"))
    }

    // MARK: Notifiers

    func testRecordingNotifierGrantsOnRequestAndOnlyPostsWhenGranted() async {
        let notifier = RecordingNotifier()
        notifier.post(title: "t", body: "dropped: not granted yet")
        XCTAssertTrue(notifier.posts.isEmpty)
        let initial = await notifier.authorizationState()
        XCTAssertEqual(initial, .notDetermined)
        let granted = await notifier.requestAuthorization()
        XCTAssertTrue(granted)
        let after = await notifier.authorizationState()
        XCTAssertEqual(after, .granted)
        notifier.post(title: "t", body: "b")
        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertEqual(notifier.authorizationRequests, 1)
    }

    func testRecordingNotifierCountsOpenSettingsCalls() {
        let notifier = RecordingNotifier(state: .denied)
        notifier.openSystemNotificationSettings()
        XCTAssertEqual(notifier.settingsOpened, 1)
    }

    func testRecordingNotifierDeniedStaysDenied() async {
        let notifier = RecordingNotifier(state: .denied)
        let granted = await notifier.requestAuthorization()
        XCTAssertFalse(granted)
        notifier.post(title: "t", body: "b")
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    /// The test runner is not a `.app` bundle, which is the "bare binary" case.
    func testLiveNotifierOutsideAppBundleIsUnavailableAndSilent() async {
        let notifier = LiveNotifier()
        let state = await notifier.authorizationState()
        XCTAssertEqual(state, .unavailable)
        let granted = await notifier.requestAuthorization()
        XCTAssertFalse(granted)
        notifier.post(title: "t", body: "b") // must not crash or prompt
    }
}
