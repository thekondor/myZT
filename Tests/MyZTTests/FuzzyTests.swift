// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import XCTest
@testable import MyZT

final class FuzzyTests: XCTestCase {
    func testSubsequenceMatch() {
        XCTAssertNotNil(Fuzzy.score(query: "jnn", text: "Join New Network..."))
        XCTAssertNotNil(Fuzzy.score(query: "amd", text: "Allow Managed Addresses"))
    }

    func testCaseInsensitive() {
        XCTAssertNotNil(Fuzzy.score(query: "JOIN", text: "join new network"))
        XCTAssertNotNil(Fuzzy.score(query: "join", text: "JOIN NEW NETWORK"))
    }

    func testNoMatch() {
        XCTAssertNil(Fuzzy.score(query: "xyz", text: "Join New Network"))
        XCTAssertNil(Fuzzy.score(query: "nioj", text: "join"))
    }

    func testEmptyQueryMatchesAll() {
        XCTAssertEqual(Fuzzy.score(query: "", text: "anything"), 0)
    }

    func testPrefixAndContiguityRankHigher() {
        let prefix = Fuzzy.score(query: "join", text: "Join New Network")!
        let scattered = Fuzzy.score(query: "jnn", text: "Join New Network")!
        XCTAssertGreaterThan(prefix, scattered)
        let contiguous = Fuzzy.score(query: "net", text: "Network")!
        let gapped = Fuzzy.score(query: "net", text: "n e t w o r k")!
        XCTAssertGreaterThan(contiguous, gapped)
    }
}

final class NetworkIDTests: XCTestCase {
    func testMixedCaseWithSeparators() {
        XCTAssertEqual(NetworkID.sanitized("8286-AC0E-4C12-3456"), "8286ac0e4c123456")
        XCTAssertTrue(NetworkID.isComplete("8286-AC0E-4C12-3456"))
    }

    func testFifteenCharsRejected() {
        XCTAssertFalse(NetworkID.isComplete("8286ac0e4c12345"))
    }

    func testSixteenCharsAccepted() {
        XCTAssertTrue(NetworkID.isComplete("8286ac0e4c123456"))
    }

    func testTruncatesBeyondSixteen() {
        XCTAssertEqual(NetworkID.sanitized("8286ac0e4c123456789"), "8286ac0e4c123456")
    }

    func testNonHexStripped() {
        XCTAssertEqual(NetworkID.sanitized("zt:8286 ac0e!4c12@3456"), "8286ac0e4c123456")
    }
}
