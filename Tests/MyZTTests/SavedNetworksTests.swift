// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

final class SavedNetworksTests: XCTestCase {
    var tmp: String!
    var path: String!

    override func setUp() {
        super.setUp()
        tmp = NSTemporaryDirectory() + "zt-saved-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        path = tmp + "/saved_networks.json"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmp)
        super.tearDown()
    }

    func testDisconnectCaptureRoundTrip() {
        let store = SavedNetworksStore(path: path)
        let settings = #"{"allowDefault":true,"allowManaged":true,"id":"8286ac0e4c123456"}"#
        store.remember(SavedNetwork(id: "8286ac0e4c123456", name: "home-lab", settings: settings))

        let reloaded = SavedNetworksStore(path: path)
        XCTAssertEqual(reloaded.sorted.count, 1)
        XCTAssertEqual(reloaded.sorted.first?.name, "home-lab")
        XCTAssertEqual(reloaded.sorted.first?.settings, settings)
    }

    func testForgetRemovesEntry() {
        let store = SavedNetworksStore(path: path)
        store.remember(SavedNetwork(id: "8286ac0e4c123456", name: "a", settings: "{}"))
        store.remember(SavedNetwork(id: "17d7a0472e123456", name: "b", settings: "{}"))
        store.forget("8286ac0e4c123456")

        let reloaded = SavedNetworksStore(path: path)
        XCTAssertEqual(reloaded.sorted.map(\.id), ["17d7a0472e123456"])
    }

    func testExternalDesktopUIFormatIsPickedUp() {
        // Exact shape written by the official DesktopUI: keyed by id, settings is a JSON string.
        let external = """
        {"17d7a0472eabcdef":{"id":"17d7a0472eabcdef","name":"corp-net","settings":"{\\"allowDNS\\":true}"}}
        """
        try? external.write(toFile: path, atomically: true, encoding: .utf8)
        let store = SavedNetworksStore(path: path)
        XCTAssertEqual(store.sorted.count, 1)
        XCTAssertEqual(store.sorted.first?.name, "corp-net")
        XCTAssertEqual(store.sorted.first?.settings, #"{"allowDNS":true}"#)

        // External edit while running: reload picks it up.
        try? "{}".write(toFile: path, atomically: true, encoding: .utf8)
        store.reload()
        XCTAssertTrue(store.sorted.isEmpty)
    }

    func testCorruptFileDegradesToEmpty() {
        try? "not json".write(toFile: path, atomically: true, encoding: .utf8)
        let store = SavedNetworksStore(path: path)
        XCTAssertTrue(store.sorted.isEmpty)
    }

    func testSavedFileIsOwnerOnly() {
        let store = SavedNetworksStore(path: path)
        XCTAssertTrue(store.remember(SavedNetwork(id: "8286ac0e4c123456", name: "a", settings: "{}")))
        let mode = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testRememberReportsWriteFailureAndRollsBack() {
        // The parent "directory" is a regular file, so the write cannot succeed.
        let blocker = tmp + "/blocker"
        FileManager.default.createFile(atPath: blocker, contents: Data())
        let store = SavedNetworksStore(path: blocker + "/saved_networks.json")
        XCTAssertFalse(store.remember(SavedNetwork(id: "8286ac0e4c123456", name: "a", settings: "{}")))
        XCTAssertTrue(store.sorted.isEmpty)
    }

    func testForgetReportsWriteFailureAndKeepsEntry() throws {
        let store = SavedNetworksStore(path: path)
        XCTAssertTrue(store.remember(SavedNetwork(id: "8286ac0e4c123456", name: "a", settings: "{}")))
        // A read-only directory: the temp file for the rewrite cannot be created.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tmp)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp) }
        XCTAssertFalse(store.forget("8286ac0e4c123456"))
        XCTAssertEqual(store.sorted.map(\.id), ["8286ac0e4c123456"], "entry must stay listed")
        let onDisk = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(onDisk.contains("8286ac0e4c123456"), "file must be unchanged")
    }

    func testForgetOfUnknownIDSucceeds() {
        let store = SavedNetworksStore(path: path)
        XCTAssertTrue(store.forget("8286ac0e4c123456"))
    }

    func testNonHexIDsAreIgnored() {
        let bad = #"{"zzzzzzzzzzzzzzzz":{"id":"zzzzzzzzzzzzzzzz","name":"x","settings":"{}"}}"#
        try? bad.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertTrue(SavedNetworksStore(path: path).sorted.isEmpty)
    }

    func testReconnectSettingsKeepOnlyPermissionFlags() throws {
        let nw = try XCTUnwrap(ZTNetwork(json: [
            "id": "8286ac0e4c123456", "name": "home-lab", "allowDNS": true,
            "assignedAddresses": ["10.147.19.2/24"], "mac": "7a:3f:90:1c:e2:4d",
            "authenticationURL": "https://sso.example/login",
        ]))
        let obj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(nw.reconnectSettings.utf8)) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["allowManaged", "allowGlobal", "allowDefault", "allowDNS"])
        XCTAssertEqual(obj["allowDNS"] as? Bool, true)
    }
}
