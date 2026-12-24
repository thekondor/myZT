// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

/// Settings screen, notification toggles, permission flow and event routing.
@MainActor
final class NotificationSettingsTests: XCTestCase {
    private let nwid = "8286ac0e4c123456"
    var backend: FakeBackend!
    var notifier: FakeNotifier!
    var preferences: InMemoryPreferences!
    var model: AppModel!

    override func setUp() {
        super.setUp()
        backend = FakeBackend()
        notifier = FakeNotifier()
        preferences = InMemoryPreferences()
        makeModel()
    }

    /// A fresh model over the same preferences, as after an app restart.
    private func makeModel(visible: Bool = true) {
        model = AppModel(backend: backend, notifier: notifier, preferences: preferences,
                         clipboard: RecordingClipboard())
        model.panelVisible = visible
    }

    // MARK: Helpers

    private func network(
        id: String? = nil, status: String = "OK", name: String = "home-lab", authURL: String = ""
    ) -> ZTNetwork {
        ZTNetwork(json: [
            "id": id ?? nwid, "name": name, "status": status, "type": "PRIVATE",
            "mac": "aa:bb:cc:dd:ee:ff", "portDeviceName": "zt0", "allowManaged": true,
            "assignedAddresses": ["10.147.19.2/24"], "authenticationURL": authURL,
        ])!
    }

    private func snapshot(_ networks: [ZTNetwork] = [], online: Bool = true) -> ServiceSnapshot {
        var snap = ServiceSnapshot()
        snap.online = online
        snap.checked = true
        snap.state.status = ZTStatus(json: ["address": "8ac7230489", "version": "1.14.0"])
        snap.state.networks = networks
        return snap
    }

    private func seed(_ snap: ServiceSnapshot) {
        backend.snapshot = snap
        backend.emit()
    }

    private func enable(_ events: NotificationEvent...) async {
        for event in events { await model.toggleNotification(event)?.value }
    }

    private func authNetwork() -> ZTNetwork {
        network(status: "AUTHENTICATION_REQUIRED", authURL: "https://sso.example/login")
    }

    private func settingTile(_ event: NotificationEvent) -> Tile? {
        model.visibleTiles.first { $0.id == "setting-\(event.rawValue)" }
    }

    // MARK: Settings screen

    func testOpenSettingsFromRootShowsToggledOffTiles() {
        model.openSettings()
        XCTAssertEqual(model.currentScreen, .settings)
        XCTAssertEqual(model.breadcrumb, ["myZT", "Settings"])
        XCTAssertEqual(model.visibleSections.map(\.label), ["STARTUP", "AUTOMATION", "NOTIFICATIONS"])
        XCTAssertEqual(model.visibleTiles.map(\.id),
                       ["start-at-login", "setting-automation-panel", "setting-connected",
                        "setting-disconnected", "setting-authRequired"])
        for tile in model.visibleTiles {
            XCTAssertTrue(tile.isToggle)
            XCTAssertFalse(tile.toggleOn, "off by default: \(tile.id)")
            XCTAssertTrue(tile.subtitle.hasPrefix("Off"))
            XCTAssertEqual(tile.role, .action)
        }
    }

    func testOpenSettingsFromNetworkViewAndEscReturns() {
        seed(snapshot([network()]))
        model.push(.network(id: nwid))
        model.query = "dns"
        model.openSettings()
        XCTAssertEqual(model.currentScreen, .settings)
        XCTAssertEqual(model.query, "", "opening clears the query like any drill-down")
        model.escape()
        XCTAssertEqual(model.currentScreen, .network(id: nwid))
    }

    func testOpenSettingsClearsZoomAndOverlays() {
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        model.push(.network(id: nwid))
        XCTAssertTrue(model.connectingOverlay)
        model.openSettings()
        XCTAssertFalse(model.connectingOverlay)
        XCTAssertNil(model.zoomedTileID)
    }

    func testOpenSettingsIsNoOpWhenAlreadyThere() {
        model.openSettings()
        model.openSettings()
        XCTAssertEqual(model.stack, [.root, .settings])
    }

    func testOpenSettingsIgnoredWhileJoinDialogOpen() {
        model.openJoinDialog()
        model.openSettings()
        XCTAssertEqual(model.currentScreen, .root)
        XCTAssertNotNil(model.joinDialog)
    }

    func testOpenSettingsIgnoredWhileConfirmationOpen() {
        seed(snapshot([network()]))
        model.push(.network(id: nwid))
        model.execute(model.visibleTiles.first { $0.id == "disconnect-\(nwid)" }!)
        XCTAssertNotNil(model.pendingConfirmation)
        model.openSettings()
        XCTAssertEqual(model.currentScreen, .network(id: nwid))
        XCTAssertNotNil(model.pendingConfirmation, "dialog untouched")
    }

    func testBackspaceOnEmptyQueryLeavesSettings() {
        model.openSettings()
        model.backspaceOnEmpty()
        XCTAssertEqual(model.currentScreen, .root)
    }

    func testQueryFiltersSettingsTiles() {
        model.openSettings()
        model.query = "auth"
        XCTAssertEqual(model.visibleTiles.map(\.id), ["setting-authRequired"])
        model.query = "zzzz"
        XCTAssertTrue(model.visibleTiles.isEmpty)
    }

    func testRootHasSettingsTileThatOpensSettings() {
        let tile = model.visibleTiles.first { $0.id == "settings" }
        XCTAssertNotNil(tile)
        XCTAssertTrue(tile!.subtitle.contains("⌘,"))
        model.execute(tile!)
        XCTAssertEqual(model.currentScreen, .settings)
    }

    func testRootSettingsTileMatchesAndIsSelectedForSett() {
        model.query = "sett"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "settings")
    }

    func testRootSettingsTileSitsBeforeAbout() {
        let ids = model.visibleTiles.map(\.id)
        XCTAssertLessThan(ids.firstIndex(of: "settings")!, ids.firstIndex(of: "about")!)
    }

    // MARK: Shortcut matching

    func testSettingsShortcutMatching() {
        XCTAssertTrue(PanelController.isSettingsShortcut(keyCode: 43, modifiers: [.command]))
        XCTAssertTrue(PanelController.isSettingsShortcut(keyCode: 43, modifiers: [.command, .capsLock]),
                      "caps lock does not change the shortcut")
        XCTAssertFalse(PanelController.isSettingsShortcut(keyCode: 43, modifiers: []))
        XCTAssertFalse(PanelController.isSettingsShortcut(keyCode: 43, modifiers: [.command, .shift]))
        XCTAssertFalse(PanelController.isSettingsShortcut(keyCode: 43, modifiers: [.command, .option]))
        XCTAssertFalse(PanelController.isSettingsShortcut(keyCode: 43, modifiers: [.control]))
        XCTAssertFalse(PanelController.isSettingsShortcut(keyCode: 47, modifiers: [.command]), "cmd+.")
    }

    // MARK: Defaults and persistence

    func testAllOffByDefaultAndNoPermissionRequested() {
        for event in NotificationEvent.allCases { XCTAssertFalse(model.isNotificationEnabled(event)) }
        XCTAssertEqual(notifier.requests, 0)
    }

    func testTogglePersistsAcrossRestart() async {
        await enable(.connected)
        XCTAssertTrue(preferences.bool(forKey: "notify.connected"))
        makeModel()
        XCTAssertTrue(model.isNotificationEnabled(.connected))
        XCTAssertFalse(model.isNotificationEnabled(.disconnected))
        XCTAssertFalse(model.isNotificationEnabled(.authRequired))
        model.openSettings()
        XCTAssertTrue(settingTile(.connected)!.toggleOn)
        XCTAssertTrue(settingTile(.connected)!.subtitle.hasPrefix("On"))
    }

    func testTurningOffPersistsToo() async {
        await enable(.connected)
        model.toggleNotification(.connected)
        XCTAssertFalse(preferences.bool(forKey: "notify.connected"))
        makeModel()
        XCTAssertFalse(model.isNotificationEnabled(.connected))
    }

    func testPreferenceKeyNames() {
        XCTAssertEqual(NotificationEvent.allCases.map(\.defaultsKey),
                       ["notify.connected", "notify.disconnected", "notify.authRequired"])
    }

    // MARK: Permission flow

    func testGrantedPermissionTurnsOnWithoutPrompt() async {
        notifier.state = .granted
        await enable(.connected)
        XCTAssertTrue(model.isNotificationEnabled(.connected))
        XCTAssertEqual(notifier.requests, 0)
    }

    func testFirstEnablePromptsOnceAndTurnsOnWhenAllowed() async {
        notifier.state = .notDetermined
        await enable(.connected)
        XCTAssertEqual(notifier.requests, 1)
        XCTAssertTrue(model.isNotificationEnabled(.connected))
        await enable(.disconnected)
        XCTAssertEqual(notifier.requests, 1, "already decided: no second prompt")
        XCTAssertTrue(model.isNotificationEnabled(.disconnected))
    }

    func testRefusedPromptKeepsToggleOffAndShowsBlockedDialog() async {
        notifier.state = .notDetermined
        notifier.promptAllows = false
        await enable(.connected)
        XCTAssertFalse(model.isNotificationEnabled(.connected))
        XCTAssertFalse(preferences.bool(forKey: "notify.connected"))
        XCTAssertEqual(model.pendingConfirmation?.kind, .blockedNotifications)
        XCTAssertNil(model.toast, "the dialog replaces the toast")
    }

    func testAlreadyDeniedDoesNotPromptAndShowsBlockedDialog() async {
        notifier.state = .denied
        await enable(.authRequired)
        XCTAssertEqual(notifier.requests, 0)
        XCTAssertFalse(model.isNotificationEnabled(.authRequired))
        XCTAssertEqual(model.pendingConfirmation?.kind, .blockedNotifications)
    }

    func testUnavailableKeepsToggleOffWithItsOwnToast() async {
        notifier.state = .unavailable
        await enable(.connected)
        XCTAssertEqual(notifier.requests, 0)
        XCTAssertFalse(model.isNotificationEnabled(.connected))
        XCTAssertTrue(model.toast?.contains("unavailable") == true)
        XCTAssertNil(model.pendingConfirmation, "System Settings cannot help outside an app bundle")
    }

    // MARK: Blocked-notifications dialog

    private func deniedAndBlocked() async {
        notifier.state = .denied
        model.openSettings()
        await enable(.connected)
    }

    func testBlockedDialogTileTextAndLabel() async {
        await deniedAndBlocked()
        let tile = model.confirmationTile
        XCTAssertEqual(tile?.title, "Notifications are blocked")
        XCTAssertTrue(tile?.subtitle.contains("System Settings") == true)
        XCTAssertEqual(tile?.accent, .danger)
        XCTAssertEqual(model.pendingConfirmation?.confirmLabel, "Open Settings")
    }

    func testBlockedDialogFocusStartsOnOpenSettings() async {
        model.confirmationFocus = .cancel // a stale value from an earlier dialog
        await deniedAndBlocked()
        XCTAssertEqual(model.confirmationFocus, .confirm)
    }

    func testOpenSettingsOpensPaneOnceAndLeavesToggleOffOnSettingsScreen() async {
        await deniedAndBlocked()
        model.activateConfirmationFocus()
        XCTAssertEqual(notifier.settingsOpened, 1)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.currentScreen, .settings, "stays on Settings")
        XCTAssertFalse(model.isNotificationEnabled(.connected))
        XCTAssertFalse(preferences.bool(forKey: "notify.connected"))
        XCTAssertTrue(backend.calls.isEmpty, "never touches the ZeroTier service")
    }

    func testConfirmPendingAlsoOpensSettings() async {
        await deniedAndBlocked()
        model.confirmPending()
        XCTAssertEqual(notifier.settingsOpened, 1)
    }

    func testEveryDismissalCancelsWithoutOpening() async {
        // Cancel button / Enter on Cancel
        await deniedAndBlocked()
        model.moveConfirmationFocus(-1)
        model.activateConfirmationFocus()
        XCTAssertNil(model.pendingConfirmation)
        // Esc / Backspace / scrim click all end in cancelConfirmation()
        await enable(.connected)
        XCTAssertNotNil(model.pendingConfirmation)
        model.cancelConfirmation()
        XCTAssertNil(model.pendingConfirmation)
        // typing a query
        await enable(.connected)
        model.query = "x"
        XCTAssertNil(model.pendingConfirmation)
        // leaving the screen
        model.query = ""
        await enable(.connected)
        model.pop()
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(notifier.settingsOpened, 0)
        XCTAssertFalse(model.isNotificationEnabled(.connected))
    }

    func testPanelResetCancelsBlockedDialog() async {
        await deniedAndBlocked()
        model.resetToRoot()
        XCTAssertNil(model.pendingConfirmation)
    }

    func testEnablingAfterAllowingInSystemSettingsWorksWithoutDialog() async {
        await deniedAndBlocked()
        model.confirmPending() // user goes to System Settings and allows myZT
        notifier.state = .granted
        await enable(.connected)
        XCTAssertTrue(model.isNotificationEnabled(.connected))
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(notifier.requests, 0, "no second prompt")
    }

    func testBlockedFallsBackToToastWhenJoinDialogIsOpen() async {
        notifier.state = .denied
        model.openSettings()
        let task = model.toggleNotification(.connected)
        model.openJoinDialog()
        await task?.value
        XCTAssertNotNil(model.joinDialog, "the user's dialog is untouched")
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertTrue(model.toast?.contains("blocked") == true)
    }

    func testBlockedFallsBackToToastWhenAnotherConfirmationIsOpen() async {
        seed(snapshot([network()]))
        notifier.state = .denied
        let task = model.toggleNotification(.connected)
        model.push(.network(id: nwid))
        model.execute(model.visibleTiles.first { $0.id == "disconnect-\(nwid)" }!)
        await task?.value
        XCTAssertEqual(model.pendingConfirmation?.kind, .disconnect(id: nwid), "disconnect dialog untouched")
        XCTAssertTrue(model.toast?.contains("blocked") == true)
    }

    func testBlockedDialogResultAppliesEvenIfPanelHidMeanwhile() async {
        notifier.state = .denied
        model.openSettings()
        let task = model.toggleNotification(.connected)
        model.panelVisible = false
        await task?.value
        XCTAssertEqual(model.pendingConfirmation?.kind, .blockedNotifications)
    }

    func testSystemSettingsLinkIsTheNotificationsPaneFocusedOnMyZT() {
        let url = SystemSettings.notifications
        XCTAssertEqual(url.scheme, "x-apple.systempreferences")
        XCTAssertEqual(url.absoluteString,
                       "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=xyz.kondor.myzt")
        XCTAssertEqual(SystemSettings.notificationsPlain.absoluteString,
                       "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }

    func testLinkBundleIDMatchesTheAppsInfoPlist() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any])
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, SystemSettings.appBundleID)
    }

    func testTurningOffNeverRequestsPermission() async {
        notifier.state = .granted
        await enable(.connected)
        notifier.state = .notDetermined
        model.toggleNotification(.connected)
        XCTAssertEqual(notifier.requests, 0)
        XCTAssertFalse(model.isNotificationEnabled(.connected))
    }

    func testPendingLookWhileRequestRunsAndSecondActivationIgnored() async {
        notifier.state = .notDetermined
        model.openSettings()
        let task = model.toggleNotification(.connected)
        XCTAssertTrue(settingTile(.connected)!.pending)
        XCTAssertEqual(settingTile(.connected)!.subtitle, "Applying...")
        XCTAssertNil(model.toggleNotification(.connected), "no second request while one is running")
        await task?.value
        XCTAssertFalse(settingTile(.connected)!.pending)
        XCTAssertTrue(settingTile(.connected)!.toggleOn)
        XCTAssertEqual(notifier.requests, 1)
    }

    func testResultAppliesEvenIfPanelHidesDuringPrompt() async {
        notifier.state = .notDetermined
        let task = model.toggleNotification(.connected)
        model.panelVisible = false // the system prompt took focus and the panel hid
        await task?.value
        XCTAssertTrue(model.isNotificationEnabled(.connected))
    }

    func testExecutingSettingTileRunsToggleFlow() async {
        model.openSettings()
        let tile = settingTile(.disconnected)!
        model.execute(tile)
        while !model.pendingNotifications.isEmpty { await Task.yield() }
        XCTAssertTrue(model.isNotificationEnabled(.disconnected))
    }

    func testNoPromptFromNetworkEventsWhenAllOff() {
        model.panelVisible = false
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        seed(snapshot())
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(notifier.requests, 0)
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    // MARK: Routing: hidden panel

    func testHiddenAndOnPostsConnected() async {
        notifier.state = .granted
        await enable(.connected)
        model.panelVisible = false
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertTrue(notifier.posts[0].body.contains("home-lab"))
        XCTAssertNil(model.toast)
    }

    func testHiddenAndOnPostsDisconnected() async {
        await enable(.disconnected)
        model.panelVisible = false
        seed(snapshot([network()]))
        seed(snapshot())
        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertTrue(notifier.posts[0].body.contains("home-lab"))
    }

    func testHiddenAndOnPostsAuthRequired() async {
        await enable(.authRequired)
        model.panelVisible = false
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertTrue(notifier.posts[0].body.contains(nwid))
    }

    func testHiddenAndOffPostsNothing() {
        model.panelVisible = false
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        seed(snapshot())
        seed(snapshot([authNetwork()]))
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    func testEachToggleOnlyControlsItsOwnEvent() async {
        await enable(.connected)
        model.panelVisible = false
        seed(snapshot([network()]))
        seed(snapshot()) // disconnect, but only "connected" is on
        seed(snapshot([authNetwork()]))
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    // MARK: Routing: visible panel

    func testVisibleAndOnShowsToastOnly() async {
        await enable(.connected, .disconnected, .authRequired)
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        XCTAssertEqual(model.toast, "Connected to home-lab")
        seed(snapshot())
        XCTAssertEqual(model.toast, "Disconnected from home-lab")
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(model.toast, "home-lab needs SSO login")
        XCTAssertTrue(notifier.posts.isEmpty, "never both a toast and a notification")
    }

    func testVisibleAndOffStillShowsToasts() {
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        XCTAssertEqual(model.toast, "Connected to home-lab")
        seed(snapshot())
        XCTAssertEqual(model.toast, "Disconnected from home-lab")
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(model.toast, "home-lab needs SSO login")
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    func testOwnDisconnectFromPanelIsToastOnly() async {
        await enable(.disconnected)
        seed(snapshot([network()]))
        model.push(.network(id: nwid))
        model.execute(model.visibleTiles.first { $0.id == "disconnect-\(nwid)" }!)
        model.confirmPending()
        XCTAssertEqual(model.toast, "Disconnected from home-lab")
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    func testAuthToastUsesIDWhenNetworkHasNoName() {
        seed(snapshot([network(status: "AUTHENTICATION_REQUIRED", name: "",
                               authURL: "https://sso.example/login")]))
        XCTAssertEqual(model.toast, "\(nwid) needs SSO login")
    }

    // MARK: Event definitions and de-duplication

    func testFirstSnapshotIsSilentForConnectAndDisconnect() async {
        await enable(.connected, .disconnected)
        model.panelVisible = false
        seed(snapshot([network()]))
        seed(snapshot([network()]))
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    func testAuthEpisodeInFirstSnapshotIsAnnouncedByToast() {
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(model.toast, "home-lab needs SSO login")
    }

    func testAuthEpisodeInFirstSnapshotNotifiesWhenHiddenAndOn() async {
        await enable(.authRequired)
        model.panelVisible = false
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(notifier.posts.count, 1)
    }

    func testOneNotificationPerAuthEpisodeAndNewEpisodeNotifiesAgain() async {
        await enable(.authRequired)
        model.panelVisible = false
        for _ in 0..<5 { seed(snapshot([authNetwork()])) }
        XCTAssertEqual(notifier.posts.count, 1)
        seed(snapshot([network()]))
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(notifier.posts.count, 2)
    }

    func testTurningOnMidEpisodeDoesNotReplay() async {
        model.panelVisible = false
        seed(snapshot([authNetwork()]))
        await enable(.authRequired)
        seed(snapshot([authNetwork()]))
        XCTAssertTrue(notifier.posts.isEmpty, "episode already seen before the toggle was on")
        seed(snapshot([network()]))
        seed(snapshot([authNetwork()]))
        XCTAssertEqual(notifier.posts.count, 1, "the next episode does notify")
    }

    func testAuthWithoutURLDoesNotAnnounce() async {
        await enable(.authRequired)
        model.panelVisible = false
        seed(snapshot([network(status: "AUTHENTICATION_REQUIRED")]))
        XCTAssertTrue(notifier.posts.isEmpty)
        XCTAssertNil(model.toast)
    }

    func testServiceOutageIsNotADisconnect() async {
        await enable(.disconnected)
        model.panelVisible = false
        let joined = snapshot([network()])
        seed(joined)
        var offline = joined // the client keeps the last good state while unreachable
        offline.online = false
        seed(offline)
        seed(joined)
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    func testSteadyStatePollsStaySilent() async {
        await enable(.connected, .disconnected, .authRequired)
        model.panelVisible = false
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        let count = notifier.posts.count
        for _ in 0..<5 { seed(snapshot([network()])) }
        XCTAssertEqual(notifier.posts.count, count)
    }

    func testRevokedPermissionAfterOptInPostsNothingAndDoesNotPrompt() async {
        let recorder = RecordingNotifier(state: .notDetermined)
        model = AppModel(backend: backend, notifier: recorder, preferences: preferences,
                         clipboard: RecordingClipboard())
        await model.toggleNotification(.connected)?.value
        XCTAssertTrue(model.isNotificationEnabled(.connected))
        XCTAssertEqual(recorder.authorizationRequests, 1)
        recorder.state = .denied // revoked later in System Settings
        model.panelVisible = false
        seed(snapshot([network(status: "REQUESTING_CONFIGURATION")]))
        seed(snapshot([network()]))
        XCTAssertTrue(recorder.posts.isEmpty, "the notifier drops it silently")
        XCTAssertEqual(recorder.authorizationRequests, 1, "no new prompt")
        XCTAssertTrue(model.isNotificationEnabled(.connected), "the preference itself is untouched")
    }
}
