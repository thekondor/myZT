// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import SwiftUI

/// `--screenshots <dir>`: renders the panel into PNG files for the README. Always runs against
/// the fake service (dummy networks), so it never touches the real ZeroTier install. Rendering
/// goes through `bitmapImageRepForCachingDisplay`, which needs no Screen Recording permission.
@MainActor
final class Screenshots {
    private let model: AppModel
    private let panel: PanelController
    private let fake: FakeZeroTierService
    private let directory: String

    init(model: AppModel, panel: PanelController, fake: FakeZeroTierService, directory: String) {
        self.model = model
        self.panel = panel
        self.fake = fake
        self.directory = directory
    }

    private let homeLab = "8286ac0e4c123456"
    private let office = "b6079f73c3a1d002"
    private let gameNight = "8056c2e21c7f9003"
    private let sso = "a09acf0233e4b004"
    private let legacy = "e5cd7a9e1c5b0005"

    private func settle(_ seconds: Double = 0.6) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<60 {
            if condition() { return }
            await settle(0.2)
        }
    }

    private func capture(_ name: String) async {
        await settle()
        guard let view = panel.contentViewForTesting else {
            NSLog("myZT: screenshots: no content view for %@", name)
            return
        }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let path = directory + "/" + name + ".png"
        do {
            try png.write(to: URL(fileURLWithPath: path))
            NSLog("myZT: screenshot %@ (%dx%d)", path, rep.pixelsWide, rep.pixelsHigh)
        } catch {
            NSLog("myZT: screenshot write failed: %@", String(describing: error))
        }
    }

    private func tile(_ id: String) -> Tile? {
        model.visibleTiles.first { $0.id == id }
    }

    private func select(_ id: String) {
        if let index = model.visibleTiles.firstIndex(where: { $0.id == id }) {
            model.selectedIndex = index
        }
    }

    func run() async {
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true)

        fake.setConnectDelay(nil) // nothing connects on its own; scenes control status
        fake.seedConnected(id: homeLab, name: "home-lab", overrides: [
            "assignedAddresses": ["10.147.19.2/24", "fd82:86ac:0e4c:1234:56a8:ac72:3048:9000/88"],
            "routes": [["target": "10.147.19.0/24", "via": ""],
                       ["target": "192.168.10.0/24", "via": "10.147.19.1"]],
            "type": "PRIVATE", "mac": "7a:3f:90:1c:e2:4d", "portDeviceName": "feth1042",
        ])
        fake.seedConnected(id: office, name: "office-vpn", overrides: [
            "assignedAddresses": ["172.22.0.17/16"],
            "routes": [["target": "172.22.0.0/16", "via": ""],
                       ["target": "10.50.0.0/16", "via": "172.22.0.1"],
                       ["target": "10.60.0.0/20", "via": "172.22.0.1"]],
            "allowDefault": false, "allowDNS": true, "allowGlobal": false,
            "mac": "7a:3f:90:aa:12:07", "portDeviceName": "feth1043",
        ])
        fake.seedConnected(id: gameNight, name: "game-night", overrides: [
            "assignedAddresses": ["10.242.8.44/16"],
            "routes": [["target": "10.242.0.0/16", "via": ""]],
            "type": "PUBLIC", "allowGlobal": true,
            "mac": "7a:3f:90:55:c1:09", "portDeviceName": "feth1044",
        ])
        fake.seedConnected(id: sso, name: "corp-sso")
        fake.requireAuthentication(id: sso, url: "https://login.example.com/zt/authorize?code=demo")

        // A saved (disconnected) network, produced through the real disconnect flow.
        fake.seedConnected(id: legacy, name: "legacy-lab")
        await wait { self.model.network(self.legacy) != nil }
        model.resetToRoot()
        model.push(.network(id: legacy))
        if let disconnect = tile("disconnect-\(legacy)") {
            model.execute(disconnect)
            model.confirmPending()
        }
        await wait { self.model.savedNetwork(self.legacy) != nil }
        await wait { self.model.network(self.homeLab) != nil && self.model.network(self.sso) != nil }

        // 1. Root: networks, actions, status.
        panel.show()
        await settle(0.8)
        select("net-\(homeLab)")
        await capture("01-root")

        // 2. Network drill-down.
        model.push(.network(id: homeLab))
        await capture("02-network")

        // 3. Disconnect confirmation.
        if let disconnect = tile("disconnect-\(homeLab)") {
            model.execute(disconnect)
            await capture("03-confirm-disconnect")
            model.pendingConfirmation = nil
        }
        model.resetToRoot()

        // 4. Join dialog.
        model.openJoinDialog()
        model.setJoinInput("9f77fc393e1a")
        await capture("04-join")
        model.joinDialog = nil

        // 5. Settings, with one notification turned on (in-memory preferences, recording notifier).
        model.resetToRoot()
        model.openSettings()
        await model.toggleNotification(.authRequired)?.value
        select("setting-authRequired")
        await capture("05-settings")
        model.resetToRoot()

        NSLog("myZT: screenshots done")
        NSApp.terminate(nil)
    }
}
