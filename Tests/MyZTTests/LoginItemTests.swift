// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

/// Start at Login: the login-item seam and the Settings toggle.
@MainActor
final class LoginItemTests: XCTestCase {
    // MARK: Fake seam

    func testFakeRegisterUnregisterRoundTrip() throws {
        let fake = FakeLoginItemManager()
        XCTAssertEqual(fake.state, .notRegistered)
        try fake.register()
        XCTAssertEqual(fake.state, .enabled)
        XCTAssertEqual(fake.registerCalls, 1)
        try fake.unregister()
        XCTAssertEqual(fake.state, .notRegistered)
        XCTAssertEqual(fake.unregisterCalls, 1)
    }

    func testFakeRegisterCanLandInRequiresApproval() throws {
        let fake = FakeLoginItemManager()
        fake.stateAfterRegister = .requiresApproval
        try fake.register()
        XCTAssertEqual(fake.state, .requiresApproval)
    }

    func testFakeFailureInjectionKeepsState() {
        let fake = FakeLoginItemManager()
        fake.registerError = NSError(domain: "test", code: 1)
        XCTAssertThrowsError(try fake.register())
        XCTAssertEqual(fake.state, .notRegistered)
        fake.state = .enabled
        fake.unregisterError = NSError(domain: "test", code: 2)
        XCTAssertThrowsError(try fake.unregister())
        XCTAssertEqual(fake.state, .enabled)
    }

    func testFakeOpenSettingsCounter() {
        let fake = FakeLoginItemManager()
        XCTAssertEqual(fake.settingsOpened, 0)
        fake.openSystemSettingsLoginItems()
        fake.openSystemSettingsLoginItems()
        XCTAssertEqual(fake.settingsOpened, 2)
    }

    // MARK: Settings toggle

    private var backend: FakeBackend!
    private var loginFake: FakeLoginItemManager!
    private var model: AppModel!

    private func makeModel() {
        backend = FakeBackend()
        loginFake = FakeLoginItemManager()
        model = AppModel(backend: backend, notifier: FakeNotifier(),
                         preferences: InMemoryPreferences(), clipboard: RecordingClipboard(),
                         loginItem: loginFake)
        model.panelVisible = true
    }

    private var loginTile: Tile? {
        model.visibleTiles.first { $0.id == "start-at-login" }
    }

    private func openSettingsAndExecuteTile() {
        model.openSettings()
        model.execute(loginTile!)
    }

    func testSettingsShowsStartupSectionWithToggleOffByDefault() {
        makeModel()
        model.openSettings()
        XCTAssertEqual(model.visibleSections.map(\.label), ["STARTUP", "AUTOMATION", "NOTIFICATIONS"])
        XCTAssertEqual(model.visibleTiles.first?.id, "start-at-login")
        let tile = loginTile!
        XCTAssertTrue(tile.isToggle)
        XCTAssertFalse(tile.toggleOn)
        XCTAssertTrue(tile.subtitle.hasPrefix("Off"))
        XCTAssertEqual(tile.role, .action)
        XCTAssertEqual(loginFake.registerCalls, 0, "opening Settings never registers")
    }

    func testEnableRegistersAndShowsOn() {
        makeModel()
        openSettingsAndExecuteTile()
        XCTAssertEqual(loginFake.registerCalls, 1)
        XCTAssertEqual(loginFake.state, .enabled)
        XCTAssertTrue(loginTile!.toggleOn)
        XCTAssertTrue(loginTile!.subtitle.hasPrefix("On"))
        XCTAssertNil(model.pendingConfirmation)
    }

    func testDisableUnregistersAndShowsOff() {
        makeModel()
        openSettingsAndExecuteTile()
        model.execute(loginTile!)
        XCTAssertEqual(loginFake.unregisterCalls, 1)
        XCTAssertEqual(loginFake.state, .notRegistered)
        XCTAssertFalse(loginTile!.toggleOn)
    }

    func testStateSurvivesRestartFromSystemRegistration() {
        makeModel()
        openSettingsAndExecuteTile()
        // A fresh model over the same registration, as after an app restart.
        model = AppModel(backend: backend, notifier: FakeNotifier(),
                         preferences: InMemoryPreferences(), clipboard: RecordingClipboard(),
                         loginItem: loginFake)
        model.openSettings()
        XCTAssertTrue(loginTile!.toggleOn)
    }

    func testExternalChangeReflectedOnPanelShowAndSettingsEntry() {
        makeModel()
        loginFake.state = .enabled // enabled outside the app
        model.resetToRoot() // panel show refreshes
        model.openSettings()
        XCTAssertTrue(loginTile!.toggleOn)
        loginFake.state = .notRegistered // disabled in System Settings > Login Items
        model.resetToRoot()
        model.openSettings()
        XCTAssertFalse(loginTile!.toggleOn)
    }

    func testExternalChangeReflectedOnSnapshotRefresh() {
        makeModel()
        model.openSettings()
        loginFake.state = .enabled
        backend.emit() // the periodic sync refreshes the displayed state
        XCTAssertTrue(loginTile!.toggleOn)
    }

    func testQueryFiltersStartupTile() {
        makeModel()
        model.openSettings()
        model.query = "login"
        XCTAssertEqual(model.visibleTiles.map(\.id), ["start-at-login"])
        model.query = "auth"
        XCTAssertEqual(model.visibleTiles.map(\.id), ["setting-authRequired"])
    }

    // MARK: Approval flow

    private func makeModelNeedingApproval() {
        makeModel()
        loginFake.stateAfterRegister = .requiresApproval
        openSettingsAndExecuteTile()
    }

    func testApprovalNeededShowsDialogAndKeepsToggleOff() {
        makeModelNeedingApproval()
        XCTAssertEqual(model.pendingConfirmation?.kind, .blockedLoginItem)
        XCTAssertEqual(model.confirmationFocus, .confirm)
        XCTAssertEqual(model.pendingConfirmation?.confirmLabel, "Open Settings")
        XCTAssertFalse(loginTile!.toggleOn)
        let tile = model.confirmationTile
        XCTAssertEqual(tile?.title, "Login item needs approval")
        XCTAssertTrue(tile?.subtitle.contains("Login Items") == true)
        XCTAssertEqual(tile?.accent, .danger)
    }

    func testOpenSettingsOpensLoginItemsOnceAndLeavesToggleOff() {
        makeModelNeedingApproval()
        model.activateConfirmationFocus()
        XCTAssertEqual(loginFake.settingsOpened, 1)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.currentScreen, .settings)
        XCTAssertFalse(loginTile!.toggleOn)
        XCTAssertTrue(backend.calls.isEmpty, "never touches the ZeroTier service")
    }

    func testConfirmPendingAlsoOpensLoginItems() {
        makeModelNeedingApproval()
        model.confirmPending()
        XCTAssertEqual(loginFake.settingsOpened, 1)
    }

    func testApprovalDismissalsCancelWithoutOpening() {
        makeModelNeedingApproval()
        model.moveConfirmationFocus(-1)
        model.activateConfirmationFocus() // Enter on Cancel
        XCTAssertNil(model.pendingConfirmation)
        openSettingsAndExecuteTile()
        model.cancelConfirmation() // Esc / Backspace / scrim click
        XCTAssertNil(model.pendingConfirmation)
        openSettingsAndExecuteTile()
        model.query = "x" // typing cancels
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(loginFake.settingsOpened, 0)
        XCTAssertFalse(model.isLoginItemEnabled)
    }

    func testEnablingAfterApprovalWorksWithoutDialog() {
        makeModelNeedingApproval()
        model.cancelConfirmation()
        loginFake.stateAfterRegister = .enabled // the user approved myZT in System Settings
        model.execute(loginTile!)
        XCTAssertTrue(loginTile!.toggleOn)
        XCTAssertNil(model.pendingConfirmation)
    }

    func testApprovalFallsBackToToastWhenJoinDialogIsOpen() {
        makeModel()
        loginFake.stateAfterRegister = .requiresApproval
        model.openJoinDialog()
        model.toggleLoginItem()
        XCTAssertNotNil(model.joinDialog, "the user's dialog is untouched")
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertTrue(model.toast?.contains("approval") == true)
    }

    func testApprovalFallsBackToToastWhenAnotherConfirmationIsOpen() {
        makeModel()
        loginFake.stateAfterRegister = .requiresApproval
        var snap = ServiceSnapshot()
        snap.online = true
        snap.checked = true
        snap.state.networks = [ZTNetwork(json: [
            "id": "8286ac0e4c123456", "name": "home-lab", "status": "OK",
        ])!]
        backend.snapshot = snap
        backend.emit()
        model.push(.network(id: "8286ac0e4c123456"))
        model.execute(model.visibleTiles.first { $0.id == "disconnect-8286ac0e4c123456" }!)
        model.toggleLoginItem()
        XCTAssertEqual(model.pendingConfirmation?.kind, .disconnect(id: "8286ac0e4c123456"),
                       "the disconnect dialog is untouched")
        XCTAssertTrue(model.toast?.contains("approval") == true)
    }

    // MARK: Failures and unavailable

    func testRegisterFailureKeepsToggleOffWithToast() {
        makeModel()
        loginFake.registerError = NSError(domain: "test", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: "refused"])
        openSettingsAndExecuteTile()
        XCTAssertFalse(loginTile!.toggleOn)
        XCTAssertTrue(model.toast?.contains("Could not enable Start at Login") == true)
        XCTAssertNil(model.pendingConfirmation)
    }

    func testUnregisterFailureKeepsRealStateWithToast() {
        makeModel()
        openSettingsAndExecuteTile() // enabled
        loginFake.unregisterError = NSError(domain: "test", code: 2,
                                            userInfo: [NSLocalizedDescriptionKey: "refused"])
        model.execute(loginTile!)
        XCTAssertTrue(loginTile!.toggleOn, "still registered: the toggle keeps the real state")
        XCTAssertTrue(model.toast?.contains("Could not disable Start at Login") == true)
    }

    func testUnavailableOutsideBundleShowsToastAndNeverRegisters() {
        makeModel()
        loginFake.state = .unavailable
        openSettingsAndExecuteTile()
        XCTAssertEqual(loginFake.registerCalls, 0)
        XCTAssertFalse(loginTile!.toggleOn)
        XCTAssertTrue(model.toast?.contains("app bundle") == true)
        XCTAssertNil(model.pendingConfirmation)
    }
}
