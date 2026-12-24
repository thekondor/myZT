// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

final class CountingElevator: TokenElevator {
    var calls = 0
    var result: String?
    func elevatedCopyToken(fromGlobalPath path: String) -> String? {
        calls += 1
        return result
    }
}

final class NotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    func bump() { lock.lock(); _count += 1; lock.unlock() }
}

final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: ServiceSnapshot?
    var value: ServiceSnapshot? { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ v: ServiceSnapshot) { lock.lock(); _value = v; lock.unlock() }
}

final class ServiceClientTests: XCTestCase {
    var tmp: String!
    var paths: ServicePaths!
    var session: URLSession!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        tmp = NSTemporaryDirectory() + "zt-client-\(UUID().uuidString)"
        paths = ServicePaths(
            userHome: tmp + "/user", globalV2: tmp + "/globalV2", globalV1: tmp + "/globalV1")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(atPath: tmp)
        super.tearDown()
    }

    private func write(_ path: String, _ content: String) {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func makeClient(elevator: TokenElevator? = nil) -> ServiceClient {
        ServiceClient(
            paths: paths, session: session, elevator: elevator,
            savedStore: SavedNetworksStore(path: paths.savedNetworksPath),
            listenerVerifier: nil)
    }

    private func serveOK(clock: Int = 1000, netStatus: String = "OK", allowDNS: Bool = false) {
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/status") { return .json(200, Fixtures.status(clock: clock)) }
            if path.hasSuffix("/network") {
                return .json(200, [Fixtures.network(status: netStatus, allowDNS: allowDNS)])
            }
            return .json(200, [:] as [String: Any])
        }
    }

    func testPollSendsAuthHeaderAndDecodes() async {
        write(paths.userTokenCandidates[0], "secret-token")
        write(paths.portCandidates[0], "9995")
        serveOK()
        let client = makeClient()
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(snap.online)
        XCTAssertEqual(snap.state.status?.address, "8ac7230489")
        XCTAssertEqual(snap.state.networks.first?.name, "home-lab")
        XCTAssertEqual(snap.state.networks.first?.assignedAddresses, ["10.147.19.2/24"])
        XCTAssertFalse(StubURLProtocol.requests.isEmpty)
        for request in StubURLProtocol.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-ZT1-Auth"), "secret-token")
            XCTAssertEqual(request.url?.port, 9995)
        }
    }

    func testChangeDetectionIgnoresClockAndRevision() async {
        write(paths.userTokenCandidates[0], "t")
        let client = makeClient()
        let counter = NotificationCounter()
        await client.setUpdateHandler { _ in counter.bump() }

        serveOK(clock: 1)
        await client.sync()
        XCTAssertEqual(counter.count, 1)

        serveOK(clock: 2)
        await client.sync()
        XCTAssertEqual(counter.count, 1, "clock-only churn must not notify")

        serveOK(clock: 3, netStatus: "AUTHENTICATION_REQUIRED")
        await client.sync()
        XCTAssertEqual(counter.count, 2, "status change must notify")
    }

    func testMutationQueueDeliveryAndGeneration() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let client = makeClient()
        await client.sync()
        await client.enqueuePost(path: "network/8286ac0e4c123456", body: "{\"allowDNS\": true}")
        let posted = await client.doPosts()
        XCTAssertTrue(posted)
        await client.sync()
        let snap = await client.snapshot
        XCTAssertEqual(snap.mutationGeneration, 1)
        let posts = StubURLProtocol.requests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.url?.path, "/network/8286ac0e4c123456")
        XCTAssertEqual(StubURLProtocol.body(of: posts.first!), "{\"allowDNS\": true}")
    }

    func testReconnectPostsOnlyPermissionFlags() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let client = makeClient()
        await client.sync()
        let legacy = SavedNetwork(
            id: "17d7a0472eabcdef", name: "corp",
            settings: #"{"allowDNS":true,"assignedAddresses":["10.147.19.2/24"],"authenticationURL":"https://sso.example/x","mac":"7a:3f:90:1c:e2:4d"}"#)
        await client.reconnect(legacy)
        let post = StubURLProtocol.requests.first { $0.httpMethod == "POST" }
        XCTAssertEqual(post.flatMap(StubURLProtocol.body(of:)), #"{"allowDNS":true}"#)
    }

    // MARK: Listener verification

    private func makeVerifiedClient(_ verifier: ListenerVerifier) -> ServiceClient {
        ServiceClient(
            paths: paths, session: session, elevator: nil,
            savedStore: SavedNetworksStore(path: paths.savedNetworksPath), listenerVerifier: verifier)
    }

    func testTrustedListenerGetsRequests() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let client = makeVerifiedClient(StubVerifier(.trusted))
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(snap.online)
        XCTAssertFalse(snap.listenerRefused)
        XCTAssertFalse(StubURLProtocol.requests.isEmpty)
    }

    func testRefusedListenerNeverSeesTheToken() async {
        write(paths.userTokenCandidates[0], "secret-token")
        serveOK()
        let client = makeVerifiedClient(StubVerifier(.refused("the listener runs as another user")))
        await client.sync()
        await client.join("8286ac0e4c123456")
        let snap = await client.snapshot
        let sent = StubURLProtocol.requests.map { "\($0.httpMethod ?? "?") \($0.url?.absoluteString ?? "")" }
        XCTAssertTrue(sent.isEmpty, "no request, so no token, may leave the app: \(sent)")
        XCTAssertFalse(snap.online)
        XCTAssertTrue(snap.checked)
        XCTAssertTrue(snap.listenerRefused)
    }

    func testNobodyListeningIsPlainOffline() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let client = makeVerifiedClient(StubVerifier(.nobody))
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        XCTAssertFalse(snap.online)
        XCTAssertFalse(snap.listenerRefused, "an absent service is not a trust problem")
    }

    func testRecoversWhenTheListenerBecomesTrusted() async throws {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let verifier = StubVerifier(.refused("the listener runs as another user"))
        let client = makeVerifiedClient(verifier)
        await client.sync()
        verifier.set(.trusted)
        try await Task.sleep(nanoseconds: 2_200_000_000) // let the cached refusal expire
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(snap.online)
        XCTAssertFalse(snap.listenerRefused)
        XCTAssertEqual(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "X-ZT1-Auth"), "t")
    }

    func testListenerIsCheckedOncePerInterval() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let verifier = StubVerifier(.trusted)
        let client = makeVerifiedClient(verifier)
        await client.sync()
        await client.sync()
        await client.join("8286ac0e4c123456")
        XCTAssertEqual(verifier.calls, 1, "several requests within the interval share one check")
    }

    func testSnapshotNotCheckedBeforeFirstSync() async {
        let client = makeClient()
        let snap = await client.snapshot
        XCTAssertFalse(snap.checked)
        XCTAssertFalse(snap.online)
    }

    func testOfflineStartIsCheckedAfterFirstSync() async {
        // No token anywhere: the service wait is confirmed, not merely "not reached yet".
        let client = makeClient()
        let received = SnapshotBox()
        await client.setUpdateHandler { received.set($0) }
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(snap.checked)
        XCTAssertFalse(snap.online)
        XCTAssertEqual(received.value?.checked, true, "the first check forces a notify")
    }

    func testFirstTickSyncsImmediately() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let client = makeClient()
        await client.tick()
        let snap = await client.snapshot
        XCTAssertTrue(snap.checked)
        XCTAssertTrue(snap.online, "first tick must not wait for the periodic sync")
    }

    func testOfflineQueueHoldThenDelivery() async {
        let client = makeClient()
        await client.enqueuePost(path: "network/8286ac0e4c123456", body: "{}")
        let postedWhileOffline = await client.doPosts()
        XCTAssertFalse(postedWhileOffline, "must not send while service unreachable")

        write(paths.userTokenCandidates[0], "t")
        serveOK()
        await client.sync()
        let posted = await client.doPosts()
        XCTAssertTrue(posted, "queued mutation delivers once online")
        XCTAssertEqual(StubURLProtocol.requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testIPv6FlipOnConnectionFailure() async {
        write(paths.userTokenCandidates[0], "t")
        StubURLProtocol.handler = { request in
            if request.url?.host == "127.0.0.1" { return nil }
            let path = request.url!.path
            if path.hasSuffix("/status") { return .json(200, Fixtures.status()) }
            return .json(200, [Fixtures.network()])
        }
        let client = makeClient()
        await client.sync()
        // status failed on IPv4; the family flip applies to subsequent requests,
        // so the network GET in the same sync already lands on [::1].
        XCTAssertTrue(StubURLProtocol.requests.contains { $0.url?.host == "127.0.0.1" })
        XCTAssertTrue(StubURLProtocol.requests.contains { $0.url?.host == "::1" })
        StubURLProtocol.requests = []
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(snap.online, "second sync should fully succeed over [::1]")
        XCTAssertEqual(snap.state.status?.address, "8ac7230489")
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url?.host == "127.0.0.1" })
    }

    func test403DropsCredentialsAndRecovers() async {
        write(paths.userTokenCandidates[0], "old-token")
        StubURLProtocol.handler = { request in
            let auth = request.value(forHTTPHeaderField: "X-ZT1-Auth")
            if auth != "new-token" { return .json(403, ["error": "forbidden"]) }
            let path = request.url!.path
            if path.hasSuffix("/status") { return .json(200, Fixtures.status()) }
            return .json(200, [Fixtures.network()])
        }
        let client = makeClient()
        await client.sync()
        var snap = await client.snapshot
        XCTAssertFalse(snap.online)

        write(paths.userTokenCandidates[0], "new-token")
        await client.sync()
        snap = await client.snapshot
        XCTAssertTrue(snap.online, "re-discovered token must recover without restart")
    }

    func testElevationAttemptLimitAndDeclineStaysOffline() async {
        // Global token path exists but is unreadable (a directory), forcing elevation.
        try? FileManager.default.createDirectory(
            atPath: paths.globalTokenCandidates[0], withIntermediateDirectories: true)
        let elevator = CountingElevator()
        elevator.result = nil
        let client = makeClient(elevator: elevator)
        for _ in 0..<4 { await client.sync() }
        XCTAssertEqual(elevator.calls, 2, "at most two elevation attempts per launch")
        let snap = await client.snapshot
        XCTAssertFalse(snap.online, "declined elevation keeps app running in offline mode")
    }

    func testElevationSuccessCachesToken() async {
        try? FileManager.default.createDirectory(
            atPath: paths.globalTokenCandidates[0], withIntermediateDirectories: true)
        let elevator = CountingElevator()
        elevator.result = "elevated-token"
        serveOK()
        let client = makeClient(elevator: elevator)
        await client.sync()
        let snap = await client.snapshot
        XCTAssertTrue(snap.online)
        XCTAssertEqual(
            try? String(contentsOfFile: paths.userTokenCandidates[0], encoding: .utf8),
            "elevated-token")
    }

    func testRejectedStaleCacheIsReplacedByElevatedToken() async {
        write(paths.userTokenCandidates[0], "stale")
        try? FileManager.default.createDirectory(
            atPath: paths.globalTokenCandidates[0], withIntermediateDirectories: true)
        let elevator = CountingElevator()
        elevator.result = "fresh"
        StubURLProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "X-ZT1-Auth") != "fresh" {
                return .json(403, ["error": "forbidden"])
            }
            let path = request.url!.path
            if path.hasSuffix("/status") { return .json(200, Fixtures.status()) }
            return .json(200, [Fixtures.network()])
        }
        let client = makeClient(elevator: elevator)
        await client.sync() // refused: stale token dropped
        await client.sync() // rediscovery must not pick the stale cache again
        let snap = await client.snapshot
        XCTAssertTrue(snap.online)
        XCTAssertEqual(elevator.calls, 1)
    }

    func testRejectedPostIsReportedAsFailure() async {
        write(paths.userTokenCandidates[0], "t")
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if request.httpMethod == "POST" { return .json(500, ["error": "boom"]) }
            if path.hasSuffix("/status") { return .json(200, Fixtures.status()) }
            return .json(200, [] as [Any])
        }
        let client = makeClient()
        await client.sync()
        await client.join("8286ac0e4c123456")
        let snap = await client.snapshot
        XCTAssertEqual(snap.failureSerial, 1)
        XCTAssertEqual(snap.failures,
                       [MutationFailure(networkID: "8286ac0e4c123456", action: "join", status: 500, serial: 1)])
    }

    func testTwoFailedJoinsInOneBatchAreBothReported() async {
        write(paths.userTokenCandidates[0], "t")
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if request.httpMethod == "POST" { return .json(500, ["error": "boom"]) }
            if path.hasSuffix("/status") { return .json(200, Fixtures.status()) }
            return .json(200, [] as [Any])
        }
        let client = makeClient()
        await client.sync()
        // Both queued before the drain runs, so they fail inside one batch.
        await client.enqueuePost(path: "network/8286ac0e4c123456", body: "{}", action: "join")
        await client.enqueuePost(path: "network/17d7a0472eabcdef", body: "{}", action: "join")
        await client.tick()
        let snap = await client.snapshot
        XCTAssertEqual(snap.failureSerial, 2)
        XCTAssertEqual(snap.failures.map(\.networkID), ["8286ac0e4c123456", "17d7a0472eabcdef"])
        XCTAssertEqual(snap.failures.map(\.serial), [1, 2])
    }

    func testDeleteOfMissingNetworkIsNotAFailure() async {
        write(paths.userTokenCandidates[0], "t")
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if request.httpMethod == "DELETE" { return .json(404, ["error": "not found"]) }
            if path.hasSuffix("/status") { return .json(200, Fixtures.status()) }
            return .json(200, [] as [Any])
        }
        let client = makeClient()
        await client.sync()
        await client.enqueueDelete(path: "network/8286ac0e4c123456")
        await client.tick()
        let snap = await client.snapshot
        XCTAssertEqual(snap.failureSerial, 0)
    }

    func testDisconnectKeepsNetworkWhenSettingsCannotBeSaved() async {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        // Saved file lives under a regular file, so it can never be written.
        let blocker = tmp + "/blocker"
        FileManager.default.createFile(atPath: blocker, contents: Data())
        let client = ServiceClient(
            paths: paths, session: session, elevator: nil,
            savedStore: SavedNetworksStore(path: blocker + "/saved_networks.json"),
            listenerVerifier: nil)
        await client.sync()
        StubURLProtocol.requests = []
        await client.disconnectAndRemember("8286ac0e4c123456")
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.httpMethod == "DELETE" },
                       "must not leave the network when the settings could not be remembered")
        let snap = await client.snapshot
        XCTAssertEqual(snap.failureSerial, 1)
    }

    func testForgetFailureIsReportedAndEntryStays() async throws {
        write(paths.userTokenCandidates[0], "t")
        serveOK()
        let store = SavedNetworksStore(path: paths.savedNetworksPath)
        XCTAssertTrue(store.remember(SavedNetwork(id: "17d7a0472eabcdef", name: "corp", settings: "{}")))
        let client = ServiceClient(
            paths: paths, session: session, elevator: nil, savedStore: store, listenerVerifier: nil)
        await client.sync()
        let dir = (paths.savedNetworksPath as NSString).deletingLastPathComponent
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir) }
        await client.forget("17d7a0472eabcdef")
        let snap = await client.snapshot
        XCTAssertEqual(snap.failures.map(\.action), ["forget"])
        XCTAssertEqual(snap.savedNetworks.map(\.id), ["17d7a0472eabcdef"])
    }

    func testRedirectsAreNotFollowed() async {
        write(paths.userTokenCandidates[0], "t")
        StubURLProtocol.handler = { request in
            if request.url?.host == "evil.example" { return .json(200, Fixtures.status()) }
            return .redirect(to: "http://evil.example/status")
        }
        let client = makeClient()
        await client.sync()
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url?.host == "evil.example" },
                       "the token must never follow a redirect")
        let snap = await client.snapshot
        XCTAssertFalse(snap.online)
    }

    func testServerErrorDoesNotTriggerElevation() async {
        write(paths.userTokenCandidates[0], "cached")
        try? FileManager.default.createDirectory(
            atPath: paths.globalTokenCandidates[0], withIntermediateDirectories: true)
        let elevator = CountingElevator()
        elevator.result = "elevated"
        StubURLProtocol.handler = { _ in .json(500, ["error": "boom"]) }
        let client = makeClient(elevator: elevator)
        for _ in 0..<3 { await client.sync() }
        XCTAssertEqual(elevator.calls, 0, "a 500 is not an auth refusal: no admin prompt")
    }
}
