// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

final class DiscoveryTests: XCTestCase {
    var tmp: String!
    var paths: ServicePaths!

    override func setUp() {
        super.setUp()
        tmp = NSTemporaryDirectory() + "zt-discovery-\(UUID().uuidString)"
        paths = ServicePaths(
            userHome: tmp + "/user", globalV2: tmp + "/globalV2", globalV1: tmp + "/globalV1")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmp)
        super.tearDown()
    }

    private func write(_ path: String, _ content: String) {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testUserTokenPrecedence() {
        write(paths.userTokenCandidates[0], "user-token")
        write(paths.globalTokenCandidates[0], "global-token")
        let creds = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds?.token, "user-token")
    }

    func testGlobalFallbackAndCache() {
        write(paths.globalTokenCandidates[1], "global-token")
        let creds = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds?.token, "global-token")
        for p in paths.userTokenCandidates {
            XCTAssertEqual(
                try? String(contentsOfFile: p, encoding: .utf8), "global-token",
                "token should be cached at \(p)")
        }
    }

    func testPortFromFile() {
        write(paths.userTokenCandidates[0], "t")
        write(paths.portCandidates[3], "9994")
        let creds = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds?.port, 9994)
    }

    func testPortFallback9993() {
        write(paths.userTokenCandidates[0], "t")
        let creds = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds?.port, 9993)
    }

    func testNoTokenReturnsNil() {
        XCTAssertNil(TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false))
    }

    private func mode(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testCachedTokenIsOwnerOnly() {
        write(paths.globalTokenCandidates[0], "global-token")
        _ = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        for p in paths.userTokenCandidates {
            XCTAssertEqual(mode(p), 0o600, "cached token at \(p) must be owner-only")
        }
        // Directories this app creates are private; no stray temp files are left behind.
        let dir = (paths.userTokenCandidates[0] as NSString).deletingLastPathComponent
        XCTAssertEqual(mode(dir), 0o700)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dir))?
            .filter { $0.hasSuffix(".tmp") } ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    private func chmod(_ path: String, _ mode: Int) {
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    func testLooseCachedTokenIsTightenedWithSameContent() {
        for p in paths.userTokenCandidates {
            write(p, "cached-token")
            chmod(p, 0o640)
        }
        let creds = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds?.token, "cached-token")
        for p in paths.userTokenCandidates {
            XCTAssertEqual(mode(p), 0o600, "\(p) must be owner-only after discovery")
            XCTAssertEqual(try? String(contentsOfFile: p, encoding: .utf8), "cached-token")
        }
    }

    func testForeignOwnedCachedTokenIsReplaced() {
        // Tests cannot create a root-owned file, so pretend the current user is someone else:
        // the file then counts as foreign-owned and must be replaced by one of ours.
        let p = paths.userTokenCandidates[0]
        write(p, "cached-token\n")
        chmod(p, 0o600)
        let before = (try? FileManager.default.attributesOfItem(atPath: p))?[.systemFileNumber] as? NSNumber
        let creds = TokenDiscovery.discover(
            paths: paths, elevator: nil, allowElevation: false, uid: getuid() &+ 1)
        XCTAssertEqual(creds?.token, "cached-token")
        let after = (try? FileManager.default.attributesOfItem(atPath: p))?[.systemFileNumber] as? NSNumber
        XCTAssertNotEqual(before, after, "the file must be replaced, not edited in place")
        XCTAssertEqual(try? String(contentsOfFile: p, encoding: .utf8), "cached-token\n")
        XCTAssertEqual(mode(p), 0o600)
    }

    func testPrivateCachedTokenIsNotRewritten() {
        let p = paths.userTokenCandidates[0]
        write(p, "cached-token")
        chmod(p, 0o600)
        let before = (try? FileManager.default.attributesOfItem(atPath: p))?[.systemFileNumber] as? NSNumber
        _ = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        let after = (try? FileManager.default.attributesOfItem(atPath: p))?[.systemFileNumber] as? NSNumber
        XCTAssertEqual(before, after)
    }

    func testTokenStillUsedWhenTighteningFails() {
        let p = paths.userTokenCandidates[0]
        write(p, "cached-token")
        chmod(p, 0o644)
        let dir = (p as NSString).deletingLastPathComponent
        chmod(dir, 0o500) // temp file cannot be created, so the rewrite fails
        defer { chmod(dir, 0o700) }
        let creds = TokenDiscovery.discover(paths: paths, elevator: nil, allowElevation: false)
        XCTAssertEqual(creds?.token, "cached-token")
    }

    func testRejectedTokenIsSkippedEverywhere() {
        write(paths.userTokenCandidates[0], "stale")
        write(paths.globalTokenCandidates[0], "fresh")
        let creds = TokenDiscovery.discover(
            paths: paths, elevator: nil, allowElevation: false, rejectedToken: "stale")
        XCTAssertEqual(creds?.token, "fresh", "a refused cached token must not shadow the global one")
        XCTAssertEqual(try? String(contentsOfFile: paths.userTokenCandidates[0], encoding: .utf8), "fresh")
    }

    func testRejectedCachedTokenFallsThroughToElevation() {
        write(paths.userTokenCandidates[0], "stale")
        // Global file exists but is unreadable (a directory), as with a root-only token.
        try? FileManager.default.createDirectory(
            atPath: paths.globalTokenCandidates[0], withIntermediateDirectories: true)
        let elevator = CountingElevator()
        elevator.result = "elevated"
        let creds = TokenDiscovery.discover(
            paths: paths, elevator: elevator, allowElevation: true, rejectedToken: "stale")
        XCTAssertEqual(creds?.token, "elevated")
        XCTAssertEqual(elevator.calls, 1)
    }
}
