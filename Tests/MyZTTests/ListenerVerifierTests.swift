// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

/// Answers with a fixed result and counts the calls.
final class StubVerifier: ListenerVerifier, @unchecked Sendable {
    private let lock = NSLock()
    private var result: ListenerCheck
    private var count = 0
    init(_ result: ListenerCheck) { self.result = result }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func set(_ r: ListenerCheck) { lock.lock(); result = r; lock.unlock() }
    private func next() -> ListenerCheck {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return result
    }
    func verify(port: UInt16) async -> ListenerCheck { next() }
}

final class NetstatParserTests: XCTestCase {
    // Rows in the shape `netstat -anv -p tcp` prints (columns trimmed to what the parser reads).
    // swiftlint:disable:next line_length
    private let header = "Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)          rxbytes      txbytes  rhiwat  shiwat          process:pid    state  options\n"
    private func row(_ proto: String, _ local: String, _ state: String, _ owner: String) -> String {
        "\(proto)      0      0  \(local)   *.*   \(state)     0   0  131072  131072     \(owner)    00080 00000202 0000000000000acb\n"
    }

    private func parse(_ text: String, port: UInt16 = 9993) -> [Listener]? {
        NetstatParser.listeners(in: Data(text.utf8), port: port)
    }

    func testRootListenerOnWildcard() {
        let out = header + row("tcp46", "*.9993", "LISTEN", "zerotier-one:548")
            + row("tcp4", "*.9993", "LISTEN", "zerotier-one:548")
        XCTAssertEqual(parse(out)?.map(\.pid), [548, 548])
        XCTAssertEqual(parse(out)?.first?.process, "zerotier-one")
    }

    func testOnlyListenRowsOnThePortCount() {
        let out = header
            + row("tcp4", "127.0.0.1.52000", "ESTABLISHED", "Safari:900")
            + row("tcp4", "127.0.0.1.9993", "ESTABLISHED", "curl:901")
            + row("tcp4", "*.8080", "LISTEN", "node:902")
            + row("tcp4", "*.9993", "LISTEN", "zerotier-one:548")
        XCTAssertEqual(parse(out)?.map(\.pid), [548])
    }

    func testLoopbackBindNextToWildcardIsSeenAsASecondListener() {
        let out = header + row("tcp4", "*.9993", "LISTEN", "zerotier-one:548")
            + row("tcp4", "127.0.0.1.9993", "LISTEN", "python3:777")
            + row("tcp6", "::1.9993", "LISTEN", "python3:777")
        XCTAssertEqual(parse(out)?.map(\.pid), [548, 777, 777])
    }

    func testProcessNameWithSpacesAndColon() {
        let out = header + row("tcp4", "*.9993", "LISTEN", "Some Tool:v2:4242")
        XCTAssertEqual(parse(out)?.first?.pid, 4242)
        XCTAssertEqual(parse(out)?.first?.process, "Some Tool:v2")
    }

    func testNoListenerOnThePort() {
        let out = header + row("tcp4", "*.8080", "LISTEN", "node:902")
        XCTAssertEqual(parse(out), [])
        XCTAssertEqual(parse(header), [])
    }

    func testBinaryGarbageRowIsSkippedNotFatal() {
        var data = Data((header + row("tcp4", "*.9993", "LISTEN", "zerotier-one:548")).utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x78, 0x9A, 0x3A, 0x34, 0x33, 0x32, 0x32, 0x33, 0x0A])
        XCTAssertEqual(NetstatParser.listeners(in: data, port: 9993)?.map(\.pid), [548])
    }

    func testUnreadableMatchingRowFailsClosed() {
        let out = header + "tcp4      0      0  *.9993   *.*   LISTEN   0 0 131072 131072\n"
        XCTAssertNil(parse(out), "a LISTEN row on the port that cannot be read must not look like 'nobody'")
    }

    // MARK: Decision

    private let me: uid_t = 501

    func testRootAndOwnUserAreTrusted() {
        let l = [Listener(pid: 1, process: "a", address: "*.9993"), Listener(pid: 2, process: "b", address: "*.9993")]
        let uids: [Int32: uid_t] = [1: 0, 2: me]
        XCTAssertEqual(NetstatParser.decide(l, me: me) { uids[$0] }, .trusted)
    }

    func testForeignUserIsRefusedEvenNextToRoot() {
        let l = [Listener(pid: 1, process: "a", address: "*.9993"), Listener(pid: 2, process: "b", address: "127.0.0.1.9993")]
        let uids: [Int32: uid_t] = [1: 0, 2: 502]
        guard case .refused = NetstatParser.decide(l, me: me, uidOf: { uids[$0] }) else {
            return XCTFail("a listener of another user must be refused")
        }
    }

    func testUnknownOwnerIsRefused() {
        let l = [Listener(pid: 9, process: "a", address: "*.9993")]
        guard case .refused = NetstatParser.decide(l, me: me, uidOf: { _ in nil }) else {
            return XCTFail("an owner that cannot be read must be refused")
        }
    }

    func testUnparseableIsRefusedAndEmptyIsNobody() {
        guard case .refused = NetstatParser.decide(nil, me: me, uidOf: { _ in 0 }) else {
            return XCTFail("unparseable output must be refused")
        }
        XCTAssertEqual(NetstatParser.decide([], me: me, uidOf: { _ in 0 }), .nobody)
    }
}

final class LiveVerifierTests: FakeServiceTestCase {
    func testOwnListenerIsTrusted() async {
        // The fake listens in this process, so its owner is the current user.
        let check = await LiveListenerVerifier().verify(port: fake.port)
        XCTAssertEqual(check, .trusted)
    }

    func testUnusedPortIsNobody() async {
        let check = await LiveListenerVerifier().verify(port: 1) // privileged, nothing listens
        XCTAssertEqual(check, .nobody)
    }

    /// Manual check against the real service: `MYZT_VERIFY_REAL_PORT=9993 swift test --filter LiveVerifierTests`.
    /// Only runs `netstat`; it sends nothing to the service.
    func testRealServiceListenerIsTrustedWhenAsked() async throws {
        guard let raw = ProcessInfo.processInfo.environment["MYZT_VERIFY_REAL_PORT"],
            let port = UInt16(raw)
        else { throw XCTSkip("set MYZT_VERIFY_REAL_PORT to check the real service") }
        let check = await LiveListenerVerifier().verify(port: port)
        XCTAssertEqual(check, .trusted)
    }
}
