// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import SwiftUI

@MainActor
final class SelfTest {
    private let model: AppModel
    private let panel: PanelController
    private var failures = 0
    private let testNetworkID = "1234567890abcdef"

    /// What the model's clipboard last received. Both modes run on an in-memory clipboard, so
    /// the user's pasteboard is never read or written here.
    private var copied: String? { (model.clipboard as? RecordingClipboard)?.last }

    /// `hermetic` runs everything, including mutations, against the fake service.
    /// `liveSmoke` only observes the real service and never mutates it.
    enum Mode {
        case hermetic(FakeZeroTierService)
        case liveSmoke
    }

    private let mode: Mode
    private var fake: FakeZeroTierService? {
        if case .hermetic(let fake) = mode { return fake }
        return nil
    }

    /// `--background`: no app activation and no key window, so checks that need real focus
    /// (blur-hide, typing into the real text field) are skipped and typing is applied to the model.
    private let background: Bool

    init(model: AppModel, panel: PanelController, mode: Mode, background: Bool = false) {
        self.model = model
        self.panel = panel
        self.mode = mode
        self.background = background
    }

    private func skip(_ name: String, _ reason: String) {
        NSLog("SELFTEST SKIP %@ (%@)", name, reason)
    }

    private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            NSLog("SELFTEST PASS %@", name)
        } else {
            failures += 1
            NSLog("SELFTEST FAIL %@ %@", name, detail)
        }
    }

    private func wait(_ name: String, timeout: TimeInterval = 12, _ condition: () -> Bool) async {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        check(name, condition())
    }

    private func renderedPixelCount(_ view: NSView) -> Int {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 0 }
        view.cacheDisplay(in: view.bounds, to: rep)
        var count = 0
        for x in stride(from: 0, to: rep.pixelsWide, by: 4) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 4) {
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.05 { count += 1 }
            }
        }
        return count
    }

    private func meanBrightness(_ view: NSView) -> Double {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return -1 }
        view.cacheDisplay(in: view.bounds, to: rep)
        var total = 0.0
        var count = 0
        for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) {
                    total += Double(c.brightnessComponent)
                    count += 1
                }
            }
        }
        return count > 0 ? total / Double(count) : -1
    }

    private func differingPixelCount(_ a: NSView, _ b: NSView) -> Int {
        guard let ra = a.bitmapImageRepForCachingDisplay(in: a.bounds),
              let rb = b.bitmapImageRepForCachingDisplay(in: b.bounds) else { return -1 }
        a.cacheDisplay(in: a.bounds, to: ra)
        b.cacheDisplay(in: b.bounds, to: rb)
        return differingPixels(ra, rb)
    }

    private func differingPixels(_ ra: NSBitmapImageRep, _ rb: NSBitmapImageRep) -> Int {
        guard ra.pixelsWide == rb.pixelsWide, ra.pixelsHigh == rb.pixelsHigh else { return -1 }
        var count = 0
        for x in stride(from: 0, to: ra.pixelsWide, by: 2) {
            for y in stride(from: 0, to: ra.pixelsHigh, by: 2) {
                if let ca = ra.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   let cb = rb.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   abs(ca.redComponent - cb.redComponent) > 0.02
                    || abs(ca.greenComponent - cb.greenComponent) > 0.02
                    || abs(ca.blueComponent - cb.blueComponent) > 0.02 {
                    count += 1
                }
            }
        }
        return count
    }

    private func capture(_ view: NSView) -> NSBitmapImageRep? {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Largest pixel difference between the first frame and any later one, over `seconds`.
    /// The pulse is a sine with a 3 s period, so two samples can land on equal phases (symmetric
    /// around a peak) and look identical. Any window of half a period or more always contains
    /// frames at different phases, so the span must stay at 1.5 s or longer.
    private func pixelDrift(_ view: NSView, over seconds: TimeInterval = 1.5, frames: Int = 7) async -> Int {
        guard frames >= 2, let first = capture(view) else { return -1 }
        var maxDrift = 0
        for _ in 1..<frames {
            try? await Task.sleep(nanoseconds: UInt64(seconds / Double(frames - 1) * 1_000_000_000))
            guard let next = capture(view) else { return -1 }
            let drift = differingPixels(first, next)
            if drift < 0 { return -1 }
            maxDrift = max(maxDrift, drift)
        }
        return maxDrift
    }

    private func hostedTile(_ tile: Tile, selected: Bool) -> NSView {
        let view = NSHostingView(rootView:
            TileView(tile: tile, selected: selected).frame(width: 320, height: 48))
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 48)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func sendKey(
        _ keyCode: UInt16, characters: String = "", isRepeat: Bool = false,
        modifiers: NSEvent.ModifierFlags = []
    ) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: isRepeat, keyCode: keyCode) else { return }
        NSApp.sendEvent(event)
    }

    func run() async {
        NSLog("SELFTEST begin mode=%@", fake == nil ? "live-smoke" : "hermetic")

        // Login-item launch (`--login`): the app must come up without the panel; the menu-bar
        // summon path then shows it normally. Checked before anything shows the panel.
        if CommandLine.arguments.contains("--login") {
            check("login-launch-no-panel", !panel.isVisible && !model.panelVisible)
            panel.toggle() // the status-item click path
            check("login-launch-menubar-summon", panel.isVisible && model.panelVisible)
            panel.hide()
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        check("clipboard-is-in-memory", model.clipboard is RecordingClipboard)
        await wait("service-online") { self.model.snapshot.online }
        let snap = model.snapshot
        // Live mode observes the user's real node: log counts only, never identifiers or names.
        if fake == nil {
            NSLog("SELFTEST info version=%@ networks=%d",
                  snap.state.status?.version ?? "?", snap.state.networks.count)
        } else {
            NSLog("SELFTEST info address=%@ version=%@ networks=%d",
                  snap.state.status?.address ?? "?", snap.state.status?.version ?? "?",
                  snap.state.networks.count)
        }
        check("status-decoded", snap.state.status?.address.isEmpty == false)

        // Offline state rendering is exercised at launch before first sync;
        // here we verify the online root surface with real data.
        let previousApp = NSWorkspace.shared.frontmostApplication
        panel.show()
        try? await Task.sleep(nanoseconds: 400_000_000)
        check("panel-visible", panel.isVisible && panel.isWindowVisibleForTesting)
        if background {
            check("background-no-focus-taken",
                  !NSApp.isActive && !panel.isKeyForTesting
                  && NSWorkspace.shared.frontmostApplication == previousApp,
                  "active=\(NSApp.isActive) key=\(panel.isKeyForTesting)")
        }
        NSLog("SELFTEST diag key=%d windowVisible=%d",
              panel.isKeyForTesting ? 1 : 0, panel.isWindowVisibleForTesting ? 1 : 0)
        let tiles = model.visibleTiles
        if fake == nil {
            NSLog("SELFTEST root-tiles=%d", tiles.count)
        } else {
            NSLog("SELFTEST root-titles=%@", tiles.map(\.title).joined(separator: " | "))
        }
        check("root-has-quit", tiles.contains { $0.id == "quit" })
        check("root-has-address", tiles.contains { $0.id == "my-address" })
        check("network-tiles-pinned",
              snap.state.networks.allSatisfy { nw in tiles.contains { $0.id == "net-\(nw.id)" && $0.pinned } })
        check("root-sections-labeled",
              model.visibleSections.map(\.label) == ["NETWORKS", "ACTIONS", "STATUS"],
              "labels=\(model.visibleSections.map(\.label))")
        check("root-address-in-status",
              model.visibleSections.last?.tiles.contains { $0.id == "my-address" } == true)
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            check("view-hosted", hosting.frame.width > 0 && hosting.subviews.count > 0,
                  "frame=\(hosting.frame) subviews=\(hosting.subviews.count)")
            check("view-renders-pixels", renderedPixelCount(hosting) > 10_000,
                  "pixels=\(renderedPixelCount(hosting))")
        }

        // Blur-hide: reactivate the previously frontmost app, panel must hide.
        if background {
            skip("hide-on-blur", "needs real app activation")
        } else {
            previousApp?.activate(options: [.activateIgnoringOtherApps])
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            check("hide-on-blur", !panel.isVisible)
        }

        // Fresh root on re-show.
        model.push(.about)
        model.query = "leftover"
        panel.show()
        check("fresh-root-on-show",
              model.currentScreen == .root && model.query.isEmpty
              && model.zoomedTileID == nil && model.toast == nil)

        // Keyboard path: synthesized key events through the local monitor.
        try? await Task.sleep(nanoseconds: 500_000_000)
        if background {
            skip("key-typing-updates-query", "needs the real text field")
            skip("key-backspace-edits-query", "needs the real text field")
        } else {
            sendKey(0, characters: "z")
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("key-typing-updates-query", model.query == "z", "query=\(model.query)")
            sendKey(51, characters: "\u{7F}") // backspace deletes the character in the field editor
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("key-backspace-edits-query", model.query.isEmpty, "query=\(model.query)")
        }
        let selBefore = model.selectedIndex
        sendKey(125) // down
        check("key-down-moves-selection", model.selectedIndex > selBefore)
        sendKey(126) // up
        check("key-up-returns-selection", model.selectedIndex == selBefore)
        model.push(.about)
        sendKey(53) // esc in drill-down goes up, panel stays
        check("key-esc-pops", model.currentScreen == .root && panel.isVisible)
        model.push(.about)
        sendKey(51) // backspace on empty query goes up
        check("key-backspace-pops", model.currentScreen == .root)
        sendKey(53) // esc at root hides
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("key-esc-hides", !panel.isVisible)
        panel.show()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // Fuzzy filter keeps pinned networks, selects first selectable action.
        model.resetToRoot()
        model.query = "jnn"
        check("fuzzy-keeps-pinned",
              model.pinnedTiles.count == model.snapshot.state.networks.count)
        check("fuzzy-selects-join-prompt",
              model.visibleTiles[model.selectedIndex].id == "join-prompt")
        model.executeSelected()
        check("join-prompt-opens-dialog-and-clears-query",
              model.joinDialog != nil && model.query.isEmpty)
        sendKey(53) // esc: the live smoke run must never submit a join
        check("join-dialog-esc-closes-live", model.joinDialog == nil && panel.isVisible)

        // A query matching only a status tile selects it, not a pinned network.
        model.resetToRoot()
        if snap.state.status?.address != nil {
            model.query = "my address"
            check("query-selects-status-tile",
                  model.visibleTiles.indices.contains(model.selectedIndex)
                  && model.visibleTiles[model.selectedIndex].id == "my-address")
        }

        // Breadcrumb crumbs return to ancestor views.
        model.resetToRoot()
        model.push(.about)
        check("breadcrumb-two-levels", model.breadcrumb.count == 2)
        model.popTo(depth: 0)
        check("breadcrumb-pop-to-root", model.currentScreen == .root && model.breadcrumb.count == 1)
        model.resetToRoot()

        await runSettingsShortcutChecks()
        if let fake { await runServiceWaitPhase(fake) }
        if let fake { await runJoinDialogPhase(fake) }
        if let fake { await runConnectingPhase(fake) }
        if let fake { await runAbandonConnectionPhase(fake) }
        if let fake { await runNotificationPhase(fake) }
        if fake != nil { await runLoginItemPhase() }

        // Copy tiles and zoom grammar against a real network (read-only actions).
        if let real = snap.state.networks.first {
            model.push(.network(id: real.id))
            try? await Task.sleep(nanoseconds: 300_000_000) // let any scrim fade-out finish
            let copyIDIndex = model.visibleTiles.firstIndex { $0.id == "copy-id-\(real.id)" } ?? 0
            model.selectedIndex = copyIDIndex
            model.clipboard.copy("zoom-sentinel")
            var plainBrightness = -1.0
            if let hosting = panel.contentViewForTesting {
                hosting.layoutSubtreeIfNeeded()
                plainBrightness = meanBrightness(hosting)
            }
            sendKey(36) // return zooms the selected status tile
            try? await Task.sleep(nanoseconds: 400_000_000)
            check("enter-zooms-status-tile", model.zoomedTileID == "copy-id-\(real.id)")
            check("zoom-first-enter-no-copy",
                  copied == "zoom-sentinel")
            if let hosting = panel.contentViewForTesting {
                hosting.layoutSubtreeIfNeeded()
                let zoomBrightness = meanBrightness(hosting)
                NSLog("SELFTEST zoom brightness plain=%.4f zoomed=%.4f", plainBrightness, zoomBrightness)
                check("zoom-scrim-dims-background",
                      zoomBrightness >= 0 && zoomBrightness < plainBrightness * 0.85,
                      "plain=\(plainBrightness) zoomed=\(zoomBrightness)")
                check("zoom-overlay-renders", renderedPixelCount(hosting) > 10_000)
            }
            sendKey(53) // esc unzooms without leaving the drill-down
            check("esc-unzooms-without-pop",
                  model.zoomedTileID == nil && model.currentScreen == .network(id: real.id)
                  && panel.isVisible)
            try? await Task.sleep(nanoseconds: 400_000_000)
            if let hosting = panel.contentViewForTesting {
                hosting.layoutSubtreeIfNeeded()
                let restored = meanBrightness(hosting)
                check("unzoom-restores-brightness", abs(restored - plainBrightness) < 0.02,
                      "plain=\(plainBrightness) restored=\(restored)")
            }
            // Backspace with a non-empty query unzooms without editing the query.
            model.query = "copy"
            model.selectedIndex = model.visibleTiles.firstIndex { $0.id == "copy-id-\(real.id)" } ?? 0
            model.executeSelected()
            check("query-filtered-zoom", model.zoomedTileID == "copy-id-\(real.id)")
            sendKey(51)
            check("backspace-unzooms-keeps-query", model.zoomedTileID == nil && model.query == "copy")
            model.query = ""
            // Enter twice copies and shows the in-panel toast.
            model.selectedIndex = model.visibleTiles.firstIndex { $0.id == "copy-id-\(real.id)" } ?? 0
            sendKey(36)
            try? await Task.sleep(nanoseconds: 250_000_000)
            sendKey(36)
            try? await Task.sleep(nanoseconds: 300_000_000)
            check("enter-executes-selected-action",
                  copied == real.id)
            check("copy-unzooms", model.zoomedTileID == nil)
            check("copy-toast-shown", model.toast == "Network ID copied")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            check("copy-toast-auto-clears", model.toast == nil)
            model.query = "zzzznothing"
            check("query-drops-empty-sections", model.visibleSections.isEmpty)
            model.query = ""
            if !real.assignedAddresses.isEmpty {
                model.push(.addresses(id: real.id))
                if let addrTile = model.visibleTiles.first {
                    model.execute(addrTile)
                    model.execute(addrTile)
                    let expected = real.assignedAddresses[0].split(separator: "/").first.map(String.init) ?? ""
                    check("copy-address-strips-prefix", copied == expected)
                }
                model.pop()
            }
            if !real.routes.isEmpty {
                model.push(.routes(id: real.id))
                check("route-tiles-render", !model.visibleTiles.isEmpty)
                model.pop()
            }
            model.pop()
        }
        if let nodeTile = model.visibleTiles.first(where: { $0.id == "my-address" }) {
            model.execute(nodeTile)
            model.execute(nodeTile)
            check("copy-node-address",
                  copied == snap.state.status?.address)
        }

        if let fake { await runLifecycle(fake) }

        if let fake { await runAutomationPhase(fake) }

        if let fake { await runTruncationPhase(fake) }

        // About shows the live service version.
        model.push(.about)
        check("about-single-status-section",
              model.visibleSections.count == 1 && model.visibleSections[0].role == .status)
        let aboutTitles = model.visibleTiles.map(\.title).joined(separator: " | ")
        if fake == nil {
            NSLog("SELFTEST about-tiles=%d", model.visibleTiles.count)
        } else {
            NSLog("SELFTEST about=%@", aboutTitles)
        }
        check("about-service-version",
              snap.state.status.map { aboutTitles.contains($0.version) } ?? false)
        model.pop()

        // Status vs action tile rendering, offscreen at fixed size.
        let statusTile = Tile(id: "st", kind: .info, title: "Status: OK",
                              subtitle: "Service-reported status", symbol: "info.square")
        let actionTile = Tile(id: "ac", kind: .disconnect(id: "x"), title: "Disconnect",
                              subtitle: "Leave network", symbol: "minus.circle", accent: .danger)
        let statusPlainView = hostedTile(statusTile, selected: false)
        let statusSelectedView = hostedTile(statusTile, selected: true)
        let actionPlainView = hostedTile(actionTile, selected: false)
        let actionSelectedView = hostedTile(actionTile, selected: true)
        let statusPlain = meanBrightness(statusPlainView)
        let actionPlain = meanBrightness(actionPlainView)
        let statusDiff = differingPixelCount(statusPlainView, statusSelectedView)
        let actionDiff = differingPixelCount(actionPlainView, actionSelectedView)
        NSLog("SELFTEST tile-render status=%.4f action=%.4f statusDiff=%d actionDiff=%d",
              statusPlain, actionPlain, statusDiff, actionDiff)
        check("status-tile-flatter-than-action", statusPlain >= 0 && statusPlain < actionPlain)
        check("status-tile-subtle-selection-feedback",
              statusDiff > 0 && statusDiff < actionDiff,
              "statusDiff=\(statusDiff) actionDiff=\(actionDiff)")
        check("action-tile-selection-feedback", actionDiff > 100, "diff=\(actionDiff)")

        NSLog("SELFTEST summary failures=%d", failures)
        panel.hide()
        fake?.stop()
        if failures == 0 {
            NSLog("SELFTEST quitting via Quit tile")
            model.execute(Tile(id: "quit", kind: .quit, title: "Quit"))
        } else {
            NSApp.terminate(nil)
        }
    }

    /// Shortcuts automation surface: bridge-driven connect/disconnect against the fake service,
    /// view/visibility preservation, picker queries and the tray-only launch guard.
    private func runAutomationPhase(_ fake: FakeZeroTierService) async {
        check("automation-bridge-wired", AutomationBridge.model === model)
        fake.setConnectDelay(nil)
        fake.resetRequests()
        model.resetToRoot()

        // Fresh join of an unknown ID; invalid IDs are refused without a request.
        check("automation-invalid-id-refused", !model.automationConnect(id: "nothexid"))
        check("automation-connect-unknown-joins", model.automationConnect(id: testNetworkID))
        check("automation-joining-indicator", model.joiningIDs.contains(testNetworkID))
        await wait("automation-join-listed") {
            self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }
        fake.connectNow(testNetworkID)
        await wait("automation-join-ok") { self.model.network(self.testNetworkID)?.status == "OK" }
        let joinPosts = { fake.requests.filter { $0 == "POST /network/\(self.testNetworkID)" }.count }
        check("automation-join-single-post", joinPosts() == 1, "posts=\(joinPosts())")
        check("automation-connect-joined-noop",
              model.automationConnect(id: testNetworkID) && joinPosts() == 1)

        // A distinctive flag, so the reconnect body proves the remembered settings are posted.
        model.backend.toggle(testNetworkID, field: .allowDefault, value: true)
        await wait("automation-flag-set") { self.model.network(self.testNetworkID)?.allowDefault == true }

        // Disconnect from a drill-down on another network: no confirmation, no navigation.
        model.push(.network(id: "8286ac0e4c123456"))
        model.query = "allow"
        let stack = model.stack
        let selection = model.selectedIndex
        check("automation-disconnect-unattended",
              model.automationDisconnect(id: testNetworkID) && model.pendingConfirmation == nil)
        await wait("automation-disconnect-saved") {
            self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
        check("automation-disconnect-keeps-view",
              model.stack == stack && model.query == "allow" && model.selectedIndex == selection
              && model.currentScreen == .network(id: "8286ac0e4c123456"),
              "screen=\(model.currentScreen) query=\(model.query)")

        // Reconnect through automation posts the remembered flags.
        model.resetToRoot()
        fake.resetRequests()
        check("automation-connect-saved-reconnects", model.automationConnect(id: testNetworkID))
        await wait("automation-reconnect-listed") {
            self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }
        let reconnectBody = zip(fake.requests, fake.requestBodies)
            .reversed().first { $0.0 == "POST /network/\(testNetworkID)" }?.1 ?? ""
        check("automation-reconnect-carries-flags", reconnectBody.contains("\"allowDefault\":true"),
              "body=\(reconnectBody)")
        fake.connectNow(testNetworkID)
        await wait("automation-reconnect-ok") { self.model.network(self.testNetworkID)?.status == "OK" }

        // Joined AND saved (reconnect keeps the saved entry): the picker must not duplicate it.
        let overlapEntities = (try? await ZTNetworkQuery().allEntities()) ?? []
        check("automation-picker-joined-and-saved-once",
              overlapEntities.filter { $0.id == testNetworkID }.count == 1
              && Set(overlapEntities.map(\.id)).count == overlapEntities.count,
              "ids=\(overlapEntities.map(\.id))")

        // Disconnect again, then a not-joined no-op must not send another DELETE.
        model.automationDisconnect(id: testNetworkID)
        await wait("automation-second-disconnect-saved") {
            self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
        let deletes = fake.requests.filter { $0 == "DELETE /network/\(testNetworkID)" }.count
        check("automation-disconnect-not-joined-noop",
              model.automationDisconnect(id: testNetworkID)
              && fake.requests.filter { $0 == "DELETE /network/\(self.testNetworkID)" }.count == deletes)

        // Picker surface: joined + saved listed; stored IDs resolve even when unknown.
        let suggested = (try? await ZTNetworkQuery().suggestedEntities()) ?? []
        check("automation-picker-lists-joined-and-saved",
              suggested.contains { $0.id == "8286ac0e4c123456" }
              && suggested.contains { $0.id == testNetworkID })
        let enumerable = (try? await ZTNetworkQuery().allEntities()) ?? []
        check("automation-picker-enumerable-inline",
              enumerable.contains { $0.id == "8286ac0e4c123456" }
              && enumerable.contains { $0.id == testNetworkID })
        let resolved = (try? await ZTNetworkQuery().entities(for: [testNetworkID, "ffffffffffffffff", "bad"])) ?? []
        check("automation-picker-resolves-stored-ids",
              resolved.count == 2 && resolved.contains { $0.id == "ffffffffffffffff" },
              "resolved=\(resolved.map(\.id))")

        // Hidden panel: automation neither shows it nor announces. Let any visible-phase toast
        // expire first so the quiet check is not reading a stale one.
        await wait("automation-toast-cleared") { self.model.toast == nil }
        panel.hide()
        model.automationConnect(id: testNetworkID)
        await wait("automation-hidden-reconnect-listed") {
            self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }
        fake.connectNow(testNetworkID)
        await wait("automation-hidden-reconnect-ok") { self.model.network(self.testNetworkID)?.status == "OK" }
        check("automation-hidden-stays-hidden", !panel.isVisible && !model.panelVisible)
        check("automation-hidden-quiet", model.toast == nil)

        // The requestShow seam reaches the real panel (wired by PanelController.init).
        model.requestShow()
        check("automation-request-show-seam-wired", panel.isVisible && model.panelVisible)
        panel.hide()

        // Setting on: a successful run summons the hidden panel; a visible one keeps its view.
        model.toggleAutomationPanel()
        model.automationDisconnect(id: testNetworkID)
        check("automation-setting-on-shows-panel", panel.isVisible && model.panelVisible)
        check("automation-setting-on-shows-root", model.currentScreen == .root && model.query.isEmpty)
        model.push(.about)
        model.query = "zero"
        let aboutStack = model.stack
        model.automationConnect(id: testNetworkID)
        check("automation-setting-on-visible-keeps-view",
              model.stack == aboutStack && model.query == "zero" && panel.isVisible)
        model.toggleAutomationPanel()
        panel.hide()
        model.automationDisconnect(id: testNetworkID)
        check("automation-setting-off-stays-hidden", !panel.isVisible && !model.panelVisible)
        panel.show()

        // Launch-window guard: intent activity cancels the pending show; without it the show fires.
        panel.hide()
        if let delegate = NSApp.delegate as? AppDelegate {
            delegate.armLaunchShow()
            AutomationBridge.onActivity?()
            try? await Task.sleep(nanoseconds: 350_000_000)
            check("intent-activity-suppresses-launch-show", !panel.isVisible)
            delegate.armLaunchShow()
            try? await Task.sleep(nanoseconds: 350_000_000)
            check("launch-show-fires-without-activity", panel.isVisible)
            // Late activity reverts a fired, unattended launch show inside the window.
            AutomationBridge.onActivity?()
            check("late-activity-reverts-unattended-show", !panel.isVisible)
            // A panel the user interacted with is never reverted.
            delegate.armLaunchShow()
            try? await Task.sleep(nanoseconds: 350_000_000)
            sendKey(124) // right arrow: real interaction, no navigation side effect at root
            AutomationBridge.onActivity?()
            check("late-activity-keeps-interacted-panel", panel.isVisible)
            // Outside the window a manual launch's panel is left alone.
            delegate.armLaunchShow()
            try? await Task.sleep(nanoseconds: 350_000_000)
            delegate.unattendedShowAt = Date().addingTimeInterval(-60)
            AutomationBridge.onActivity?()
            check("late-activity-outside-window-keeps-panel", panel.isVisible)

            // Long-running app: a reopen or second-instance request right after intent activity
            // comes from the automation (Shortcuts) and is skipped while the setting is off.
            panel.hide()
            AutomationBridge.onActivity?()
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            check("reopen-after-activity-stays-hidden", !panel.isVisible)
            delegate.showPanelFromSecondInstance()
            check("second-instance-after-activity-stays-hidden", !panel.isVisible)
            // Without recent activity both still show the panel.
            delegate.lastAutomationActivity = Date().addingTimeInterval(-60)
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            check("reopen-without-activity-shows", panel.isVisible)
            // Activity just after a reopen show reverts it, however long the app has run.
            AutomationBridge.onActivity?()
            check("activity-after-reopen-reverts", !panel.isVisible)
            delegate.lastAutomationActivity = Date().addingTimeInterval(-60)
            delegate.showPanelFromSecondInstance()
            check("second-instance-without-activity-shows", panel.isVisible)
            AutomationBridge.onActivity?()
            check("activity-after-second-instance-reverts", !panel.isVisible)
            // Setting on: the automation may show the panel, so a reopen is not skipped.
            model.toggleAutomationPanel()
            AutomationBridge.onActivity?()
            _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            check("reopen-after-activity-setting-on-shows", panel.isVisible)
            model.toggleAutomationPanel()
            delegate.lastAutomationActivity = nil
            delegate.unattendedShowAt = nil

            // Shortcuts reopens the app just before the intent arrives: with the setting off that
            // reopen never shows the panel (no flash); a launcher's or the Dock's reopen still does.
            panel.hide()
            delegate.handleReopen(sender: "BackgroundShortcutRunner")
            check("shortcuts-reopen-stays-hidden", !panel.isVisible)
            delegate.handleReopen(sender: "com.example.launcher")
            check("other-sender-reopen-shows", panel.isVisible)
            panel.hide()
            model.toggleAutomationPanel()
            delegate.handleReopen(sender: "BackgroundShortcutRunner")
            check("shortcuts-reopen-setting-on-shows", panel.isVisible)
            model.toggleAutomationPanel()
            delegate.unattendedShowAt = nil
        } else {
            check("intent-launch-guard-delegate", false)
        }

        // Restore the state the lifecycle phase left: test network neither joined nor saved.
        model.automationDisconnect(id: testNetworkID)
        await wait("automation-cleanup-saved") {
            self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
        model.backend.forget(testNetworkID)
        await wait("automation-cleanup-forgotten") {
            !self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
        model.resetToRoot()
    }

    /// Truncated-tile reveal: truncation detection/aggregation and the keyboard-selection detail
    /// bar in the live panel. Fake service only (seeds a long-name network with a long DNS domain).
    /// Truncation and the bar are asserted through `PanelRootView` debug seams (the offscreen NSView
    /// subtree exposes neither SwiftUI accessibility identifiers nor `.help` tooltips).
    private func runTruncationPhase(_ fake: FakeZeroTierService) async {
        let longID = "fedcba9876543210"
        let longName = "a-very-long-network-name-that-truncates"
        let longDomain = "managed.dns.domain.that.is.long.enough.to.overflow.the.tile"
        fake.seedConnected(id: longID, name: longName, overrides: ["dns": ["domain": longDomain]])
        await wait("truncation-net-listed", timeout: 10) {
            self.model.snapshot.state.networks.contains { $0.id == longID }
        }
        model.resetToRoot()
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard let longIndex = model.visibleTiles.firstIndex(where: { $0.id == "net-\(longID)" }),
              let fittingIndex = model.visibleTiles.firstIndex(where: { $0.id == "about" })
        else {
            check("truncation-tiles-present", false, "ids=\(model.visibleTiles.map(\.id))")
            return
        }

        // Detection + aggregation: the long grid tile reports truncated, a fitting tile does not.
        model.selectedIndex = longIndex
        try? await Task.sleep(nanoseconds: 450_000_000)
        check("truncation-detected-long-tile", PanelRootView.debugTruncation["net-\(longID)"] == true,
              "map=\(PanelRootView.debugTruncation)")
        check("truncation-fitting-tile-not-flagged",
              PanelRootView.debugTruncation["about"] != true)

        // Detail bar follows the keyboard selection and renders pixels.
        check("detail-bar-on-truncated-selection", PanelRootView.debugDetailBarID == "net-\(longID)",
              "bar=\(PanelRootView.debugDetailBarID ?? "nil")")
        var withBar: NSBitmapImageRep?
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            withBar = capture(hosting)
        }
        model.selectedIndex = fittingIndex
        try? await Task.sleep(nanoseconds: 450_000_000)
        check("detail-bar-hidden-on-fitting-selection", PanelRootView.debugDetailBarID == nil)
        if let hosting = panel.contentViewForTesting, let before = withBar {
            hosting.layoutSubtreeIfNeeded()
            if let after = capture(hosting) {
                let diff = differingPixels(before, after)
                check("detail-bar-renders-pixels", diff > 200, "diff=\(diff)")
            }
            // Footer hints stay rendered below the bar (bottom band still has pixels).
            check("footer-hints-render-with-bar", renderedPixelCount(hosting) > 10_000)
        }

        // Hover does not drive the bar: with selection on the fitting tile (bar hidden), hover the
        // long tile and confirm the bar stays hidden. A tracking-area hover needs real focus, so the
        // synthesized event is only sent in focus mode; background mode skips it (the selection-driven
        // checks above already prove the bar follows selection, not the pointer).
        if background {
            skip("hover-does-not-drive-bar", "hover needs real focus (background mode)")
        } else if let hosting = panel.contentViewForTesting, let window = hosting.window,
                  let frame = PanelRootView.debugTileFrames["net-\(longID)"], frame.width > 0 {
            let center = CGPoint(x: frame.midX, y: hosting.bounds.height - frame.midY)
            let before = capture(hosting)
            if let event = NSEvent.mouseEvent(
                with: .mouseEntered, location: center, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                NSApp.sendEvent(event)
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            hosting.layoutSubtreeIfNeeded()
            let landed = before.flatMap { b in capture(hosting).map { differingPixels(b, $0) } } ?? 0
            if landed > 20 {
                check("hover-does-not-drive-bar", PanelRootView.debugDetailBarID == nil,
                      "bar=\(PanelRootView.debugDetailBarID ?? "nil")")
            } else {
                skip("hover-does-not-drive-bar", "hover not deliverable (diff=\(landed))")
            }
        } else {
            skip("hover-does-not-drive-bar", "no tile frame available")
        }

        // Bar returns when the truncated tile is reselected.
        model.selectedIndex = longIndex
        try? await Task.sleep(nanoseconds: 450_000_000)
        check("detail-bar-returns-on-reselect", PanelRootView.debugDetailBarID == "net-\(longID)")

        // Zoom gate: drill into the long network and zoom its long DNS-domain status tile.
        model.push(.network(id: longID))
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let dnsIndex = model.visibleTiles.firstIndex(where: { $0.id == "dns-\(longID)" }) {
            model.selectedIndex = dnsIndex
            try? await Task.sleep(nanoseconds: 450_000_000)
            check("detail-bar-on-truncated-status-tile", PanelRootView.debugDetailBarID == "dns-\(longID)",
                  "bar=\(PanelRootView.debugDetailBarID ?? "nil")")
            model.executeSelected() // zooms the status tile
            try? await Task.sleep(nanoseconds: 400_000_000)
            check("detail-bar-hidden-while-zoomed",
                  model.zoomedTileID == "dns-\(longID)" && PanelRootView.debugDetailBarID == nil)
            check("truncation-entry-survives-zoom", PanelRootView.debugTruncation["dns-\(longID)"] == true)
            sendKey(53) // esc unzooms
            try? await Task.sleep(nanoseconds: 450_000_000)
            check("detail-bar-returns-after-unzoom",
                  model.zoomedTileID == nil && PanelRootView.debugDetailBarID == "dns-\(longID)")
        } else {
            check("truncation-dns-tile-present", false, "ids=\(model.visibleTiles.map(\.id))")
        }
        model.pop() // back to root

        // Join-dialog gate.
        model.resetToRoot()
        model.selectedIndex = longIndex
        try? await Task.sleep(nanoseconds: 450_000_000)
        if let joinTile = model.visibleTiles.first(where: { $0.id == "join-prompt" }) {
            model.execute(joinTile)
            try? await Task.sleep(nanoseconds: 400_000_000)
            check("detail-bar-hidden-while-join-dialog",
                  model.joinDialog != nil && PanelRootView.debugDetailBarID == nil)
            sendKey(53)
            try? await Task.sleep(nanoseconds: 400_000_000)
            model.selectedIndex = longIndex
            try? await Task.sleep(nanoseconds: 450_000_000)
            check("detail-bar-returns-after-join-dialog",
                  model.joinDialog == nil && PanelRootView.debugDetailBarID == "net-\(longID)")
        }

        // Leave a clean root with a fitting selection so downstream checks see no bar.
        model.resetToRoot()
        model.selectedIndex = fittingIndex
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// Service unreachable: pulsing waiting tile, dismissible overlay, auto-close on recovery.
    /// Fake service only (drops connections, then restores them).
    private func runServiceWaitPhase(_ fake: FakeZeroTierService) async {
        fake.setDropConnections(true)
        await wait("service-down-checked", timeout: 15) {
            self.model.snapshot.checked && !self.model.snapshot.online
        }
        model.resetToRoot()
        check("service-wait-overlay-on-show", model.connectingOverlay)
        check("service-wait-overlay-tile",
              model.connectingOverlayTile?.title == "Waiting for ZeroTier service…"
              && model.connectingOverlayTile?.connecting == true)

        sendKey(53) // esc dismisses only the overlay; the panel stays open on the root
        check("service-wait-esc-dismisses-only",
              !model.connectingOverlay && model.currentScreen == .root && panel.isVisible)
        check("service-wait-root-usable",
              model.visibleTiles.contains { $0.id == "about" }
              && model.visibleTiles.contains { $0.id == "quit" }
              && model.visibleTiles.indices.contains(model.selectedIndex)
              && !model.visibleTiles[model.selectedIndex].disabled)
        check("service-wait-waiting-tile-connecting",
              model.visibleTiles.first { $0.id == "waiting" }?.connecting == true)
        try? await Task.sleep(nanoseconds: 400_000_000) // let the scrim fade-out finish
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            let drift = await pixelDrift(hosting)
            NSLog("SELFTEST service-wait-pulse drift=%d", drift)
            check("service-wait-tile-pulses", drift > 50, "drift=\(drift)")
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("service-wait-dismissal-sticks", !model.connectingOverlay)

        model.resetToRoot()
        check("service-wait-overlay-reraised-on-reshow", model.connectingOverlay)
        model.query = "ab"
        sendKey(51) // backspace dismisses without editing the query
        check("service-wait-backspace-dismisses-only",
              !model.connectingOverlay && model.query == "ab" && model.currentScreen == .root)
        model.resetToRoot()
        sendKey(36) // enter dismisses and executes nothing
        check("service-wait-enter-dismisses-only",
              !model.connectingOverlay && model.currentScreen == .root && panel.isVisible)
        model.resetToRoot()
        sendKey(125) // arrows dismiss, then move selection
        check("service-wait-arrow-dismisses", !model.connectingOverlay)

        model.resetToRoot()
        check("service-wait-overlay-before-recovery", model.connectingOverlay)
        fake.setDropConnections(false)
        await wait("service-recovered", timeout: 15) { self.model.snapshot.online }
        check("service-wait-overlay-auto-clears", !model.connectingOverlay)
        check("service-wait-waiting-tile-gone",
              !model.visibleTiles.contains { $0.id == "waiting" })
        model.resetToRoot()
    }

    private static let keyCodes: [Character: UInt16] = [
        "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3,
        "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    ]

    /// Types through the real key monitor and first responder, one key event per character.
    private func typeKeys(_ text: String) async {
        if background { // no key window: put the characters where the focused field would
            for ch in text {
                if let dialog = model.joinDialog {
                    model.setJoinInput(dialog.input + String(ch))
                } else {
                    model.query += String(ch)
                }
            }
            return
        }
        for ch in text {
            guard let code = Self.keyCodes[ch] else { continue }
            sendKey(code, characters: String(ch))
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Join New Network dialog end to end: tile -> dialog -> typed ID -> Enter -> fake service.
    /// Leaves `testNetworkID` joined and held in REQUESTING_CONFIGURATION for the next phase.
    private func runJoinDialogPhase(_ fake: FakeZeroTierService) async {
        fake.setConnectDelay(nil)
        fake.resetRequests()
        model.resetToRoot()
        let joinPosts = { fake.requests.filter { $0 == "POST /network/\(self.testNetworkID)" }.count }

        // Opens from the tile; nothing is sent.
        guard let tile = model.visibleTiles.first(where: { $0.id == "join-prompt" }) else {
            check("join-dialog-tile-present", false)
            return
        }
        model.execute(tile)
        try? await Task.sleep(nanoseconds: 400_000_000)
        check("join-dialog-opens", model.joinDialog == JoinDialog())
        check("join-dialog-sends-nothing-on-open", joinPosts() == 0)
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            check("join-dialog-renders", renderedPixelCount(hosting) > 0)
        }
        check("join-dialog-field-is-first-responder",
              panel.contentViewForTesting?.window?.firstResponder is NSText)

        // Modal: arrows do not move the tile selection.
        let selBefore = model.selectedIndex
        sendKey(125)
        check("join-dialog-arrows-inert", model.selectedIndex == selBefore && model.joinDialog != nil)

        // Typing reaches the field and is sanitized; backspace edits instead of closing.
        await typeKeys("1234")
        check("join-dialog-typing-reaches-field", model.joinDialog?.input == "1234",
              "input=\(model.joinDialog?.input ?? "nil")")
        if background {
            // No field editor to delete characters; only check that the key never closes the dialog.
            sendKey(51, characters: "\u{7f}")
            check("join-dialog-backspace-does-not-close", model.joinDialog != nil)
            skip("join-dialog-backspace-edits", "needs the real text field")
            skip("join-dialog-backspace-empty-keeps-dialog", "needs the real text field")
            model.setJoinInput("")
        } else {
            sendKey(51, characters: "\u{7f}") // backspace
            check("join-dialog-backspace-edits",
                  model.joinDialog?.input == "123" && model.joinDialog != nil)
            for _ in 0..<3 { sendKey(51, characters: "\u{7f}") }
            sendKey(51, characters: "\u{7f}") // backspace on an empty field
            check("join-dialog-backspace-empty-keeps-dialog", model.joinDialog?.input == "")
        }
        model.setJoinInput("1234-5678-90AB-CDE") // pasted, 15 hex digits
        check("join-dialog-paste-sanitized", model.joinDialog?.input == "1234567890abcde")

        // Incomplete ID cannot be submitted.
        sendKey(36)
        check("join-dialog-incomplete-blocks-enter", model.joinDialog != nil && joinPosts() == 0)

        // Esc cancels with no side effects.
        sendKey(53)
        check("join-dialog-esc-cancels",
              model.joinDialog == nil && joinPosts() == 0 && model.currentScreen == .root && panel.isVisible)

        // Full ID through real keys; a held Enter joins exactly once.
        try? await Task.sleep(nanoseconds: 300_000_000)
        model.execute(tile)
        try? await Task.sleep(nanoseconds: 300_000_000)
        await typeKeys(testNetworkID)
        check("join-dialog-complete-id-typed", model.joinDialog?.isValid == true,
              "input=\(model.joinDialog?.input ?? "nil") responder=\(String(describing: panel.contentViewForTesting?.window?.firstResponder))")
        sendKey(36)
        sendKey(36, isRepeat: true)
        sendKey(36, isRepeat: true)
        check("join-dialog-enter-closes", model.joinDialog == nil)
        check("join-dialog-joining-tile-immediate", model.joiningIDs.contains(testNetworkID))
        await wait("join-dialog-listed-by-service") {
            self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }
        check("join-dialog-single-post", joinPosts() == 1, "posts=\(joinPosts())")
        check("join-dialog-repeat-did-not-reopen", model.joinDialog == nil)

        // Already joined: message, dialog stays, no second request.
        try? await Task.sleep(nanoseconds: 300_000_000)
        model.selectedIndex = model.visibleTiles.firstIndex { $0.id == "join-prompt" } ?? 0
        model.execute(tile)
        try? await Task.sleep(nanoseconds: 300_000_000)
        await typeKeys(testNetworkID)
        sendKey(36)
        check("join-dialog-already-joined-stays-open",
              model.joinDialog?.message == "Already joined" && joinPosts() == 1)
        sendKey(53)
        check("join-dialog-closed-after-already-joined", model.joinDialog == nil)
        model.resetToRoot()
    }

    /// A connection that never completes can be abandoned with Disconnect. Fake service only.
    /// Cleans up after itself (forgets the saved entry) so later phases see the same state.
    private func runAbandonConnectionPhase(_ fake: FakeZeroTierService) async {
        let id = "feedfacecafe0001"
        model.resetToRoot()
        fake.seedConnected(id: id, name: "stuck-net")
        fake.setStatus(id, "REQUESTING_CONFIGURATION")
        await wait("abandon-network-listed-connecting") {
            self.model.network(id)?.status == "REQUESTING_CONFIGURATION"
        }
        model.push(.network(id: id))
        model.dismissConnectingOverlay()
        try? await Task.sleep(nanoseconds: 300_000_000)
        let selected = model.visibleTiles.indices.contains(model.selectedIndex)
            ? model.visibleTiles[model.selectedIndex] : nil
        check("abandon-disconnect-is-default-selection", selected?.id == "disconnect-\(id)")

        sendKey(36) // enter on Disconnect opens the confirmation and sends nothing
        check("abandon-enter-opens-dialog", model.pendingConfirmation != nil)
        check("abandon-no-delete-before-confirm", fake.network(id) != nil)
        sendKey(53) // esc cancels; the attempt keeps running
        check("abandon-cancel-keeps-attempt",
              model.pendingConfirmation == nil && fake.network(id) != nil
              && model.currentScreen == .network(id: id))

        sendKey(36)
        sendKey(36) // enter on the focused confirm button
        await wait("abandon-network-removed-from-service") { fake.network(id) == nil }
        await wait("abandon-settings-saved") { self.model.savedNetwork(id) != nil }
        check("abandon-returns-to-root", model.currentScreen == .root)

        // Cleanup: forget the saved entry.
        model.push(.saved(id: id))
        if let forget = model.visibleTiles.first(where: { $0.id == "forget-\(id)" }) {
            model.execute(forget)
            model.confirmPending()
        }
        await wait("abandon-cleanup-forgotten") { self.model.savedNetwork(id) == nil }
        model.resetToRoot()
    }

    /// cmd+, and the Settings screen. Read-only: no toggle is flipped, so it is safe in live mode too.
    private func runSettingsShortcutChecks() async {
        model.resetToRoot()
        sendKey(43, characters: ",", modifiers: [.command])
        check("settings-cmd-comma-opens",
              model.currentScreen == .settings && model.query.isEmpty,
              "screen=\(model.currentScreen) query=\(model.query)")
        check("settings-breadcrumb", model.breadcrumb == ["myZT", "Settings"])
        check("settings-five-toggle-tiles",
              model.visibleTiles.count == 5 && model.visibleTiles.allSatisfy(\.isToggle),
              "tiles=\(model.visibleTiles.map(\.id))")
        check("settings-section-labeled",
              model.visibleSections.map(\.label) == ["STARTUP", "AUTOMATION", "NOTIFICATIONS"])
        // Read-only in both modes: the live smoke run never activates the login-item toggle.
        check("settings-start-at-login-tile",
              model.visibleTiles.contains { $0.id == "start-at-login" && $0.isToggle })
        if let tile = model.visibleTiles.first(where: { $0.id == "start-at-login" }) {
            check("settings-start-at-login-reflects-state",
                  tile.toggleOn == model.isLoginItemEnabled
                  && tile.subtitle.hasPrefix(model.isLoginItemEnabled ? "On" : "Off"),
                  "tile=\(tile.subtitle) enabled=\(model.isLoginItemEnabled)")
        }
        check("settings-automation-panel-tile",
              model.visibleTiles.contains { $0.id == "setting-automation-panel" && $0.isToggle })
        if let tile = model.visibleTiles.first(where: { $0.id == "setting-automation-panel" }) {
            check("settings-automation-panel-reflects-state",
                  tile.toggleOn == model.isAutomationPanelEnabled
                  && tile.subtitle.hasPrefix(model.isAutomationPanelEnabled ? "On" : "Off"),
                  "tile=\(tile.subtitle) enabled=\(model.isAutomationPanelEnabled)")
        }
        if let hosting = panel.contentViewForTesting {
            try? await Task.sleep(nanoseconds: 300_000_000)
            hosting.layoutSubtreeIfNeeded()
            check("settings-view-renders-pixels", renderedPixelCount(hosting) > 10_000)
        }
        sendKey(43, characters: ",", modifiers: [.command])
        check("settings-cmd-comma-again-is-noop", model.stack == [.root, .settings])
        sendKey(53) // esc goes up
        check("settings-esc-returns-to-root", model.currentScreen == .root && panel.isVisible)

        sendKey(43, characters: ",", modifiers: [.command, .shift])
        check("settings-cmd-shift-comma-ignored", model.currentScreen == .root)

        model.openJoinDialog()
        sendKey(43, characters: ",", modifiers: [.command])
        check("settings-ignored-with-join-dialog",
              model.currentScreen == .root && model.joinDialog != nil && model.joinDialog?.input == "")
        sendKey(53)
        check("settings-join-dialog-closed", model.joinDialog == nil)

        // Root tile reaches the same screen.
        if let tile = model.visibleTiles.first(where: { $0.id == "settings" }) {
            model.execute(tile)
            check("settings-root-tile-opens", model.currentScreen == .settings)
        } else {
            check("settings-root-tile-opens", false, "no settings tile at root")
        }
        model.resetToRoot()
    }

    /// Toggles, permission flow and routing by panel visibility. Fake service and recording
    /// notifier only: the real Notification Center and the user's preferences are never touched.
    private func runNotificationPhase(_ fake: FakeZeroTierService) async {
        guard let recorder = model.notifier as? RecordingNotifier else {
            check("notify-hermetic-notifier", false, "model does not use the recording notifier")
            return
        }
        let id = "5e1f7e57c0ffee01"
        let id2 = "5e1f7e57c0ffee02"
        fake.setConnectDelay(nil)

        check("notify-all-off-by-default",
              NotificationEvent.allCases.allSatisfy { !model.isNotificationEnabled($0) })
        check("notify-no-prompt-before-opt-in", recorder.authorizationRequests == 0)

        // Automation Show Panel toggle: a plain flip with no permission flow (hermetic only).
        check("automation-panel-off-by-default", !model.isAutomationPanelEnabled)
        model.openSettings()
        if let tile = model.visibleTiles.first(where: { $0.id == "setting-automation-panel" }) {
            model.execute(tile)
            check("automation-panel-flips-on", model.isAutomationPanelEnabled
                  && model.visibleTiles.first { $0.id == "setting-automation-panel" }?.toggleOn == true)
            if let onTile = model.visibleTiles.first(where: { $0.id == "setting-automation-panel" }) {
                model.execute(onTile)
            }
            check("automation-panel-flips-back-off", !model.isAutomationPanelEnabled)
        } else {
            check("automation-panel-flips-on", false, "no automation tile in Settings")
        }
        check("automation-panel-flip-no-permission", recorder.authorizationRequests == 0)
        model.resetToRoot()

        // Turn all three on through the Settings tiles. Tiles are executed directly (the key path is
        // covered by the shortcut checks), so a stray focus loss cannot swallow the input.
        await ensurePanelVisible()
        model.resetToRoot()
        model.openSettings()
        for event in NotificationEvent.allCases {
            if let tile = model.visibleTiles.first(where: { $0.id == "setting-\(event.rawValue)" }) {
                model.execute(tile)
            }
            await wait("notify-\(event.rawValue)-turned-on") { self.model.isNotificationEnabled(event) }
        }
        check("notify-permission-asked-exactly-once", recorder.authorizationRequests == 1,
              "requests=\(recorder.authorizationRequests)")
        check("notify-toggle-tiles-show-on",
              model.visibleTiles.filter { if case .setting = $0.kind { return true }; return false }
                  .allSatisfy { $0.toggleOn && $0.subtitle.hasPrefix("On") })

        // Panel hidden: events become system notifications.
        panel.hide()
        var posts = recorder.posts.count
        model.backend.join(id)
        await wait("notify-network-listed") { self.model.network(id) != nil }
        fake.connectNow(id)
        await wait("notify-hidden-connected-posts") { recorder.posts.count == posts + 1 }
        check("notify-connected-body", recorder.posts.last?.body.hasPrefix("Connected to") == true,
              recorder.posts.last?.body ?? "")
        posts = recorder.posts.count
        fake.requireAuthentication(id: id, url: "https://login.example.com/zt?code=selftest")
        await wait("notify-hidden-auth-posts") { recorder.posts.count == posts + 1 }
        check("notify-auth-body", recorder.posts.last?.body.contains(id) == true)
        try? await Task.sleep(nanoseconds: 3_000_000_000) // many polls later: still exactly one
        check("notify-auth-once-per-episode", recorder.posts.count == posts + 1)
        posts = recorder.posts.count
        model.backend.disconnect(id)
        await wait("notify-hidden-disconnected-posts") { recorder.posts.count == posts + 1 }
        check("notify-disconnected-body", recorder.posts.last?.body.hasPrefix("Disconnected from") == true,
              recorder.posts.last?.body ?? "")
        check("notify-hidden-no-toast", model.toast == nil)
        model.backend.forget(id)

        // Panel visible: toast only, never a notification.
        await ensurePanelVisible()
        posts = recorder.posts.count
        model.backend.join(id2)
        await wait("notify-visible-network-listed") { self.model.network(id2) != nil }
        await ensurePanelVisible()
        fake.connectNow(id2)
        await wait("notify-visible-connected-toast") { self.model.toast?.hasPrefix("Connected to") == true }
        check("notify-visible-connected-no-post", recorder.posts.count == posts)
        await ensurePanelVisible()
        model.backend.disconnect(id2)
        await wait("notify-visible-disconnected-toast") { self.model.toast?.hasPrefix("Disconnected from") == true }
        check("notify-visible-disconnected-no-post", recorder.posts.count == posts)
        model.backend.forget(id2)

        // Panel hidden with the toggle off: nothing.
        model.openSettings()
        if let tile = model.visibleTiles.first(where: { $0.id == "setting-disconnected" }) {
            model.execute(tile)
        }
        check("notify-disconnected-turned-off", !model.isNotificationEnabled(.disconnected))
        panel.hide()
        posts = recorder.posts.count
        model.backend.join(id)
        await wait("notify-off-network-listed") { self.model.network(id) != nil }
        model.backend.disconnect(id)
        await wait("notify-off-network-removed") { self.model.network(id) == nil }
        try? await Task.sleep(nanoseconds: 800_000_000)
        check("notify-hidden-and-off-posts-nothing", recorder.posts.count == posts)
        model.backend.forget(id)

        // Leave things as the later phases expect.
        for event in NotificationEvent.allCases where model.isNotificationEnabled(event) {
            model.toggleNotification(event)
        }

        // Permission denied: the toggle stays off and a dialog offers System Settings.
        await ensurePanelVisible()
        recorder.state = .denied
        model.resetToRoot()
        model.openSettings()
        let opened = recorder.settingsOpened
        if let tile = model.visibleTiles.first(where: { $0.id == "setting-connected" }) {
            model.execute(tile)
        }
        await wait("notify-blocked-dialog-shown") { self.model.pendingConfirmation?.kind == .blockedNotifications }
        check("notify-blocked-dialog-title", model.confirmationTile?.title == "Notifications are blocked")
        check("notify-blocked-confirm-label", model.pendingConfirmation?.confirmLabel == "Open Settings")
        check("notify-blocked-toggle-stays-off", !model.isNotificationEnabled(.connected))
        model.cancelConfirmation()
        check("notify-blocked-cancel-opens-nothing", recorder.settingsOpened == opened)
        if let tile = model.visibleTiles.first(where: { $0.id == "setting-connected" }) {
            model.execute(tile)
        }
        await wait("notify-blocked-dialog-shown-again") { self.model.pendingConfirmation?.kind == .blockedNotifications }
        model.activateConfirmationFocus() // focus starts on Open Settings
        check("notify-blocked-open-settings-called-once", recorder.settingsOpened == opened + 1)
        check("notify-blocked-stays-on-settings-and-off",
              model.currentScreen == .settings && !model.isNotificationEnabled(.connected))
        recorder.state = .granted
        model.resetToRoot()
        await ensurePanelVisible()
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// Start at Login toggle, approval dialog and external-state refresh through the real tiles.
    /// Fake manager only: the real login-item database is never touched.
    private func runLoginItemPhase() async {
        guard let manager = model.loginItem as? FakeLoginItemManager else {
            check("login-hermetic-manager", false, "model does not use the fake login-item manager")
            return
        }
        await ensurePanelVisible()
        model.resetToRoot()
        model.openSettings()

        func loginTile() -> Tile? { model.visibleTiles.first { $0.id == "start-at-login" } }

        check("login-off-by-default",
              loginTile()?.toggleOn == false && loginTile()?.subtitle.hasPrefix("Off") == true
              && manager.registerCalls == 0)

        // On through the real tile, then Off again.
        if let tile = loginTile() { model.execute(tile) }
        check("login-enable-registers-once", manager.registerCalls == 1 && model.isLoginItemEnabled)
        check("login-tile-shows-on",
              loginTile()?.toggleOn == true && loginTile()?.subtitle.hasPrefix("On") == true)
        if let tile = loginTile() { model.execute(tile) }
        check("login-disable-unregisters-once",
              manager.unregisterCalls == 1 && !model.isLoginItemEnabled)
        check("login-tile-shows-off",
              loginTile()?.toggleOn == false && loginTile()?.subtitle.hasPrefix("Off") == true)

        // Approval needed: confirmation dialog, toggle stays Off, Open Settings opens the pane.
        manager.stateAfterRegister = .requiresApproval
        let opened = manager.settingsOpened
        if let tile = loginTile() { model.execute(tile) }
        check("login-approval-dialog-shown",
              model.pendingConfirmation?.kind == .blockedLoginItem
              && model.confirmationFocus == .confirm)
        check("login-approval-dialog-title",
              model.confirmationTile?.title == "Login item needs approval")
        check("login-approval-confirm-label", model.pendingConfirmation?.confirmLabel == "Open Settings")
        check("login-approval-toggle-stays-off", !model.isLoginItemEnabled)
        model.cancelConfirmation()
        check("login-approval-cancel-opens-nothing", manager.settingsOpened == opened)
        if let tile = loginTile() { model.execute(tile) }
        check("login-approval-dialog-shown-again",
              model.pendingConfirmation?.kind == .blockedLoginItem)
        model.activateConfirmationFocus() // focus starts on Open Settings
        check("login-approval-open-settings-called-once", manager.settingsOpened == opened + 1)
        check("login-approval-stays-on-settings-and-off",
              model.currentScreen == .settings && !model.isLoginItemEnabled)

        // Enabling after the user approved in System Settings works without a dialog.
        manager.stateAfterRegister = .enabled
        manager.state = .notRegistered
        model.resetToRoot()
        model.openSettings()
        if let tile = loginTile() { model.execute(tile) }
        check("login-enable-after-approval-no-dialog",
              model.isLoginItemEnabled && model.pendingConfirmation == nil)

        // External changes (System Settings) are picked up on panel show and Settings entry.
        manager.state = .notRegistered
        panel.hide()
        panel.show()
        try? await Task.sleep(nanoseconds: 300_000_000)
        model.openSettings()
        check("login-external-disable-seen-on-show",
              !model.isLoginItemEnabled && loginTile()?.toggleOn == false)
        manager.state = .enabled
        let registers = manager.registerCalls
        model.resetToRoot()
        model.openSettings()
        check("login-external-enable-seen-on-settings-entry",
              model.isLoginItemEnabled && loginTile()?.toggleOn == true)
        check("login-external-enable-no-register-call", manager.registerCalls == registers)

        // Leave things as the later phases expect: registered nowhere, toggle Off.
        if let tile = loginTile() { model.execute(tile) }
        check("login-cleanup-off", !model.isLoginItemEnabled && manager.state == .notRegistered)
        model.resetToRoot()
        await ensurePanelVisible()
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// The panel hides itself on any focus loss, which can happen spuriously under automation.
    /// Re-show it so routing checks start from the state they name.
    private func ensurePanelVisible() async {
        guard !panel.isVisible else { return }
        NSLog("SELFTEST note panel was hidden by a focus loss; re-showing")
        panel.show()
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// Join, connecting visuals, lockout and the connect transition. Fake service only.
    private func runConnectingPhase(_ fake: FakeZeroTierService) async {
        // Join-by-typing against the fake service with a synthetic ID. Hold the network in
        // connecting so the visuals and submenu lockout can be inspected.
        // The join itself already ran through the join dialog (runJoinDialogPhase); the typing
        // shortcut still has to surface its tile.
        model.query = testNetworkID
        check("join-tile-first", model.visibleTiles[model.selectedIndex].kind == .join(id: testNetworkID))
        model.query = ""
        try? await Task.sleep(nanoseconds: 400_000_000) // let the join dialog's fade-out finish
        await wait("join-listed-by-service") {
            self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }

        // Connecting state: the fake holds the network in REQUESTING_CONFIGURATION.
        await wait("synthetic-connecting-status") {
            self.model.network(self.testNetworkID)?.status == "REQUESTING_CONFIGURATION"
        }
        check("root-tile-connecting",
              model.visibleTiles.first { $0.id == "net-\(testNetworkID)" }?.connecting == true)
        var plainRootBrightness = -1.0
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            plainRootBrightness = meanBrightness(hosting)
            let drift = await pixelDrift(hosting)
            NSLog("SELFTEST connecting-pulse drift=%d", drift)
            check("connecting-tile-pulses", drift > 50, "drift=\(drift)")
        }

        // Submenu lockout with the establishing-connection overlay.
        model.push(.network(id: testNetworkID))
        check("connecting-overlay-on-entry", model.connectingOverlay)
        let drill = model.visibleTiles
        check("drill-has-four-toggles", drill.filter(\.isToggle).count == 4)
        check("drill-has-disconnect", drill.contains { $0.id == "disconnect-\(testNetworkID)" })
        check("connecting-lockout",
              drill.filter { ($0.role == .action || $0.kind.isCopy) && $0.id != "disconnect-\(testNetworkID)" }
                  .allSatisfy { $0.disabled && $0.connecting })
        if let live = drill.first(where: { $0.id == "disconnect-\(testNetworkID)" }) {
            check("connecting-disconnect-stays-live", !live.disabled && !live.connecting)
        }
        check("connecting-info-readable",
              drill.filter { $0.kind == .info }.allSatisfy { !$0.disabled })
        let drillSections = model.visibleSections
        check("drill-sections-separated",
              drillSections.map(\.label) == ["ACTIONS", "STATUS"]
              && drillSections[0].tiles.allSatisfy { $0.role == .action }
              && drillSections[1].tiles.allSatisfy { $0.role == .status },
              "labels=\(drillSections.map(\.label))")
        if let hosting = panel.contentViewForTesting {
            try? await Task.sleep(nanoseconds: 400_000_000) // let the scrim fade-in settle
            hosting.layoutSubtreeIfNeeded()
            let overlayBrightness = meanBrightness(hosting)
            check("overlay-scrim-dims-background",
                  overlayBrightness >= 0 && plainRootBrightness > 0
                  && overlayBrightness < plainRootBrightness * 0.85,
                  "plain=\(plainRootBrightness) overlay=\(overlayBrightness)")
            check("drill-renders-within-panel",
                  hosting.frame.width == 720 && hosting.frame.height == 520
                  && renderedPixelCount(hosting) > 10_000,
                  "frame=\(hosting.frame) pixels=\(renderedPixelCount(hosting))")
        }
        sendKey(53) // esc dismisses only the overlay, stays in the submenu
        check("esc-dismisses-overlay-only",
              !model.connectingOverlay && model.currentScreen == .network(id: testNetworkID)
              && panel.isVisible)
        var keyboardReachesStatus = false
        for _ in 0..<model.visibleTiles.count {
            sendKey(125) // down
            if model.visibleTiles[model.selectedIndex].role == .status { keyboardReachesStatus = true }
        }
        check("key-reaches-status-tiles", keyboardReachesStatus)
        check("key-skips-disabled-tiles", !model.visibleTiles[model.selectedIndex].disabled)

        model.pop()
        model.push(.network(id: testNetworkID))
        check("overlay-reappears-on-reentry", model.connectingOverlay)
        sendKey(36) // enter dismisses only the overlay, executes nothing
        check("enter-dismisses-overlay-only",
              !model.connectingOverlay && model.zoomedTileID == nil
              && model.currentScreen == .network(id: testNetworkID))
        model.pop()
        model.push(.network(id: testNetworkID))
        model.query = "copy"
        sendKey(51) // backspace dismisses the overlay without editing the query
        check("backspace-dismisses-overlay-keeps-query",
              !model.connectingOverlay && model.query == "copy"
              && model.currentScreen == .network(id: testNetworkID))
        model.query = ""
        if let info = model.visibleTiles.first(where: { $0.id == "status-\(testNetworkID)" }) {
            model.execute(info)
            check("info-zoom-works-while-connecting", model.zoomedTileID == info.id)
            sendKey(53)
            check("esc-unzooms-info-while-connecting",
                  model.zoomedTileID == nil && model.currentScreen == .network(id: testNetworkID))
        }

        // Real connect transition: the fake reports OK; toast, unlock and overlay auto-clear.
        model.pop()
        model.push(.network(id: testNetworkID))
        check("overlay-shown-before-connect", model.connectingOverlay)
        fake.connectNow(testNetworkID)
        await wait("synthetic-connected") {
            self.model.network(self.testNetworkID)?.status == "OK"
        }
        let connectedName = model.network(testNetworkID)?.name ?? ""
        check("connected-toast", model.toast == "Connected to \(connectedName)",
              "toast=\(model.toast ?? "nil")")
        check("connect-unlocks-tiles",
              model.visibleTiles.allSatisfy { !$0.disabled && !$0.connecting })
        check("overlay-auto-clears-on-connect", !model.connectingOverlay)
        model.pop()
    }

    /// Opens the confirmation dialog for a Disconnect or Forget tile and checks that nothing
    /// but an explicit confirm acts. Leaves a fresh dialog open for the caller to confirm.
    private func exerciseDialog(for tile: Tile, joined: Bool) async {
        let name = tile.title.lowercased()
        let screen = model.currentScreen
        let stillThere: () -> Bool = {
            joined ? self.model.network(self.testNetworkID) != nil
                   : self.model.savedNetwork(self.testNetworkID) != nil
        }
        model.selectedIndex = model.visibleTiles.firstIndex { $0.id == tile.id } ?? 0
        let selected = model.selectedIndex
        try? await Task.sleep(nanoseconds: 400_000_000)
        var plainBrightness = -1.0
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            plainBrightness = meanBrightness(hosting)
        }

        model.execute(tile)
        check("\(name)-opens-dialog", model.pendingConfirmation != nil && stillThere())
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            let dialogBrightness = meanBrightness(hosting)
            check("\(name)-dialog-scrim-dims-background",
                  dialogBrightness >= 0 && plainBrightness > 0 && dialogBrightness < plainBrightness * 0.85,
                  "plain=\(plainBrightness) dialog=\(dialogBrightness)")
            check("\(name)-dialog-renders", renderedPixelCount(hosting) > 10_000)
        }

        sendKey(53) // esc cancels only
        check("\(name)-esc-cancels",
              model.pendingConfirmation == nil && stillThere() && model.currentScreen == screen
              && model.selectedIndex == selected && panel.isVisible)

        model.execute(tile)
        sendKey(51) // backspace cancels only
        check("\(name)-backspace-cancels",
              model.pendingConfirmation == nil && stillThere() && model.currentScreen == screen)

        model.execute(tile)
        check("\(name)-focus-starts-on-confirm", model.confirmationFocus == .confirm)
        var beforeFocus: NSBitmapImageRep?
        if let hosting = panel.contentViewForTesting {
            hosting.layoutSubtreeIfNeeded()
            beforeFocus = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)
            if let rep = beforeFocus { hosting.cacheDisplay(in: hosting.bounds, to: rep) }
        }
        sendKey(123) // left moves focus to Cancel without cancelling
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let hosting = panel.contentViewForTesting, let before = beforeFocus,
           let after = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.layoutSubtreeIfNeeded()
            hosting.cacheDisplay(in: hosting.bounds, to: after)
            let changed = differingPixels(before, after)
            NSLog("SELFTEST focus-highlight changed pixels=%d", changed)
            check("\(name)-focus-highlight-redraws", changed > 50, "changed=\(changed)")
        }
        check("\(name)-left-focuses-cancel",
              model.pendingConfirmation != nil && model.confirmationFocus == .cancel && stillThere())
        sendKey(124) // right moves back to confirm
        check("\(name)-right-focuses-confirm",
              model.pendingConfirmation != nil && model.confirmationFocus == .confirm)
        sendKey(126) // up behaves like left
        sendKey(125) // down behaves like right
        check("\(name)-up-down-move-focus",
              model.pendingConfirmation != nil && model.confirmationFocus == .confirm && stillThere())
        sendKey(48) // tab switches to Cancel
        check("\(name)-tab-focuses-cancel",
              model.pendingConfirmation != nil && model.confirmationFocus == .cancel
              && model.query.isEmpty && stillThere())
        sendKey(48) // tab wraps back to confirm
        check("\(name)-tab-wraps-to-confirm",
              model.pendingConfirmation != nil && model.confirmationFocus == .confirm)
        sendKey(48, modifiers: .shift) // shift+tab also switches
        check("\(name)-shift-tab-switches",
              model.pendingConfirmation != nil && model.confirmationFocus == .cancel)
        sendKey(48, modifiers: .shift)
        check("\(name)-shift-tab-wraps",
              model.pendingConfirmation != nil && model.confirmationFocus == .confirm && stillThere())
        sendKey(123)
        sendKey(36) // enter on Cancel cancels without acting
        check("\(name)-enter-on-cancel-cancels",
              model.pendingConfirmation == nil && stillThere() && model.currentScreen == screen)
        model.execute(tile)
        check("\(name)-focus-resets-on-reopen",
              model.pendingConfirmation != nil && model.confirmationFocus == .confirm)
        sendKey(48) // tab to Cancel, then enter acts on the newly focused button
        sendKey(36)
        check("\(name)-enter-after-tab-cancels",
              model.pendingConfirmation == nil && stillThere() && model.currentScreen == screen)
        model.cancelConfirmation()

        model.selectedIndex = selected
        model.execute(tile)
        sendKey(36, isRepeat: true) // a held Enter never confirms
        check("\(name)-enter-repeat-ignored", model.pendingConfirmation != nil && stillThere())

        model.cancelConfirmation()
        model.execute(tile)
        model.query = "q" // typing changes the query, which cancels
        check("\(name)-typing-cancels", model.pendingConfirmation == nil && stillThere())
        model.query = ""
        model.selectedIndex = selected
        model.execute(tile)
        check("\(name)-dialog-ready-to-confirm", model.pendingConfirmation != nil)
    }

    /// Disconnect -> saved -> reconnect -> disconnect -> forget through the real tiles.
    /// Fake service only; the synthetic network reaches OK so Disconnect is enabled.
    private func runLifecycle(_ fake: FakeZeroTierService) async {
        fake.setConnectDelay(nil)
        model.resetToRoot()
        model.push(.network(id: testNetworkID))
        let networkName = model.network(testNetworkID)?.name ?? ""
        let disconnect = model.visibleTiles.first { $0.id == "disconnect-\(testNetworkID)" }
        check("disconnect-tile-enabled-when-connected", disconnect?.disabled == false)
        if let disconnect {
            await exerciseDialog(for: disconnect, joined: true)
            sendKey(36) // enter confirms
        }
        await wait("disconnect-removed") {
            !self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }
        check("disconnected-toast", model.toast == "Disconnected from \(networkName)",
              "toast=\(model.toast ?? "nil")")
        check("disconnect-returns-to-root", model.currentScreen == .root)
        await wait("disconnect-saved") {
            self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
        let savedOnDisk = (try? String(contentsOfFile: fake.paths.savedNetworksPath, encoding: .utf8)) ?? ""
        check("saved-file-compatible", savedOnDisk.contains(testNetworkID) && savedOnDisk.contains("settings"))
        model.resetToRoot()
        check("disconnected-tile-in-networks-section",
              model.visibleSections.first { $0.id == "networks" }?.tiles
                  .contains { $0.id == "saved-\(testNetworkID)" } == true)
        let disconnectedTile = model.visibleTiles.first { $0.id == "saved-\(testNetworkID)" }
        check("disconnected-tile-network-label", disconnectedTile?.title.hasPrefix("Network ") == true)
        check("disconnected-tile-marks-disconnected",
              disconnectedTile?.subtitle.contains("Disconnected") == true)
        model.query = "connect"
        check("connect-query-selects-disconnected",
              model.visibleTiles[model.selectedIndex].id == "saved-\(testNetworkID)")
        model.query = "network"
        check("network-query-selects-disconnected",
              model.visibleTiles[model.selectedIndex].id == "saved-\(testNetworkID)")
        model.query = ""
        if let savedTile = model.visibleTiles.first(where: { $0.id == "saved-\(testNetworkID)" }) {
            model.execute(savedTile)
            if let reconnect = model.visibleTiles.first(where: { $0.id == "reconnect-\(testNetworkID)" }) {
                model.execute(reconnect)
            }
        }
        await wait("reconnect-listed") {
            self.model.snapshot.state.networks.contains { $0.id == self.testNetworkID }
        }
        check("reconnected-tile-connecting",
              model.visibleTiles.first { $0.id == "net-\(testNetworkID)" }?.connecting == true)
        fake.connectNow(testNetworkID)
        await wait("reconnected-ok") {
            self.model.network(self.testNetworkID)?.status == "OK"
        }
        model.resetToRoot()
        model.push(.network(id: testNetworkID))
        if let again = model.visibleTiles.first(where: { $0.id == "disconnect-\(testNetworkID)" }) {
            model.execute(again)
            check("second-disconnect-also-asks", model.pendingConfirmation != nil)
            sendKey(36)
        }
        await wait("disconnect-again-saved") {
            self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
        model.resetToRoot()
        model.push(.saved(id: testNetworkID))
        check("saved-single-action-section",
              model.visibleSections.count == 1 && model.visibleSections[0].role == .action)
        if let forget = model.visibleTiles.first(where: { $0.id == "forget-\(testNetworkID)" }) {
            await exerciseDialog(for: forget, joined: false)
            sendKey(36) // enter confirms
        }
        await wait("forget-removed") {
            !self.model.snapshot.savedNetworks.contains { $0.id == self.testNetworkID }
        }
    }
}
