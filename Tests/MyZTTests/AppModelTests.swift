// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

@MainActor
final class FakeBackend: ServiceBackend {
    var onSnapshot: ((ServiceSnapshot) -> Void)?
    var snapshot = ServiceSnapshot()
    var calls: [String] = []
    var reconnects: [SavedNetwork] = []
    var applyToggles = true

    func start() {}

    func emit() {
        onSnapshot?(snapshot)
    }

    func join(_ id: String) {
        calls.append("join:\(id)")
    }

    func toggle(_ nwid: String, field: ToggleField, value: Bool) {
        calls.append("toggle:\(nwid).\(field.rawValue)=\(value)")
        snapshot.mutationGeneration += 1
        if applyToggles, let index = snapshot.state.networks.firstIndex(where: { $0.id == nwid }) {
            switch field {
            case .allowManaged: snapshot.state.networks[index].allowManaged = value
            case .allowGlobal: snapshot.state.networks[index].allowGlobal = value
            case .allowDefault: snapshot.state.networks[index].allowDefault = value
            case .allowDNS: snapshot.state.networks[index].allowDNS = value
            }
        }
        emit()
    }

    func disconnect(_ nwid: String) {
        calls.append("disconnect:\(nwid)")
        if let nw = snapshot.state.networks.first(where: { $0.id == nwid }) {
            snapshot.savedNetworks.append(SavedNetwork(id: nw.id, name: nw.name, settings: nw.rawJSON))
            snapshot.state.networks.removeAll { $0.id == nwid }
        }
        snapshot.mutationGeneration += 1
        emit()
    }

    func reconnect(_ saved: SavedNetwork) {
        calls.append("reconnect:\(saved.id)")
        reconnects.append(saved)
    }

    func forget(_ id: String) {
        calls.append("forget:\(id)")
        snapshot.savedNetworks.removeAll { $0.id == id }
        emit()
    }
}

final class FakeNotifier: Notifier {
    var posts: [(title: String, body: String)] = []
    var state: NotificationAuthorization = .granted
    var requests = 0
    var settingsOpened = 0
    /// Answer to the permission prompt when the state is `.notDetermined`.
    var promptAllows = true

    func post(title: String, body: String) {
        posts.append((title, body))
    }

    func openSystemNotificationSettings() { settingsOpened += 1 }

    func authorizationState() async -> NotificationAuthorization { state }

    func requestAuthorization() async -> Bool {
        requests += 1
        if state == .notDetermined { state = promptAllows ? .granted : .denied }
        return state == .granted
    }
}

@MainActor
final class AppModelTests: XCTestCase {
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
        model.panelVisible = true // most behavior here is the visible panel; hidden-panel tests flip it
    }

    private func seed(_ snap: ServiceSnapshot) {
        backend.snapshot = snap
        backend.emit()
    }

    private func onlineSnapshot(
        networks: [ZTNetwork] = [], saved: [SavedNetwork] = []
    ) -> ServiceSnapshot {
        var snap = ServiceSnapshot()
        snap.online = true
        snap.state.status = ZTStatus(json: ["address": "8ac7230489", "version": "1.14.0"])
        snap.state.networks = networks
        snap.savedNetworks = saved
        return snap
    }

    private func network(
        id: String = "8286ac0e4c123456", status: String = "OK", allowDNS: Bool = false,
        authURL: String = ""
    ) -> ZTNetwork {
        ZTNetwork(json: [
            "id": id, "name": "home-lab", "status": status, "type": "PRIVATE",
            "mac": "aa:bb:cc:dd:ee:ff", "portDeviceName": "zt0",
            "allowManaged": true, "allowDNS": allowDNS,
            "assignedAddresses": ["10.147.19.2/24"],
            "routes": [["target": "10.0.0.0/8", "via": "10.147.19.1"],
                       ["target": "192.168.0.0/16"]],
            "dns": ["domain": "lab.zt"],
            "authenticationURL": authURL,
        ])!
    }

    // MARK: Navigation (4.3)

    func testNavigationStackAndBreadcrumb() {
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertEqual(model.breadcrumb, ["myZT"])
        model.push(.network(id: "8286ac0e4c123456"))
        model.push(.addresses(id: "8286ac0e4c123456"))
        XCTAssertEqual(model.breadcrumb, ["myZT", "home-lab", "Managed Addresses"])
        model.pop()
        XCTAssertEqual(model.currentScreen, .network(id: "8286ac0e4c123456"))
        model.pop()
        XCTAssertEqual(model.currentScreen, .root)
        model.pop()
        XCTAssertEqual(model.currentScreen, .root, "pop at root is a no-op")
    }

    func testEscapeSemantics() {
        var hideCalls = 0
        model.requestHide = { hideCalls += 1 }
        model.escape()
        XCTAssertEqual(hideCalls, 1, "esc at root hides panel")
        model.push(.about)
        model.escape()
        XCTAssertEqual(hideCalls, 1, "esc in drill-down goes up, not hide")
        XCTAssertEqual(model.currentScreen, .root)
    }

    func testBackspaceOnEmptyGoesUp() {
        model.push(.about)
        model.query = "x"
        model.backspaceOnEmpty()
        XCTAssertEqual(model.currentScreen, .about, "backspace with query does not navigate")
        model.query = ""
        model.backspaceOnEmpty()
        XCTAssertEqual(model.currentScreen, .root)
    }

    func testShowResetsToRoot() {
        model.push(.about)
        model.query = "abc"
        model.resetToRoot()
        XCTAssertEqual(model.currentScreen, .root)
        XCTAssertEqual(model.query, "")
    }

    // MARK: Root inventory and filtering (5.2)

    func testRootInventoryCoversTrayScope() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        let ids = model.visibleTiles.map(\.id)
        XCTAssertTrue(ids.contains("my-address"))
        XCTAssertTrue(ids.contains("join-prompt"))
        XCTAssertTrue(ids.contains("about"))
        XCTAssertTrue(ids.contains("quit"))
        XCTAssertTrue(ids.contains("net-8286ac0e4c123456"))
        XCTAssertTrue(ids.contains("saved-17d7a0472eabcdef"))
        XCTAssertTrue(model.pinnedTiles.allSatisfy(\.pinned))
        let statusSection = model.visibleSections.first { $0.id == "status" }
        XCTAssertEqual(statusSection?.tiles.map(\.id), ["my-address"],
                       "My Address copy tile lives in the root status section")
    }

    func testDisconnectedTileCarriesNetworkLabel() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        let tile = model.visibleTiles.first { $0.id == "saved-17d7a0472eabcdef" }
        XCTAssertEqual(tile?.title, "Network corp-net")
        XCTAssertEqual(tile?.subtitle, "17d7a0472eabcdef  ·  Disconnected")
        XCTAssertEqual(tile?.symbol, "arrow.uturn.forward.circle")
        XCTAssertEqual(tile?.monoTitleSuffix, true)
    }

    func testDisconnectedTileWithoutNameUsesID() {
        seed(onlineSnapshot(saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "", settings: "{}")]))
        let tile = model.visibleTiles.first { $0.id == "saved-17d7a0472eabcdef" }
        XCTAssertEqual(tile?.title, "Network 17d7a0472eabcdef")
    }

    func testQueryNeverRemovesPinnedNetworks() {
        seed(onlineSnapshot(networks: [network(), network(id: "17d7a0472eabcdef")]))
        model.query = "zzzznothing"
        XCTAssertEqual(model.pinnedTiles.count, 2, "pinned networks survive any query")
        XCTAssertTrue(model.actionTiles.isEmpty, "non-matching actions hidden")
    }

    func testMatchingNetworkReordersFirst() {
        let a = network(id: "8286ac0e4c123456")
        var b = network(id: "17d7a0472eabcdef")
        b.name = "corp-net"
        seed(onlineSnapshot(networks: [a, b]))
        model.query = "corp"
        XCTAssertEqual(model.pinnedTiles.first?.id, "net-17d7a0472eabcdef")
    }

    func testFuzzyFilterLeavesMatchingActions() {
        seed(onlineSnapshot(networks: [network()]))
        model.query = "jnn"
        XCTAssertTrue(model.actionTiles.contains { $0.id == "join-prompt" })
        XCTAssertFalse(model.actionTiles.contains { $0.id == "about" })
    }

    func testQuerySelectsBestActionMatchNotPinnedNetwork() {
        seed(onlineSnapshot(networks: [network()]))
        model.query = "jnn"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "join-prompt",
                       "best fuzzy match is selected even with pinned networks present")
        model.query = "8286-AC0E-4C12-3456"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].kind, .join(id: "8286ac0e4c123456"))
    }

    func testQuerySelectsMatchingStatusTileOverPinnedNetwork() {
        seed(onlineSnapshot(networks: [network()]))
        model.query = "my address"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "my-address")
    }

    func testQueryWithNoMatchFallsBackToFirstEnabledTile() {
        seed(onlineSnapshot(networks: [network()]))
        model.query = "zzzzqq"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "net-8286ac0e4c123456")
    }

    func testPopToDepthResetsStateAndIgnoresInvalidDepth() {
        seed(onlineSnapshot(networks: [network()]))
        let id = "8286ac0e4c123456"
        model.push(.network(id: id))
        model.push(.addresses(id: id))
        model.popTo(depth: 2)
        XCTAssertEqual(model.stack.count, 3, "current level is a no-op")
        model.popTo(depth: 5)
        XCTAssertEqual(model.stack.count, 3, "out of range is a no-op")
        model.popTo(depth: 1)
        XCTAssertEqual(model.currentScreen, .network(id: id))
        model.push(.addresses(id: id))
        model.zoomedTileID = model.visibleTiles.first?.id
        model.popTo(depth: 0)
        XCTAssertEqual(model.currentScreen, .root)
        XCTAssertEqual(model.query, "")
        XCTAssertNil(model.zoomedTileID)
        XCTAssertNil(model.pendingConfirmation)
    }

    // MARK: Join-by-typing (5.3)

    func testJoinTileMaterializesForCompleteID() {
        seed(onlineSnapshot())
        model.query = "8286-AC0E-4C12-3456"
        guard case .join(let id)? = model.actionTiles.first?.kind else {
            return XCTFail("expected Join tile first")
        }
        XCTAssertEqual(id, "8286ac0e4c123456")
        model.executeSelected()
        XCTAssertEqual(backend.calls, ["join:8286ac0e4c123456"])
        XCTAssertTrue(model.joiningIDs.contains("8286ac0e4c123456"))
        XCTAssertTrue(model.pinnedTiles.contains { $0.id == "joining-8286ac0e4c123456" })
    }

    // MARK: Join dialog

    private func joinPromptTile() -> Tile {
        model.visibleTiles.first { $0.id == "join-prompt" }!
    }

    func testJoinPromptOpensDialogWithoutJoining() {
        seed(onlineSnapshot())
        model.query = "jnn"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "join-prompt")
        model.executeSelected()
        XCTAssertEqual(model.joinDialog, JoinDialog())
        XCTAssertTrue(model.query.isEmpty)
        XCTAssertTrue(backend.calls.isEmpty)
    }

    func testJoinDialogSanitizesInput() {
        seed(onlineSnapshot())
        model.execute(joinPromptTile())
        model.setJoinInput("8286-AC0E-4C12-3456")
        XCTAssertEqual(model.joinDialog?.input, "8286ac0e4c123456")
        XCTAssertEqual(model.joinDialog?.isValid, true)
        model.setJoinInput("8286ac0e4c123456zzz99")
        XCTAssertEqual(model.joinDialog?.input, "8286ac0e4c123456")
    }

    func testJoinDialogIncompleteIDSendsNothing() {
        seed(onlineSnapshot())
        model.execute(joinPromptTile())
        model.setJoinInput("8286ac0e4c12345")
        XCTAssertEqual(model.joinDialog?.isValid, false)
        model.submitJoinDialog()
        XCTAssertNotNil(model.joinDialog)
        XCTAssertTrue(backend.calls.isEmpty)
    }

    func testJoinDialogSubmitJoinsOnce() {
        seed(onlineSnapshot())
        model.execute(joinPromptTile())
        model.setJoinInput("8286-AC0E-4C12-3456")
        model.submitJoinDialog()
        model.submitJoinDialog()
        XCTAssertNil(model.joinDialog)
        XCTAssertEqual(backend.calls, ["join:8286ac0e4c123456"])
        XCTAssertTrue(model.joiningIDs.contains("8286ac0e4c123456"))
        XCTAssertTrue(model.pinnedTiles.contains { $0.id == "joining-8286ac0e4c123456" })
    }

    func testJoinDialogAlreadyJoinedKeepsDialogOpen() {
        seed(onlineSnapshot(networks: [network()]))
        model.execute(joinPromptTile())
        model.setJoinInput(network().id)
        model.submitJoinDialog()
        XCTAssertEqual(model.joinDialog?.message, "Already joined")
        XCTAssertTrue(backend.calls.isEmpty)
        model.setJoinInput(String(network().id.dropLast()))
        XCTAssertNil(model.joinDialog?.message)
    }

    func testJoinDialogCancelIsSideEffectFree() {
        seed(onlineSnapshot())
        model.execute(joinPromptTile())
        model.setJoinInput("8286ac0e4c123456")
        model.cancelJoinDialog()
        XCTAssertNil(model.joinDialog)
        XCTAssertTrue(backend.calls.isEmpty)
        XCTAssertTrue(model.joiningIDs.isEmpty)
        XCTAssertEqual(model.currentScreen, .root)
    }

    func testJoinDialogClearedByNavigationAndReset() {
        seed(onlineSnapshot())
        model.execute(joinPromptTile())
        model.resetToRoot()
        XCTAssertNil(model.joinDialog)
        model.execute(joinPromptTile())
        model.push(.about)
        XCTAssertNil(model.joinDialog)
    }

    func testJoiningTileClearsWhenServiceListsNetwork() {
        seed(onlineSnapshot())
        model.query = "8286ac0e4c123456"
        model.executeSelected()
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertTrue(model.joiningIDs.isEmpty)
        XCTAssertFalse(model.visibleTiles.contains { $0.id == "joining-8286ac0e4c123456" })
    }

    func testIncompleteIDOffersNoJoinTile() {
        seed(onlineSnapshot())
        model.query = "8286ac0e4c12345"
        XCTAssertFalse(model.visibleTiles.contains { if case .join = $0.kind { return true }; return false })
    }

    // MARK: Connecting state

    func testConnectingFlagsForJoiningAndStatuses() {
        seed(onlineSnapshot())
        model.query = "8286ac0e4c123456"
        model.executeSelected()
        XCTAssertEqual(model.visibleTiles.first { $0.id == "joining-8286ac0e4c123456" }?.connecting, true,
                       "pre-listing joining placeholder is connecting")

        seed(onlineSnapshot(networks: [network(status: "REQUESTING_CONFIGURATION")]))
        XCTAssertEqual(model.visibleTiles.first { $0.id == "net-8286ac0e4c123456" }?.connecting, true)

        for status in ["OK", "ACCESS_DENIED", "NOT_FOUND", "AUTHENTICATION_REQUIRED", "PORT_ERROR"] {
            seed(onlineSnapshot(networks: [network(status: status)]))
            XCTAssertEqual(model.visibleTiles.first { $0.id == "net-8286ac0e4c123456" }?.connecting, false,
                           "\(status) is not a connecting state")
        }
    }

    // MARK: Connecting submenu lockout and overlay

    func testConnectingSubmenuLocksActionAndCopyTiles() {
        seed(onlineSnapshot(networks: [network(status: "REQUESTING_CONFIGURATION")]))
        model.push(.network(id: "8286ac0e4c123456"))
        let tiles = model.visibleTiles
        for tile in tiles where (tile.role == .action || tile.kind.isCopy) && tile.id != "disconnect-8286ac0e4c123456" {
            XCTAssertTrue(tile.disabled, "\(tile.id) must be disabled while connecting")
            XCTAssertTrue(tile.connecting, "\(tile.id) must pulse while connecting")
        }
        XCTAssertTrue(tiles.contains { $0.id == "status-8286ac0e4c123456" && !$0.disabled },
                      "read-only info tiles stay readable")
        let dns = tiles.first { $0.id == "toggle-8286ac0e4c123456.allowDNS" }!
        model.execute(dns)
        XCTAssertTrue(backend.calls.isEmpty, "disabled toggle cannot execute")

        var visited: [String] = []
        while true {
            let tile = model.visibleTiles[model.selectedIndex]
            XCTAssertFalse(tile.disabled, "selection never lands on a disabled tile")
            visited.append(tile.id)
            let before = model.selectedIndex
            model.moveSelection(1)
            if model.selectedIndex == before { break }
        }
        XCTAssertFalse(visited.contains("copy-id-8286ac0e4c123456"))
        XCTAssertTrue(visited.contains("status-8286ac0e4c123456"))
        XCTAssertFalse(visited.contains("eth-8286ac0e4c123456"), "copy tiles lock while connecting")
        XCTAssertFalse(visited.contains("dev-8286ac0e4c123456"), "copy tiles lock while connecting")

        seed(onlineSnapshot(networks: [network()]))
        XCTAssertTrue(model.visibleTiles.allSatisfy { !$0.disabled && !$0.connecting },
                      "tiles unlock and stop pulsing when OK")
    }

    func testDisconnectStaysLiveWhileConnecting() {
        let id = "8286ac0e4c123456"
        seed(onlineSnapshot(networks: [network(status: "REQUESTING_CONFIGURATION")]))
        model.push(.network(id: id))
        let disconnect = model.visibleTiles.first { $0.id == "disconnect-\(id)" }!
        XCTAssertFalse(disconnect.disabled)
        XCTAssertFalse(disconnect.connecting, "no pulse on the live Disconnect tile")

        // The only selectable action by default; every other action is skipped.
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "disconnect-\(id)")

        // Activating asks first and sends nothing.
        model.executeSelected()
        XCTAssertNotNil(model.pendingConfirmation)
        XCTAssertTrue(backend.calls.isEmpty)

        // Cancel leaves the attempt running.
        model.cancelConfirmation()
        XCTAssertTrue(backend.calls.isEmpty)
        XCTAssertNotNil(model.network(id))

        // Confirm abandons it and returns to the root.
        model.executeSelected()
        model.confirmPending()
        XCTAssertEqual(backend.calls, ["disconnect:\(id)"])
        XCTAssertEqual(model.currentScreen, .root)
        XCTAssertNil(model.network(id))
        XCTAssertNotNil(model.savedNetwork(id), "settings are kept for reconnect")
    }

    func testOtherActionsStayLockedWhileDisconnectIsLive() {
        let id = "8286ac0e4c123456"
        seed(onlineSnapshot(networks: [network(status: "REQUESTING_CONFIGURATION")]))
        model.push(.network(id: id))
        for tile in model.visibleTiles where tile.isToggle || tile.kind.isCopy {
            XCTAssertTrue(tile.disabled && tile.connecting, "\(tile.id) stays locked")
        }
    }

    func testConnectingOverlayLifecycle() {
        seed(onlineSnapshot(networks: [network(status: "REQUESTING_CONFIGURATION")]))
        model.push(.network(id: "8286ac0e4c123456"))
        XCTAssertTrue(model.connectingOverlay, "overlay shows on submenu entry")
        XCTAssertEqual(model.connectingOverlayTile?.title, "Establishing connection…")
        model.dismissConnectingOverlay()
        XCTAssertFalse(model.connectingOverlay)
        XCTAssertNil(model.connectingOverlayTile)
        XCTAssertEqual(model.currentScreen, .network(id: "8286ac0e4c123456"),
                       "dismiss does not navigate")

        model.pop()
        model.push(.network(id: "8286ac0e4c123456"))
        XCTAssertTrue(model.connectingOverlay, "re-entry re-shows the overlay")
        model.push(.addresses(id: "8286ac0e4c123456"))
        XCTAssertFalse(model.connectingOverlay, "push clears the overlay")
        model.pop()
        model.pop()
        model.push(.network(id: "8286ac0e4c123456"))
        model.resetToRoot()
        XCTAssertFalse(model.connectingOverlay, "reset clears the overlay")

        model.push(.network(id: "8286ac0e4c123456"))
        XCTAssertTrue(model.connectingOverlay)
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertFalse(model.connectingOverlay, "overlay auto-clears when the network connects")
        model.pop()
        model.push(.network(id: "8286ac0e4c123456"))
        XCTAssertFalse(model.connectingOverlay, "no overlay for an already-connected network")
    }

    // MARK: Connection lifecycle toasts

    func testConnectedToastOnJoinCompletion() {
        seed(onlineSnapshot())
        XCTAssertNil(model.toast)
        model.query = "8286ac0e4c123456"
        model.executeSelected()
        seed(onlineSnapshot(networks: [network(status: "REQUESTING_CONFIGURATION")]))
        XCTAssertNil(model.toast, "no toast while still connecting")
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertEqual(model.toast, "Connected to home-lab")
    }

    func testNoToastOnFirstSnapshotOrSteadyState() {
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertNil(model.toast, "first snapshot seeds the baseline silently")
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertNil(model.toast, "steady-state polls stay silent")
    }

    func testDisconnectedToast() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let disc = model.visibleTiles.first { $0.id == "disconnect-8286ac0e4c123456" }!
        model.execute(disc)
        XCTAssertNil(model.toast, "nothing happens until confirmed")
        model.confirmPending()
        XCTAssertEqual(model.toast, "Disconnected from home-lab")
    }

    func testReconnectCompletionToasts() {
        let saved = SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")
        seed(onlineSnapshot(saved: [saved]))
        model.push(.saved(id: "17d7a0472eabcdef"))
        model.execute(model.visibleTiles.first { $0.id == "reconnect-17d7a0472eabcdef" }!)
        seed(onlineSnapshot(networks: [network(id: "17d7a0472eabcdef", status: "REQUESTING_CONFIGURATION")]))
        XCTAssertNil(model.toast, "reconnect in flight stays silent")
        seed(onlineSnapshot(networks: [network(id: "17d7a0472eabcdef")]))
        XCTAssertEqual(model.toast, "Connected to home-lab")
    }

    func testSavedScreenFiltersTilesByQuery() {
        let id = "17d7a0472eabcdef"
        seed(onlineSnapshot(saved: [SavedNetwork(id: id, name: "corp-net", settings: "{}")]))
        model.push(.saved(id: id))
        XCTAssertEqual(model.visibleTiles.map(\.id), ["reconnect-\(id)", "forget-\(id)"])
        model.query = "forget"
        XCTAssertEqual(model.visibleTiles.map(\.id), ["forget-\(id)"])
    }

    // MARK: Empty / offline (5.4)

    func testEmptyStateHasNoNetworksSection() {
        seed(onlineSnapshot())
        XCTAssertTrue(model.pinnedTiles.isEmpty)
        XCTAssertFalse(model.visibleSections.contains { $0.id == "networks" })
        XCTAssertEqual(model.visibleSections.map(\.label).first, "ACTIONS")
    }

    func testOfflineStateKeepsQuitReachable() {
        var snap = ServiceSnapshot()
        snap.online = false
        seed(snap)
        XCTAssertTrue(model.pinnedTiles.contains { $0.id == "waiting" })
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "quit" })
    }

    func testQuitTileNamesTheApp() {
        seed(onlineSnapshot())
        XCTAssertEqual(model.visibleTiles.first { $0.id == "quit" }?.title, "Quit myZT")
    }

    // MARK: Network drill-down (6.1)

    func testNetworkTileSet() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let ids = model.visibleTiles.map(\.id)
        for field in ToggleField.allCases {
            XCTAssertTrue(ids.contains("toggle-8286ac0e4c123456.\(field.rawValue)"))
        }
        XCTAssertTrue(ids.contains("copy-id-8286ac0e4c123456"))
        XCTAssertTrue(ids.contains("addresses-8286ac0e4c123456"))
        XCTAssertTrue(ids.contains("routes-8286ac0e4c123456"))
        XCTAssertTrue(ids.contains("disconnect-8286ac0e4c123456"))
        XCTAssertTrue(model.visibleTiles.contains { $0.title.hasPrefix("Ethernet:") })
        XCTAssertTrue(model.visibleTiles.contains { $0.title.hasPrefix("Status: OK") })
        let managed = model.visibleTiles.first { $0.id == "toggle-8286ac0e4c123456.allowManaged" }
        XCTAssertEqual(managed?.toggleOn, true, "live service state reflected")
    }

    func testToggleRoundTrip() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let tile = model.visibleTiles.first { $0.id == "toggle-8286ac0e4c123456.allowDNS" }!
        XCTAssertEqual(tile.toggleOn, false)
        model.execute(tile)
        XCTAssertEqual(backend.calls, ["toggle:8286ac0e4c123456.allowDNS=true"])
        let after = model.visibleTiles.first { $0.id == "toggle-8286ac0e4c123456.allowDNS" }!
        XCTAssertTrue(after.toggleOn, "reconciled to service value")
        XCTAssertFalse(after.pending, "pending cleared after post+sync")
    }

    func testToggleRevertsWhenServiceValueUnchanged() {
        backend.applyToggles = false
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let tile = model.visibleTiles.first { $0.id == "toggle-8286ac0e4c123456.allowDNS" }!
        model.execute(tile)
        let after = model.visibleTiles.first { $0.id == "toggle-8286ac0e4c123456.allowDNS" }!
        XCTAssertFalse(after.toggleOn, "reverts to service-reported value")
        XCTAssertFalse(after.pending)
    }

    func testDisconnectMovesToSaved() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let tile = model.visibleTiles.first { $0.id == "disconnect-8286ac0e4c123456" }!
        model.execute(tile)
        model.confirmPending()
        XCTAssertEqual(backend.calls, ["disconnect:8286ac0e4c123456"])
        XCTAssertEqual(model.currentScreen, .root)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "saved-8286ac0e4c123456" })
    }

    // MARK: Confirmation dialog

    private let nwid = "8286ac0e4c123456"
    private let savedID = "17d7a0472eabcdef"

    private func openDisconnectDialog() -> Tile {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: nwid))
        let tile = model.visibleTiles.first { $0.id == "disconnect-\(nwid)" }!
        model.execute(tile)
        return tile
    }

    private func openForgetDialog() -> Tile {
        seed(onlineSnapshot(saved: [SavedNetwork(id: savedID, name: "corp-net", settings: "{}")]))
        model.push(.saved(id: savedID))
        let tile = model.visibleTiles.first { $0.id == "forget-\(savedID)" }!
        model.execute(tile)
        return tile
    }

    func testExecuteDisconnectOnlyAsks() {
        _ = openDisconnectDialog()
        XCTAssertEqual(backend.calls, [], "no backend call before confirm")
        XCTAssertEqual(model.currentScreen, .network(id: nwid), "stays on the network view")
        XCTAssertEqual(model.pendingConfirmation?.kind, .disconnect(id: nwid))
        XCTAssertEqual(model.confirmationTile?.title, "Disconnect home-lab?")
        XCTAssertEqual(model.pendingConfirmation?.confirmLabel, "Disconnect")
        XCTAssertNotNil(model.network(nwid), "network stays joined")
    }

    func testExecuteForgetOnlyAsks() {
        _ = openForgetDialog()
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(model.currentScreen, .saved(id: savedID))
        XCTAssertEqual(model.confirmationTile?.title, "Forget corp-net?")
        XCTAssertEqual(model.pendingConfirmation?.confirmLabel, "Forget")
        XCTAssertNotNil(model.savedNetwork(savedID), "saved entry unchanged")
    }

    func testConfirmForgetRemovesSavedAndGoesUp() {
        _ = openForgetDialog()
        model.confirmPending()
        XCTAssertEqual(backend.calls, ["forget:\(savedID)"])
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.currentScreen, .root)
        XCTAssertNil(model.savedNetwork(savedID))
    }

    func testCancelKeepsScreenSelectionAndCallsNothing() {
        let tile = openDisconnectDialog()
        let index = model.visibleTiles.firstIndex { $0.id == tile.id }!
        model.selectedIndex = index
        model.cancelConfirmation()
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(model.currentScreen, .network(id: nwid))
        XCTAssertEqual(model.selectedIndex, index)
    }

    func testConfirmWithoutPendingDoesNothing() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: nwid))
        model.confirmPending()
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(model.currentScreen, .network(id: nwid))
    }

    func testExecutingTwiceOnlyKeepsOneDialogAndNeverActs() {
        let tile = openDisconnectDialog()
        model.execute(tile)
        XCTAssertEqual(backend.calls, [], "a second activation does not confirm")
        XCTAssertNotNil(model.pendingConfirmation)
    }

    func testDialogCancelledByQueryChange() {
        _ = openDisconnectDialog()
        model.query = "x"
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(backend.calls, [])
    }

    func testDialogCancelledByNavigationAndReset() {
        _ = openDisconnectDialog()
        model.pop()
        XCTAssertNil(model.pendingConfirmation)

        _ = openDisconnectDialog()
        model.push(.about)
        XCTAssertNil(model.pendingConfirmation)

        _ = openForgetDialog()
        model.resetToRoot()
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(backend.calls, [])
    }

    func testDialogCancelledWhenTargetDisappears() {
        _ = openDisconnectDialog()
        seed(onlineSnapshot(networks: []))
        XCTAssertNil(model.pendingConfirmation, "network vanished")

        _ = openForgetDialog()
        seed(onlineSnapshot(saved: []))
        XCTAssertNil(model.pendingConfirmation, "saved entry vanished")
        XCTAssertEqual(backend.calls, [])
    }

    func testFocusStartsOnConfirmAndMovesClamped() {
        _ = openDisconnectDialog()
        XCTAssertEqual(model.confirmationFocus, .confirm)
        model.moveConfirmationFocus(1)
        XCTAssertEqual(model.confirmationFocus, .confirm, "clamped at the right end")
        model.moveConfirmationFocus(-1)
        XCTAssertEqual(model.confirmationFocus, .cancel)
        model.moveConfirmationFocus(-1)
        XCTAssertEqual(model.confirmationFocus, .cancel, "clamped at the left end, no wrap")
        model.moveConfirmationFocus(1)
        XCTAssertEqual(model.confirmationFocus, .confirm)
        XCTAssertNotNil(model.pendingConfirmation, "moving focus never cancels")
        XCTAssertEqual(backend.calls, [])
    }

    func testEnterOnFocusedConfirmActs() {
        _ = openDisconnectDialog()
        model.activateConfirmationFocus()
        XCTAssertEqual(backend.calls, ["disconnect:\(nwid)"])
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.currentScreen, .root)
    }

    func testEnterOnFocusedCancelCancelsWithoutActing() {
        _ = openForgetDialog()
        model.moveConfirmationFocus(-1)
        model.activateConfirmationFocus()
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(model.currentScreen, .saved(id: savedID))
        XCTAssertNotNil(model.savedNetwork(savedID))
    }

    func testFocusResetsToConfirmOnReopen() {
        let tile = openDisconnectDialog()
        model.moveConfirmationFocus(-1)
        model.cancelConfirmation()
        model.execute(tile)
        XCTAssertEqual(model.confirmationFocus, .confirm)
    }

    func testTabTogglesFocusAndWraps() {
        _ = openDisconnectDialog()
        XCTAssertEqual(model.confirmationFocus, .confirm)
        model.toggleConfirmationFocus()
        XCTAssertEqual(model.confirmationFocus, .cancel)
        model.toggleConfirmationFocus()
        XCTAssertEqual(model.confirmationFocus, .confirm, "wraps back to confirm")
        XCTAssertNotNil(model.pendingConfirmation, "toggling never cancels")
        XCTAssertEqual(backend.calls, [])
    }

    func testEnterAfterTabActsOnNewlyFocusedButton() {
        _ = openDisconnectDialog()
        model.toggleConfirmationFocus()
        model.activateConfirmationFocus()
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(backend.calls, [], "Cancel was focused, so nothing ran")
    }

    func testToggleFocusWithoutDialogIsNoOp() {
        seed(onlineSnapshot(networks: [network()]))
        model.toggleConfirmationFocus()
        XCTAssertEqual(model.confirmationFocus, .confirm)
    }

    func testMoveFocusWithoutDialogIsNoOp() {
        seed(onlineSnapshot(networks: [network()]))
        model.moveConfirmationFocus(-1)
        XCTAssertEqual(model.confirmationFocus, .confirm)
    }

    func testDialogSurvivesUnrelatedSnapshots() {
        _ = openDisconnectDialog()
        seed(onlineSnapshot(networks: [network(allowDNS: true)]))
        XCTAssertEqual(model.pendingConfirmation?.kind, .disconnect(id: nwid))
    }

    // MARK: Addresses / routes (6.2)

    func testAddressTilesStripPrefixAndCopy() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.addresses(id: "8286ac0e4c123456"))
        let tile = model.visibleTiles.first!
        XCTAssertEqual(tile.title, "10.147.19.2")
        XCTAssertEqual(tile.subtitle, "10.147.19.2/24")
        model.execute(tile)
        XCTAssertEqual(model.zoomedTileID, tile.id, "first activation zooms")
        model.execute(tile)
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "10.147.19.2")
        XCTAssertNil(model.zoomedTileID, "copy unzooms")
        XCTAssertEqual(notifier.posts.count, 0, "copy uses the in-panel toast, not system notifications")
        XCTAssertEqual(model.toast, "Address copied")
    }

    func testRouteTilesRenderViaAndCopy() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.routes(id: "8286ac0e4c123456"))
        let titles = model.visibleTiles.map(\.title)
        XCTAssertTrue(titles.contains("10.0.0.0/8 via 10.147.19.1"))
        XCTAssertTrue(titles.contains("192.168.0.0/16 via zt0"), "empty via falls back to device")
        let tile = model.visibleTiles.first { $0.title == "10.0.0.0/8 via 10.147.19.1" }!
        model.execute(tile)
        model.execute(tile)
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "10.0.0.0/8 via 10.147.19.1")
        XCTAssertEqual(model.toast, "Route copied")
    }

    // MARK: Saved networks (7.1 model side)

    func testReconnectAndForget() {
        let saved = SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{\"allowDNS\":true}")
        seed(onlineSnapshot(saved: [saved]))
        model.push(.saved(id: "17d7a0472eabcdef"))
        let reconnect = model.visibleTiles.first { $0.id == "reconnect-17d7a0472eabcdef" }!
        model.execute(reconnect)
        XCTAssertEqual(backend.calls, ["reconnect:17d7a0472eabcdef"])
        XCTAssertEqual(model.currentScreen, .root)

        model.push(.saved(id: "17d7a0472eabcdef"))
        let forget = model.visibleTiles.first { $0.id == "forget-17d7a0472eabcdef" }!
        model.execute(forget)
        XCTAssertEqual(backend.calls.last, "reconnect:17d7a0472eabcdef", "forget waits for confirm")
        model.confirmPending()
        XCTAssertEqual(backend.calls.last, "forget:17d7a0472eabcdef")
        XCTAssertFalse(model.visibleTiles.contains { $0.id == "saved-17d7a0472eabcdef" })
    }

    // MARK: SSO (7.3)

    func testSSODedupAndReset() {
        preferences.set(true, forKey: NotificationEvent.authRequired.defaultsKey)
        model = AppModel(backend: backend, notifier: notifier, preferences: preferences,
                         clipboard: RecordingClipboard())
        let authNW = network(status: "AUTHENTICATION_REQUIRED", authURL: "https://sso.example/login")
        seed(onlineSnapshot(networks: [authNW]))
        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "sso-root-8286ac0e4c123456" })
        seed(onlineSnapshot(networks: [authNW]))
        XCTAssertEqual(notifier.posts.count, 1, "one notification per auth episode")
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertFalse(model.visibleTiles.contains { $0.id == "sso-root-8286ac0e4c123456" })
        seed(onlineSnapshot(networks: [authNW]))
        XCTAssertEqual(notifier.posts.count, 2, "new episode notifies again")
    }

    func testSSOTileInNetworkDrillDown() {
        let authNW = network(status: "AUTHENTICATION_REQUIRED", authURL: "https://sso.example/login")
        seed(onlineSnapshot(networks: [authNW]))
        model.push(.network(id: "8286ac0e4c123456"))
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "sso-8286ac0e4c123456" })
    }

    func testSSOLinkValidation() {
        XCTAssertNotNil(SSOLink.validated("https://sso.example/login?x=1"))
        XCTAssertNil(SSOLink.validated("http://sso.example/login"))
        XCTAssertNil(SSOLink.validated("file:///etc/passwd"))
        XCTAssertNil(SSOLink.validated("x-apple.systempreferences:com.apple.Notifications-Settings"))
        XCTAssertNil(SSOLink.validated("https://user:pw@sso.example/login"))
        XCTAssertNil(SSOLink.validated("https:///nohost"))
        XCTAssertNil(SSOLink.validated(""))
    }

    func testSSOTileShowsHostBeforeOpening() {
        let authNW = network(status: "AUTHENTICATION_REQUIRED", authURL: "https://login.example.org/sso?x=1")
        seed(onlineSnapshot(networks: [authNW]))
        let root = model.visibleTiles.first { $0.id == "sso-root-8286ac0e4c123456" }
        XCTAssertEqual(root?.subtitle, "login.example.org")
        model.push(.network(id: "8286ac0e4c123456"))
        let tile = model.visibleTiles.first { $0.id == "sso-8286ac0e4c123456" }
        XCTAssertEqual(tile?.subtitle, "login.example.org")
    }

    func testSSOTileShowsNoHostForRefusedLinks() {
        for bad in ["http://login.example.org/x", "https://user:pw@login.example.org/x", "file:///etc/hosts"] {
            let authNW = network(status: "AUTHENTICATION_REQUIRED", authURL: bad)
            seed(onlineSnapshot(networks: [authNW]))
            model.resetToRoot()
            model.push(.network(id: "8286ac0e4c123456"))
            let tile = model.visibleTiles.first { $0.id == "sso-8286ac0e4c123456" }
            XCTAssertEqual(tile?.subtitle, "Link not allowed", bad)
            XCTAssertFalse(tile?.subtitle.contains("login.example.org") == true, bad)
        }
    }

    func testUnsafeSSOLinkIsRefusedWithToast() {
        let authNW = network(status: "AUTHENTICATION_REQUIRED", authURL: "file:///Applications/Calculator.app")
        seed(onlineSnapshot(networks: [authNW]))
        model.push(.network(id: "8286ac0e4c123456"))
        let tile = model.visibleTiles.first { $0.id == "sso-8286ac0e4c123456" }!
        model.execute(tile)
        XCTAssertEqual(model.toast, "Refused SSO link: not a plain https URL")
    }

    // MARK: Failed mutations

    func testFailedJoinReleasesConnectingState() {
        seed(onlineSnapshot())
        let id = "17d7a0472eabcdef"
        model.joiningIDs.insert(id)
        var snap = onlineSnapshot()
        snap.failureSerial = 1
        snap.failures = [MutationFailure(networkID: id, action: "join", status: 500, serial: 1)]
        seed(snap)
        XCTAssertFalse(model.joiningIDs.contains(id), "a refused join must not stay 'connecting'")
        XCTAssertEqual(model.toast, "Could not join \(id)")
        // The same failure is not processed twice.
        model.joiningIDs.insert(id)
        seed(snap)
        XCTAssertTrue(model.joiningIDs.contains(id))
    }

    func testTwoFailedJoinsReleaseBothConnectingStates() {
        seed(onlineSnapshot())
        let a = "17d7a0472eabcdef", b = "8286ac0e4c123456"
        model.joiningIDs.formUnion([a, b])
        var snap = onlineSnapshot()
        snap.failureSerial = 2
        snap.failures = [
            MutationFailure(networkID: a, action: "join", status: 500, serial: 1),
            MutationFailure(networkID: b, action: "join", status: 500, serial: 2),
        ]
        seed(snap)
        XCTAssertFalse(model.joiningIDs.contains(a), "the first failure must not be lost")
        XCTAssertFalse(model.joiningIDs.contains(b))
        XCTAssertEqual(model.toast, "Could not join \(a) (+1 more)")
    }

    func testFailedForgetToastsWithSavedName() {
        let id = "17d7a0472eabcdef"
        var snap = onlineSnapshot()
        snap.savedNetworks = [SavedNetwork(id: id, name: "corp", settings: "{}")]
        seed(snap)
        snap.failureSerial = 1
        snap.failures = [MutationFailure(networkID: id, action: "forget", status: 0, serial: 1)]
        seed(snap)
        XCTAssertEqual(model.toast, "Could not forget corp")
    }

    // MARK: Tile roles and sections

    func testTileRoleClassification() {
        seed(onlineSnapshot(networks: [network()]))
        let statusKinds: [TileKind] = [
            .info, .waiting, .joining(id: "x"),
            .copyNodeAddress, .copyNetworkID(id: "x"),
            .copyEthernetAddress(id: "x"), .copyDeviceName(id: "x"),
            .copyAddressItem(address: "a"), .copyRouteItem(label: "r"),
        ]
        for kind in statusKinds {
            XCTAssertEqual(kind.role, .status, "\(kind) must be status")
        }
        let actionKinds: [TileKind] = [
            .toggle(id: "x", field: .allowDNS),
            .join(id: "x"), .joinPrompt, .network(id: "x"), .savedNetwork(id: "x"),
            .addresses(id: "x"), .routes(id: "x"), .disconnect(id: "x"),
            .reconnect(id: "x"), .forget(id: "x"), .sso(id: "x"), .about, .quit,
        ]
        for kind in actionKinds {
            XCTAssertEqual(kind.role, .action, "\(kind) must be action")
        }
        XCTAssertEqual(Tile(id: "t", kind: .info, title: "i").role, .status)
        XCTAssertEqual(Tile(id: "t", kind: .quit, title: "q").role, .action)
    }

    func testNetworkSectionsSeparateRolesAndOrder() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let sections = model.visibleSections
        XCTAssertEqual(sections.map(\.label), ["ACTIONS", "STATUS"])
        XCTAssertEqual(sections[0].role, .action)
        XCTAssertEqual(sections[1].role, .status)
        XCTAssertTrue(sections[0].tiles.allSatisfy { $0.role == .action })
        XCTAssertTrue(sections[1].tiles.allSatisfy { $0.role == .status })
        XCTAssertEqual(sections[0].tiles.map(\.id), [
            "toggle-8286ac0e4c123456.allowManaged",
            "toggle-8286ac0e4c123456.allowGlobal",
            "toggle-8286ac0e4c123456.allowDefault",
            "toggle-8286ac0e4c123456.allowDNS",
            "addresses-8286ac0e4c123456",
            "routes-8286ac0e4c123456",
            "disconnect-8286ac0e4c123456",
        ])
        XCTAssertEqual(sections[1].tiles.first?.id, "copy-id-8286ac0e4c123456",
                       "Network ID copy belongs to the status block")
        XCTAssertTrue(sections[1].tiles.contains { $0.title.hasPrefix("Ethernet:") })
        XCTAssertTrue(sections[1].tiles.contains { $0.title.hasPrefix("Status: OK") })
        XCTAssertTrue(sections[1].tiles.allSatisfy { !$0.disabled },
                      "status readouts are selectable for zoom")
        XCTAssertEqual(model.visibleTiles, sections.flatMap(\.tiles))
    }

    func testSSOTileLandsInActionSection() {
        let authNW = network(status: "AUTHENTICATION_REQUIRED", authURL: "https://sso.example/login")
        seed(onlineSnapshot(networks: [authNW]))
        model.push(.network(id: "8286ac0e4c123456"))
        let sections = model.visibleSections
        XCTAssertEqual(sections.first?.label, "ACTIONS")
        XCTAssertTrue(sections[0].tiles.contains { $0.id == "sso-8286ac0e4c123456" })
        XCTAssertTrue(sections[0].tiles.allSatisfy { $0.role == .action })
    }

    func testAboutAppTileCarriesCopyrightLicenseAndURL() {
        seed(onlineSnapshot())
        model.push(.about)
        let tiles = model.visibleTiles
        let app = tiles.first { $0.id == "about-app" }
        XCTAssertNotNil(app)
        XCTAssertEqual(app?.link?.absoluteString, AppLicense.projectURL)
        XCTAssertTrue(app!.subtitle.contains(AppLicense.copyright))
        XCTAssertTrue(app!.subtitle.contains(AppLicense.name))
        XCTAssertTrue(app!.subtitle.contains(AppLicense.projectURL))
        XCTAssertFalse(tiles.contains { $0.id.hasPrefix("about-copyright") || $0.id == "about-license" || $0.id == "about-project" })
    }

    func testSingleRoleScreensHaveOneSection() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        model.push(.about)
        XCTAssertEqual(model.visibleSections.count, 1)
        XCTAssertEqual(model.visibleSections[0].role, .status)
        XCTAssertTrue(model.visibleSections[0].tiles.allSatisfy { $0.role == .status })
        model.pop()
        model.push(.saved(id: "17d7a0472eabcdef"))
        XCTAssertEqual(model.visibleSections.count, 1)
        XCTAssertEqual(model.visibleSections[0].role, .action)
        XCTAssertEqual(model.visibleSections[0].tiles.map(\.id),
                       ["reconnect-17d7a0472eabcdef", "forget-17d7a0472eabcdef"])
        model.pop()
        model.push(.addresses(id: "8286ac0e4c123456"))
        XCTAssertEqual(model.visibleSections.count, 1)
        XCTAssertEqual(model.visibleSections[0].role, .status)
        model.pop()
        model.push(.routes(id: "8286ac0e4c123456"))
        XCTAssertEqual(model.visibleSections.count, 1)
        XCTAssertEqual(model.visibleSections[0].role, .status)
    }

    func testRootSectionOrderPreserved() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        let sections = model.visibleSections
        XCTAssertEqual(sections.map(\.label), ["NETWORKS", "ACTIONS", "STATUS"])
        XCTAssertEqual(sections[0].tiles.map(\.id), ["net-8286ac0e4c123456", "saved-17d7a0472eabcdef"],
                       "disconnected networks follow joined ones in the networks section")
        XCTAssertEqual(sections[1].tiles.map(\.id), [
            "join-prompt", "settings", "about", "quit",
        ])
        XCTAssertEqual(sections[2].tiles.map(\.id), ["my-address"])
        XCTAssertEqual(model.visibleTiles.map(\.id),
                       ["net-8286ac0e4c123456", "saved-17d7a0472eabcdef", "join-prompt",
                        "settings", "about", "quit", "my-address"])
    }

    func testConnectQuerySelectsDisconnectedTile() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        model.query = "connect"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "saved-17d7a0472eabcdef")
        XCTAssertFalse(model.visibleTiles.contains { $0.id == "settings" })
        XCTAssertFalse(model.visibleTiles.contains { $0.id == "about" })
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "net-8286ac0e4c123456" },
                      "pinned joined networks survive any query")
    }

    func testNetworkQuerySelectsDisconnectedTile() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        model.query = "network"
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "saved-17d7a0472eabcdef",
                       "the Network-prefixed tile outranks Join New Network")
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "join-prompt" },
                      "other matching tiles stay visible")
    }

    func testNonMatchingQueryHidesDisconnectedButKeepsJoined() {
        seed(onlineSnapshot(
            networks: [network()],
            saved: [SavedNetwork(id: "17d7a0472eabcdef", name: "corp-net", settings: "{}")]))
        model.query = "zzzznothing"
        XCTAssertFalse(model.visibleTiles.contains { $0.id == "saved-17d7a0472eabcdef" })
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "net-8286ac0e4c123456" })
    }

    func testDisconnectedTilesSortByMatchScore() {
        seed(onlineSnapshot(saved: [
            SavedNetwork(id: "17d7a0472eabcdef", name: "xlab", settings: "{}"),
            SavedNetwork(id: "ffffffffffffffff", name: "lab", settings: "{}"),
        ]))
        model.query = "lab"
        let section = model.visibleSections.first { $0.id == "networks" }
        XCTAssertEqual(section?.tiles.filter { $0.kind.isSavedNetwork }.map(\.id),
                       ["saved-ffffffffffffffff", "saved-17d7a0472eabcdef"],
                       "better match first, not id order")
    }

    func testDisconnectedTilesIDOrderWithoutQuery() {
        seed(onlineSnapshot(saved: [
            SavedNetwork(id: "ffffffffffffffff", name: "zeta", settings: "{}"),
            SavedNetwork(id: "17d7a0472eabcdef", name: "alpha", settings: "{}"),
        ]))
        let section = model.visibleSections.first { $0.id == "networks" }
        XCTAssertEqual(section?.tiles.filter { $0.kind.isSavedNetwork }.map(\.id),
                       ["saved-17d7a0472eabcdef", "saved-ffffffffffffffff"])
    }

    func testQueryDropsEmptySections() {
        seed(onlineSnapshot(networks: [network()]))
        model.query = "zzzznothing"
        XCTAssertEqual(model.visibleSections.map(\.label), ["NETWORKS"],
                       "emptied ACTIONS section disappears, pinned networks remain")
        model.push(.network(id: "8286ac0e4c123456"))
        model.query = "ethernet"
        XCTAssertEqual(model.visibleSections.map(\.label), ["STATUS"],
                       "query matching only info tiles drops the ACTIONS section")
        model.query = "allow"
        XCTAssertEqual(model.visibleSections.map(\.label), ["ACTIONS"])
    }

    func testOfflineRootUsesServiceLabel() {
        var snap = ServiceSnapshot()
        snap.online = false
        seed(snap)
        XCTAssertEqual(model.visibleSections.map(\.label), ["SERVICE", "ACTIONS"])
        XCTAssertEqual(model.visibleSections[0].tiles.map(\.id), ["waiting"])
        XCTAssertTrue(model.visibleSections[0].tiles.allSatisfy { $0.role == .status })
    }

    func testKeyboardReachesStatusTilesAcrossSections() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let tiles = model.visibleTiles
        let selectableIDs = tiles.filter { !$0.disabled }.map(\.id)
        XCTAssertEqual(tiles[model.selectedIndex].id, selectableIDs.first)
        var visited: [String] = []
        while true {
            visited.append(tiles[model.selectedIndex].id)
            let before = model.selectedIndex
            model.moveSelection(1)
            if model.selectedIndex == before { break }
        }
        XCTAssertEqual(visited, selectableIDs, "arrows traverse all tiles in flat on-screen order")
        XCTAssertTrue(visited.contains("copy-id-8286ac0e4c123456"), "copy readout reachable")
        XCTAssertTrue(visited.contains { $0.hasPrefix("eth-") }, "info readout reachable")
        XCTAssertEqual(visited.last, selectableIDs.last)
        model.moveSelection(-1)
        XCTAssertEqual(tiles[model.selectedIndex].id, selectableIDs[selectableIDs.count - 2])
    }

    func testKeyboardCrossesRootSectionBoundary() {
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "net-8286ac0e4c123456")
        model.moveSelection(1)
        XCTAssertEqual(model.visibleTiles[model.selectedIndex].id, "join-prompt",
                       "selection crosses from NETWORKS into ACTIONS")
    }

    // MARK: Copies (7.2)

    func testCopyNodeAddressAndNetworkID() {
        seed(onlineSnapshot(networks: [network()]))
        let nodeTile = model.visibleTiles.first { $0.id == "my-address" }!
        model.execute(nodeTile)
        model.execute(nodeTile)
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "8ac7230489")
        XCTAssertEqual(model.toast, "Node address copied")
        model.push(.network(id: "8286ac0e4c123456"))
        let idTile = model.visibleTiles.first { $0.id == "copy-id-8286ac0e4c123456" }!
        model.execute(idTile)
        model.execute(idTile)
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "8286ac0e4c123456")
        XCTAssertEqual(model.toast, "Network ID copied")
        XCTAssertEqual(notifier.posts.count, 0, "copies never post system notifications")
    }

    func testEthernetAndDeviceTilesCopy() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        let eth = model.visibleTiles.first { $0.id == "eth-8286ac0e4c123456" }!
        model.execute(eth)
        XCTAssertEqual(model.zoomedTileID, eth.id)
        model.execute(eth)
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "aa:bb:cc:dd:ee:ff")
        XCTAssertEqual(model.toast, "Ethernet address copied")
        XCTAssertNil(model.zoomedTileID)
        let dev = model.visibleTiles.first { $0.id == "dev-8286ac0e4c123456" }!
        model.execute(dev)
        model.execute(dev)
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "zt0")
        XCTAssertEqual(model.toast, "Device name copied")
    }

    // MARK: Zoom interaction

    func testFirstActivationZoomsWithoutCopy() {
        seed(onlineSnapshot(networks: [network()]))
        model.clipboard.copy("sentinel")
        let tile = model.visibleTiles.first { $0.id == "my-address" }!
        model.execute(tile)
        XCTAssertEqual(model.zoomedTileID, "my-address")
        XCTAssertEqual(model.selectedIndex, model.visibleTiles.firstIndex { $0.id == "my-address" })
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "sentinel",
                       "first activation never writes the clipboard")
        XCTAssertNil(model.toast)
    }

    func testZoomedInfoTileIsViewOnly() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.network(id: "8286ac0e4c123456"))
        model.clipboard.copy("sentinel")
        let info = model.visibleTiles.first { $0.id == "status-8286ac0e4c123456" }!
        model.execute(info)
        XCTAssertEqual(model.zoomedTileID, info.id)
        model.execute(info)
        XCTAssertEqual(model.zoomedTileID, info.id, "read-only tile stays zoomed")
        XCTAssertEqual((model.clipboard as? RecordingClipboard)?.last, "sentinel")
        XCTAssertNil(model.toast)
        model.unzoom()
        XCTAssertNil(model.zoomedTileID)
    }

    func testZoomClearPaths() {
        seed(onlineSnapshot(networks: [network()]))
        let tile = model.visibleTiles.first { $0.id == "my-address" }!
        model.execute(tile)
        model.query = "x"
        XCTAssertNil(model.zoomedTileID, "query change clears zoom")
        model.query = ""
        model.execute(model.visibleTiles.first { $0.id == "my-address" }!)
        model.push(.about)
        XCTAssertNil(model.zoomedTileID, "push clears zoom")
        model.execute(model.visibleTiles.first!)
        model.pop()
        XCTAssertNil(model.zoomedTileID, "pop clears zoom")
        model.execute(model.visibleTiles.first { $0.id == "my-address" }!)
        model.resetToRoot()
        XCTAssertNil(model.zoomedTileID, "reset clears zoom")
        model.execute(model.visibleTiles.first { $0.id == "my-address" }!)
        var offline = ServiceSnapshot()
        offline.online = false
        seed(offline)
        XCTAssertNil(model.zoomedTileID, "snapshot that hides the tile clears zoom")
    }

    func testToastClearedOnReshowAndAutoDismisses() {
        seed(onlineSnapshot(networks: [network()]))
        let tile = model.visibleTiles.first { $0.id == "my-address" }!
        model.execute(tile)
        model.execute(tile)
        XCTAssertEqual(model.toast, "Node address copied")
        model.resetToRoot()
        XCTAssertNil(model.toast, "re-show clears lingering toast")

        model.execute(model.visibleTiles.first { $0.id == "my-address" }!)
        model.execute(model.visibleTiles.first { $0.id == "my-address" }!)
        XCTAssertNotNil(model.toast)
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.model.toast == nil }, object: nil)
        wait(for: [cleared], timeout: 3)
    }

    // MARK: Service-wait overlay

    private func checkedOffline() -> ServiceSnapshot {
        var snap = ServiceSnapshot()
        snap.online = false
        snap.checked = true
        return snap
    }

    func testWaitingTileIsConnectingAndSkippedBySelection() {
        seed(checkedOffline())
        model.resetToRoot()
        let waiting = model.visibleTiles.first { $0.id == "waiting" }
        XCTAssertEqual(waiting?.connecting, true)
        XCTAssertEqual(waiting?.disabled, true)
        XCTAssertNotEqual(model.visibleTiles[model.selectedIndex].id, "waiting")
    }

    func testServiceWaitOverlayRaisedAfterCheckedOffline() {
        model.resetToRoot()
        var unchecked = ServiceSnapshot()
        unchecked.online = false
        seed(unchecked)
        XCTAssertFalse(model.connectingOverlay, "no overlay before the first check completes")
        seed(checkedOffline())
        XCTAssertTrue(model.connectingOverlay)
        XCTAssertEqual(model.connectingOverlayTile?.title, "Waiting for ZeroTier service…")
        XCTAssertEqual(model.connectingOverlayTile?.connecting, true)
    }

    func testServiceWaitOverlayNotRaisedWhenHealthyStart() {
        model.resetToRoot()
        var unchecked = ServiceSnapshot()
        unchecked.online = false
        seed(unchecked)
        seed(onlineSnapshot())
        XCTAssertFalse(model.connectingOverlay, "healthy launch never flashes the overlay")
    }

    func testServiceWaitOverlayDismissalSticksUntilReshow() {
        model.resetToRoot()
        seed(checkedOffline())
        XCTAssertTrue(model.connectingOverlay)
        model.dismissConnectingOverlay()
        XCTAssertFalse(model.connectingOverlay)
        XCTAssertTrue(model.visibleTiles.contains { $0.id == "quit" }, "root stays usable")
        seed(checkedOffline())
        XCTAssertFalse(model.connectingOverlay, "does not return during the same wait")
        model.resetToRoot()
        XCTAssertTrue(model.connectingOverlay, "re-raised on the next panel show")
    }

    func testServiceWaitOverlayClosesWhenServiceComesOnline() {
        model.resetToRoot()
        seed(checkedOffline())
        XCTAssertTrue(model.connectingOverlay)
        seed(onlineSnapshot())
        XCTAssertFalse(model.connectingOverlay)
        XCTAssertNil(model.connectingOverlayTile)
    }

    func testServiceWaitOverlayNotRaisedMidSession() {
        model.resetToRoot()
        seed(onlineSnapshot())
        seed(checkedOffline())
        XCTAssertFalse(model.connectingOverlay, "online→offline mid-session shows only the pulsing tile")
    }

    func testServiceWaitOverlayNotRaisedAfterLeavingRoot() {
        model.resetToRoot()
        model.push(.about)
        seed(checkedOffline())
        XCTAssertFalse(model.connectingOverlay)
        model.pop()
        XCTAssertFalse(model.connectingOverlay)
    }

    func testResetToRootRaisesImmediatelyWhenAlreadyOffline() {
        seed(checkedOffline())
        model.resetToRoot()
        XCTAssertTrue(model.connectingOverlay)
    }

    // MARK: Selected tile

    func testSelectedTileInRange() {
        seed(onlineSnapshot(networks: [network()]))
        model.selectedIndex = 0
        XCTAssertEqual(model.selectedTile, model.visibleTiles.first)
        if let index = model.visibleTiles.firstIndex(where: { $0.id == "net-8286ac0e4c123456" }) {
            model.selectedIndex = index
            XCTAssertEqual(model.selectedTile?.id, "net-8286ac0e4c123456")
        } else {
            XCTFail("expected the joined network tile")
        }
    }

    func testSelectedTileNilWhenTilesEmpty() {
        seed(onlineSnapshot(networks: [network()]))
        model.push(.addresses(id: "deadbeefdeadbeef")) // not joined: no address tiles
        XCTAssertTrue(model.visibleTiles.isEmpty)
        model.selectedIndex = 0
        XCTAssertNil(model.selectedTile)
    }

    func testSelectedTileNilWhenIndexOutOfRange() {
        seed(onlineSnapshot(networks: [network()]))
        XCTAssertFalse(model.visibleTiles.isEmpty)
        model.selectedIndex = model.visibleTiles.count + 5
        XCTAssertNil(model.selectedTile)
        model.selectedIndex = -1
        XCTAssertNil(model.selectedTile)
    }
}
