// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

/// The Automation "Show Panel" setting: default off, plain flip, persistence, Settings surface.
@MainActor
final class AutomationPanelSettingTests: XCTestCase {
    var backend: FakeBackend!
    var notifier: FakeNotifier!
    var preferences: InMemoryPreferences!
    var model: AppModel!

    override func setUp() {
        super.setUp()
        backend = FakeBackend()
        notifier = FakeNotifier()
        preferences = InMemoryPreferences()
        model = AppModel(backend: backend, notifier: notifier, preferences: preferences,
                         clipboard: RecordingClipboard())
        model.panelVisible = true
    }

    private func makeModel() -> AppModel {
        AppModel(backend: backend, notifier: notifier, preferences: preferences,
                 clipboard: RecordingClipboard())
    }

    func testFreshStoreReadsOff() {
        XCTAssertFalse(model.isAutomationPanelEnabled)
    }

    func testFlipPersistsThroughTheSameStore() {
        model.toggleAutomationPanel()
        XCTAssertTrue(model.isAutomationPanelEnabled)
        XCTAssertTrue(preferences.bool(forKey: AppModel.automationPanelKey))
        XCTAssertTrue(makeModel().isAutomationPanelEnabled)
        model.toggleAutomationPanel()
        XCTAssertFalse(makeModel().isAutomationPanelEnabled)
    }

    func testFlipRequestsNoPermissionAndOpensNoDialog() {
        model.toggleAutomationPanel()
        model.toggleAutomationPanel()
        XCTAssertEqual(notifier.requests, 0)
        XCTAssertEqual(notifier.posts.count, 0)
        XCTAssertEqual(notifier.settingsOpened, 0)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertNil(model.toast)
    }

    func testSettingsShowsAutomationSectionWithToggle() {
        model.openSettings()
        XCTAssertEqual(model.visibleSections.map(\.label), ["STARTUP", "AUTOMATION", "NOTIFICATIONS"])
        let tile = model.visibleTiles.first { $0.kind == .automationPanel }
        XCTAssertEqual(tile?.id, "setting-automation-panel")
        XCTAssertEqual(tile?.title, "Show Panel")
        XCTAssertEqual(tile?.toggleOn, false)
        XCTAssertEqual(tile?.isToggle, true)
    }

    func testExecuteFlipsTheToggle() throws {
        model.openSettings()
        let tile = try XCTUnwrap(model.visibleTiles.first { $0.kind == .automationPanel })
        model.execute(tile)
        XCTAssertTrue(model.isAutomationPanelEnabled)
        let flipped = try XCTUnwrap(model.visibleTiles.first { $0.kind == .automationPanel })
        XCTAssertEqual(flipped.toggleOn, true)
        model.execute(flipped)
        XCTAssertFalse(model.isAutomationPanelEnabled)
    }

    func testQueryFiltersTheAutomationTile() {
        model.openSettings()
        model.query = "shortcuts"
        XCTAssertEqual(model.visibleTiles.map(\.id), ["setting-automation-panel"])
        model.query = "auth"
        XCTAssertFalse(model.visibleTiles.contains { $0.kind == .automationPanel })
    }
}
