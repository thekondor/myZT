// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

/// Shortcuts automation entry points: semantics, idempotence and the absence of UI side effects.
@MainActor
final class ShortcutsAutomationTests: XCTestCase {
    var backend: FakeBackend!
    var notifier: FakeNotifier!
    var model: AppModel!

    override func setUp() {
        super.setUp()
        backend = FakeBackend()
        notifier = FakeNotifier()
        model = AppModel(backend: backend, notifier: notifier, preferences: InMemoryPreferences(),
                         clipboard: RecordingClipboard())
        model.panelVisible = true
        AutomationBridge.model = model
    }

    override func tearDown() {
        AutomationBridge.model = nil
        super.tearDown()
    }

    private func seed(networks: [ZTNetwork] = [], saved: [SavedNetwork] = []) {
        var snap = ServiceSnapshot()
        snap.online = true
        snap.state.status = ZTStatus(json: ["address": "8ac7230489", "version": "1.14.0"])
        snap.state.networks = networks
        snap.savedNetworks = saved
        backend.snapshot = snap
        backend.emit()
    }

    private func network(id: String = "8286ac0e4c123456", status: String = "OK") -> ZTNetwork {
        ZTNetwork(json: [
            "id": id, "name": "home-lab", "status": status, "type": "PRIVATE",
            "mac": "aa:bb:cc:dd:ee:ff", "portDeviceName": "zt0",
            "allowManaged": true, "allowDefault": true,
        ])!
    }

    // MARK: Connect

    func testConnectSavedReconnectsWithStoredSettings() {
        let settings = "{\"allowManaged\":true,\"allowDefault\":true}"
        seed(saved: [SavedNetwork(id: "8286ac0e4c123456", name: "home-lab", settings: settings)])
        XCTAssertTrue(model.automationConnect(id: "8286ac0e4c123456"))
        XCTAssertEqual(backend.calls, ["reconnect:8286ac0e4c123456"])
        XCTAssertEqual(backend.reconnects.first?.settings, settings)
        XCTAssertTrue(model.joiningIDs.contains("8286ac0e4c123456"))
    }

    func testConnectUnknownIDJoinsFresh() {
        seed()
        XCTAssertTrue(model.automationConnect(id: "1234567890abcdef"))
        XCTAssertEqual(backend.calls, ["join:1234567890abcdef"])
        XCTAssertTrue(model.joiningIDs.contains("1234567890abcdef"))
    }

    func testConnectAlreadyJoinedIsSilentNoOp() {
        seed(networks: [network()])
        XCTAssertTrue(model.automationConnect(id: "8286ac0e4c123456"))
        XCTAssertEqual(backend.calls, [])
        XCTAssertTrue(model.joiningIDs.isEmpty)
        XCTAssertNil(model.toast)
        XCTAssertEqual(notifier.posts.count, 0)
    }

    func testConnectWhileJoiningIsSilentNoOp() {
        seed()
        model.automationConnect(id: "1234567890abcdef")
        model.automationConnect(id: "1234567890abcdef")
        XCTAssertEqual(backend.calls, ["join:1234567890abcdef"])
    }

    func testConnectUppercaseIDIsNormalized() {
        seed()
        XCTAssertTrue(model.automationConnect(id: "1234567890ABCDEF"))
        XCTAssertEqual(backend.calls, ["join:1234567890abcdef"])
    }

    func testConnectInvalidIDRejectedWithoutRequest() {
        seed()
        for bad in ["", "1234567890abcde", "1234567890abcdef0", "1234567890abcdeg", "zzzz567890abcdef"] {
            XCTAssertFalse(model.automationConnect(id: bad), "accepted \(bad)")
        }
        XCTAssertEqual(backend.calls, [])
        XCTAssertTrue(model.joiningIDs.isEmpty)
    }

    // MARK: Disconnect

    func testDisconnectJoinedRunsWithoutConfirmationOrNavigation() {
        seed(networks: [network()])
        model.push(.network(id: "8286ac0e4c123456"))
        let stack = model.stack
        XCTAssertTrue(model.automationDisconnect(id: "8286ac0e4c123456"))
        XCTAssertEqual(backend.calls, ["disconnect:8286ac0e4c123456"])
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.stack, stack)
    }

    func testDisconnectWhileJoiningWorks() {
        seed()
        model.automationConnect(id: "1234567890abcdef")
        XCTAssertTrue(model.automationDisconnect(id: "1234567890abcdef"))
        XCTAssertEqual(backend.calls, ["join:1234567890abcdef", "disconnect:1234567890abcdef"])
    }

    func testDisconnectNotJoinedIsSilentNoOpAndKeepsSaved() {
        let saved = SavedNetwork(id: "8286ac0e4c123456", name: "home-lab", settings: "{}")
        seed(saved: [saved])
        XCTAssertTrue(model.automationDisconnect(id: "8286ac0e4c123456"))
        XCTAssertTrue(model.automationDisconnect(id: "1234567890abcdef"))
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(model.snapshot.savedNetworks, [saved])
        XCTAssertNil(model.toast)
        XCTAssertEqual(notifier.posts.count, 0)
    }

    func testDisconnectInvalidIDRejected() {
        seed(networks: [network()])
        XCTAssertFalse(model.automationDisconnect(id: "8286ac0e4c12345"))
        XCTAssertEqual(backend.calls, [])
    }

    // MARK: No UI side effects

    func testAutomationLeavesViewQuerySelectionAndVisibilityUntouched() {
        seed(networks: [network()], saved: [SavedNetwork(id: "1234567890abcdef", name: "old", settings: "{}")])
        model.push(.network(id: "8286ac0e4c123456"))
        model.query = "home"
        let selection = model.selectedIndex
        let stack = model.stack
        model.automationConnect(id: "1234567890abcdef")
        model.automationDisconnect(id: "8286ac0e4c123456")
        XCTAssertEqual(model.stack, stack)
        XCTAssertEqual(model.query, "home")
        XCTAssertEqual(model.selectedIndex, selection)
        XCTAssertNil(model.zoomedTileID)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertNil(model.joinDialog)
        XCTAssertTrue(model.panelVisible)
        XCTAssertFalse(model.connectingOverlay)
    }

    func testHiddenPanelStaysHiddenAndQuiet() {
        model.panelVisible = false
        seed(networks: [network()])
        model.automationDisconnect(id: "8286ac0e4c123456")
        XCTAssertFalse(model.panelVisible)
        XCTAssertNil(model.toast)
        XCTAssertEqual(notifier.posts.count, 0)
    }

    // MARK: Opt-in panel activation

    func testSettingOffNeverShowsPanel() {
        model.panelVisible = false
        var shows = 0
        model.requestShow = { shows += 1 }
        seed(networks: [network()])
        model.automationConnect(id: "1234567890abcdef")
        model.automationDisconnect(id: "8286ac0e4c123456")
        XCTAssertEqual(shows, 0)
        XCTAssertFalse(model.panelVisible)
    }

    func testSettingOnShowsHiddenPanel() {
        model.panelVisible = false
        model.toggleAutomationPanel()
        var shows = 0
        model.requestShow = { shows += 1 }
        seed(networks: [network()])
        XCTAssertTrue(model.automationDisconnect(id: "8286ac0e4c123456"))
        XCTAssertEqual(shows, 1)
    }

    func testSettingOnNoOpAlsoShows() {
        model.panelVisible = false
        model.toggleAutomationPanel()
        var shows = 0
        model.requestShow = { shows += 1 }
        seed(networks: [network()])
        XCTAssertTrue(model.automationConnect(id: "8286ac0e4c123456")) // already joined
        XCTAssertTrue(model.automationDisconnect(id: "1234567890abcdef")) // not joined
        XCTAssertEqual(shows, 2)
        XCTAssertEqual(backend.calls, [])
    }

    func testSettingOnVisiblePanelKeepsViewAndIsNotReshown() {
        model.toggleAutomationPanel()
        var shows = 0
        model.requestShow = { shows += 1 }
        seed(networks: [network()])
        model.push(.network(id: "8286ac0e4c123456"))
        model.query = "home"
        let stack = model.stack
        let selection = model.selectedIndex
        model.automationDisconnect(id: "8286ac0e4c123456")
        XCTAssertEqual(shows, 0)
        XCTAssertEqual(model.stack, stack)
        XCTAssertEqual(model.query, "home")
        XCTAssertEqual(model.selectedIndex, selection)
    }

    func testInvalidIDDoesNotShowEvenWhenOn() {
        model.panelVisible = false
        model.toggleAutomationPanel()
        var shows = 0
        model.requestShow = { shows += 1 }
        seed()
        XCTAssertFalse(model.automationConnect(id: "nothexid"))
        XCTAssertFalse(model.automationDisconnect(id: ""))
        XCTAssertEqual(shows, 0)
    }

    func testPickerQueriesNeverShowEvenWhenOn() async throws {
        model.panelVisible = false
        model.toggleAutomationPanel()
        var shows = 0
        model.requestShow = { shows += 1 }
        seed(networks: [network()])
        _ = try await ZTNetworkQuery().allEntities()
        _ = try await ZTNetworkQuery().entities(for: ["8286ac0e4c123456"])
        XCTAssertEqual(shows, 0)
        XCTAssertFalse(model.panelVisible)
    }

    // MARK: Picker query

    func testPickerListsJoinedAndSavedNetworkOnceWithLiveName() async throws {
        seed(networks: [network()],
             saved: [SavedNetwork(id: "8286ac0e4c123456", name: "stale-name", settings: "{}")])
        let entities = try await ZTNetworkQuery().allEntities()
        XCTAssertEqual(entities.count, 1)
        XCTAssertEqual(entities.first?.id, "8286ac0e4c123456")
        XCTAssertEqual(entities.first?.name, "home-lab")
    }

    func testPickerListsDisjointJoinedAndSavedNetworks() async throws {
        seed(networks: [network()],
             saved: [SavedNetwork(id: "1234567890abcdef", name: "old", settings: "{}")])
        let entities = try await ZTNetworkQuery().allEntities()
        XCTAssertEqual(entities.map(\.id), ["8286ac0e4c123456", "1234567890abcdef"])
        XCTAssertEqual(entities.map(\.name), ["home-lab", "old"])
    }

    func testPickerSuggestedMatchesAllEntities() async throws {
        seed(networks: [network()],
             saved: [SavedNetwork(id: "8286ac0e4c123456", name: "stale-name", settings: "{}"),
                     SavedNetwork(id: "1234567890abcdef", name: "old", settings: "{}")])
        let all = try await ZTNetworkQuery().allEntities()
        let suggested = try await ZTNetworkQuery().suggestedEntities()
        XCTAssertEqual(all.map(\.id), suggested.map(\.id))
        XCTAssertEqual(all.map(\.name), suggested.map(\.name))
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }
}
