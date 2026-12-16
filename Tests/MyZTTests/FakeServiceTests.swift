// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

/// Shared helpers for tests that run against `FakeZeroTierService`.
class FakeServiceTestCase: XCTestCase {
    var fake: FakeZeroTierService!
    var session: URLSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        fake = FakeZeroTierService()
        try fake.start()
        session = URLSession(configuration: .ephemeral)
    }

    override func tearDown() {
        fake.stop()
        session.invalidateAndCancel()
        super.tearDown()
    }

    struct Response {
        var status: Int
        var json: Any?
    }

    func request(
        _ method: String, _ path: String, body: String? = nil, token: String?? = nil
    ) async throws -> Response {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(fake.port)/\(path)")!)
        req.httpMethod = method
        req.timeoutInterval = 3
        let sent: String? = token ?? fake.token
        if let sent { req.setValue(sent, forHTTPHeaderField: "X-ZT1-Auth") }
        if let body {
            req.httpBody = body.data(using: .utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return Response(status: status, json: try? JSONSerialization.jsonObject(with: data))
    }

    func networks() async throws -> [[String: Any]] {
        try await request("GET", "network").json as? [[String: Any]] ?? []
    }

    func waitUntil(
        _ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }
}

final class FakeZeroTierServiceTests: FakeServiceTestCase {
    private let id = "1234567890abcdef"

    // MARK: Lifecycle and isolation

    func testStartServesStatus() async throws {
        XCTAssertNotEqual(fake.port, 0)
        let response = try await request("GET", "status")
        XCTAssertEqual(response.status, 200)
        let json = response.json as? [String: Any]
        XCTAssertEqual(json?["address"] as? String, FakeZeroTierService.nodeAddress)
        XCTAssertNotNil(json?["version"])
    }

    func testFilesLiveUnderTempDirectoryAndStopRemovesThem() throws {
        let paths = fake.paths
        for path in paths.userTokenCandidates + paths.portCandidates + [paths.savedNetworksPath] {
            XCTAssertTrue(path.hasPrefix(fake.directory), "\(path) escapes the fake directory")
        }
        let token = try String(contentsOfFile: paths.userTokenCandidates[0], encoding: .utf8)
        XCTAssertEqual(token, fake.token)
        let port = try String(contentsOfFile: paths.portCandidates[0], encoding: .utf8)
        XCTAssertEqual(port, String(fake.port))
        fake.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.directory))
    }

    func testDiscoveryFindsFakeCredentials() {
        let creds = TokenDiscovery.discover(paths: fake.paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds, Credentials(token: fake.token, port: fake.port))
    }

    // MARK: Routes and auth

    func testWrongOrMissingTokenGets403AndChangesNothing() async throws {
        for token in ["wrong" as String?, nil] {
            let get = try await request("GET", "network", token: .some(token))
            XCTAssertEqual(get.status, 403)
            let post = try await request("POST", "network/\(id)", body: "{}", token: .some(token))
            XCTAssertEqual(post.status, 403)
        }
        XCTAssertEqual(fake.networkIDs, [])
    }

    func testJoinToggleDisconnect() async throws {
        fake.setConnectDelay(nil)
        let join = try await request("POST", "network/\(id)", body: "{}")
        XCTAssertEqual(join.status, 200)
        var list = try await networks()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0]["id"] as? String, id)
        XCTAssertEqual(list[0]["status"] as? String, "REQUESTING_CONFIGURATION")

        let toggle = try await request("POST", "network/\(id)", body: "{\"allowDNS\": true}")
        XCTAssertEqual(toggle.status, 200)
        list = try await networks()
        XCTAssertEqual(list[0]["allowDNS"] as? Bool, true)
        XCTAssertEqual(list[0]["allowManaged"] as? Bool, true, "other fields unchanged")

        let single = try await request("GET", "network/\(id)")
        XCTAssertEqual(single.status, 200)

        let delete = try await request("DELETE", "network/\(id)")
        XCTAssertEqual(delete.status, 200)
        let after = try await networks()
        XCTAssertTrue(after.isEmpty)
        let missing = try await request("DELETE", "network/\(id)")
        XCTAssertEqual(missing.status, 404)
    }

    func testPostCannotOverrideIdOrStatus() async throws {
        fake.setConnectDelay(nil)
        _ = try await request(
            "POST", "network/\(id)", body: "{\"id\":\"ffffffffffffffff\",\"status\":\"OK\",\"allowGlobal\":true}")
        let nw = fake.network(id)
        XCTAssertEqual(nw?["id"] as? String, id)
        XCTAssertEqual(nw?["status"] as? String, "REQUESTING_CONFIGURATION")
        XCTAssertEqual(nw?["allowGlobal"] as? Bool, true)
    }

    func testInvalidRequests() async throws {
        let badID = try await request("POST", "network/not-hex", body: "{}")
        XCTAssertEqual(badID.status, 400)
        let badJSON = try await request("POST", "network/\(id)", body: "{nope")
        XCTAssertEqual(badJSON.status, 400)
        let unknown = try await request("GET", "nothing")
        XCTAssertEqual(unknown.status, 404)
        XCTAssertEqual(fake.networkIDs, [])
    }

    // MARK: Timed transitions

    func testConnectingThenOKAfterDelay() async throws {
        fake.setConnectDelay(0.4)
        _ = try await request("POST", "network/\(id)", body: "{}")
        let first = try await networks()
        XCTAssertEqual(first[0]["status"] as? String, "REQUESTING_CONFIGURATION")
        await waitUntil("status OK") {
            (try? await self.networks().first?["status"] as? String) == "OK"
        }
        let nw = try await networks()[0]
        XCTAssertFalse((nw["assignedAddresses"] as? [String] ?? []).isEmpty)
        XCTAssertFalse((nw["routes"] as? [[String: Any]] ?? []).isEmpty)
    }

    func testHeldInConnectingUntilConnectNow() async throws {
        fake.setConnectDelay(nil)
        _ = try await request("POST", "network/\(id)", body: "{}")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(fake.network(id)?["status"] as? String, "REQUESTING_CONFIGURATION")
        fake.connectNow(id)
        XCTAssertEqual(fake.network(id)?["status"] as? String, "OK")
    }

    func testSeededConnectedNetwork() async throws {
        fake.seedConnected(id: "8286ac0e4c123456", name: "home-lab")
        let nw = try await networks()[0]
        XCTAssertEqual(nw["name"] as? String, "home-lab")
        XCTAssertEqual(nw["status"] as? String, "OK")
    }

    // MARK: Failure injection

    func testRejectAuthSwitchesOnAndOff() async throws {
        fake.setRejectAuth(true)
        let rejected = try await request("GET", "status")
        XCTAssertEqual(rejected.status, 403)
        fake.setRejectAuth(false)
        let restored = try await request("GET", "status")
        XCTAssertEqual(restored.status, 200)
    }

    func testDropConnectionsFailsWithoutHTTPResponse() async throws {
        fake.setDropConnections(true)
        do {
            _ = try await request("GET", "status")
            XCTFail("expected a connection-level failure")
        } catch {
            XCTAssertTrue(error is URLError)
        }
        fake.setDropConnections(false)
        let restored = try await request("GET", "status")
        XCTAssertEqual(restored.status, 200)
    }

    func testResponseDelay() async throws {
        fake.setResponseDelay(0.5)
        let start = Date()
        _ = try await request("GET", "status")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.45)
        fake.setResponseDelay(0)
        let fast = Date()
        _ = try await request("GET", "status")
        XCTAssertLessThan(Date().timeIntervalSince(fast), 0.45)
    }

    func testFailNextPostChangesNothingAndIsOneShot() async throws {
        fake.setConnectDelay(nil)
        fake.failNextPost(status: 500)
        let failed = try await request("POST", "network/\(id)", body: "{}")
        XCTAssertEqual(failed.status, 500)
        XCTAssertEqual(fake.networkIDs, [])
        let ok = try await request("POST", "network/\(id)", body: "{}")
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(fake.networkIDs, [id])
    }

    func testFailNextPostCanFailSeveralPosts() async throws {
        fake.setConnectDelay(nil)
        fake.failNextPost(status: 500, count: 2)
        let first = try await request("POST", "network/\(id)", body: "{}")
        let second = try await request("POST", "network/\(id)", body: "{}")
        XCTAssertEqual([first.status, second.status], [500, 500])
        XCTAssertEqual(fake.networkIDs, [], "failed POSTs change nothing")
        let third = try await request("POST", "network/\(id)", body: "{}")
        XCTAssertEqual(third.status, 200)
        XCTAssertEqual(fake.networkIDs, [id])
    }

    func testRequireAuthentication() async throws {
        fake.setConnectDelay(nil)
        _ = try await request("POST", "network/\(id)", body: "{}")
        fake.requireAuthentication(id: id, url: "https://sso.example/login")
        let nw = try await networks()[0]
        XCTAssertEqual(nw["status"] as? String, "AUTHENTICATION_REQUIRED")
        XCTAssertEqual(nw["authenticationURL"] as? String, "https://sso.example/login")
        XCTAssertEqual(nw["ssoEnabled"] as? Bool, true)
    }
}

/// The real `ServiceClient` talking real HTTP to the fake.
final class ServiceClientAgainstFakeTests: FakeServiceTestCase {
    private let id = "1234567890abcdef"
    private var client: ServiceClient!

    override func setUpWithError() throws {
        try super.setUpWithError()
        client = ServiceClient(paths: fake.paths, session: session, elevator: nil)
    }

    private func snapshotAfterSync() async -> ServiceSnapshot {
        await client.sync()
        return await client.snapshot
    }

    private func pollSnapshot(_ what: String, _ condition: @escaping (ServiceSnapshot) -> Bool) async {
        await waitUntil(what) {
            let snap = await self.snapshotAfterSync()
            return condition(snap)
        }
    }

    func testGoesOnlineAndListsSeededNetwork() async {
        fake.seedConnected(id: "8286ac0e4c123456", name: "home-lab")
        let snap = await snapshotAfterSync()
        XCTAssertTrue(snap.online)
        XCTAssertEqual(snap.state.status?.address, FakeZeroTierService.nodeAddress)
        XCTAssertEqual(snap.state.networks.map(\.name), ["home-lab"])
    }

    func testJoinReachesOK() async {
        fake.setConnectDelay(0.4)
        await client.join(id)
        let first = await client.snapshot
        XCTAssertEqual(first.state.networks.first?.status, "REQUESTING_CONFIGURATION")
        await pollSnapshot("joined network OK") { $0.state.networks.first?.status == "OK" }
    }

    func testToggleIsDeliveredAndSynced() async {
        fake.seedConnected(id: id, name: "n")
        _ = await snapshotAfterSync()
        await client.setToggle(id, field: "allowDNS", value: true)
        XCTAssertEqual(fake.network(id)?["allowDNS"] as? Bool, true)
        let snap = await client.snapshot
        XCTAssertEqual(snap.state.networks.first?.allowDNS, true)
    }

    func testDisconnectWritesSavedFileAndReconnectRestoresSettings() async throws {
        fake.seedConnected(id: id, name: "n", overrides: ["allowDefault": true])
        _ = await snapshotAfterSync()
        await client.disconnectAndRemember(id)

        XCTAssertNil(fake.network(id))
        let onDisk = try String(contentsOfFile: fake.paths.savedNetworksPath, encoding: .utf8)
        XCTAssertTrue(onDisk.contains(id) && onDisk.contains("settings"))
        let snap = await client.snapshot
        XCTAssertEqual(snap.savedNetworks.map(\.id), [id])

        fake.setConnectDelay(nil)
        await client.reconnect(snap.savedNetworks[0])
        XCTAssertEqual(fake.network(id)?["allowDefault"] as? Bool, true, "saved settings restored")
        XCTAssertEqual(fake.network(id)?["status"] as? String, "REQUESTING_CONFIGURATION")
    }

    func testAuthRejectionThenRecovery() async {
        fake.seedConnected(id: id, name: "n")
        let online = await snapshotAfterSync()
        XCTAssertTrue(online.online)

        fake.setRejectAuth(true)
        let rejected = await snapshotAfterSync()
        XCTAssertFalse(rejected.online)

        fake.setRejectAuth(false)
        await pollSnapshot("back online after auth restored") { $0.online }
    }

    func testConnectionDropMarksOfflineThenRecovers() async {
        fake.seedConnected(id: id, name: "n")
        _ = await snapshotAfterSync()

        fake.setDropConnections(true)
        let dropped = await snapshotAfterSync()
        XCTAssertFalse(dropped.online)

        fake.setDropConnections(false)
        await pollSnapshot("back online after connections restored") { $0.online }
    }

    func testRejectedPostLeavesFakeUnchanged() async {
        fake.setConnectDelay(nil)
        fake.failNextPost(status: 500)
        await client.join(id)
        XCTAssertEqual(fake.networkIDs, [])
        let snap = await client.snapshot
        XCTAssertTrue(snap.state.networks.isEmpty, "no false success")
    }

    func testSSONetworkVisibleInSnapshot() async {
        fake.setConnectDelay(nil)
        await client.join(id)
        fake.requireAuthentication(id: id, url: "https://sso.example/login")
        let snap = await snapshotAfterSync()
        let nw = snap.state.networks.first
        XCTAssertEqual(nw?.status, "AUTHENTICATION_REQUIRED")
        XCTAssertEqual(nw?.authenticationURL, "https://sso.example/login")
    }
}
