// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import SwiftUI
import XCTest
@testable import MyZT

final class TileTextTests: XCTestCase {
    private func runs(_ text: String, size: CGFloat, weight: Font.Weight,
                      monospacedAfterFirstWord: Bool = false) -> [(text: String, font: Font)] {
        let attributed = TileText.attributed(text, size: size, weight: weight,
                                             monospacedAfterFirstWord: monospacedAfterFirstWord)
        return attributed.runs.map { run in
            (String(attributed[run.range].characters), run.font ?? .system(size: size, weight: weight))
        }
    }

    func testNetworkIDSubtitleGetsMonospacedRun() {
        let result = runs("8286ac0e4c123456  ·  OK  ·  10.147.19.2", size: 10.5, weight: .regular)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].text, "8286ac0e4c123456")
        XCTAssertEqual(result[0].font, .system(size: 10.5, weight: .regular, design: .monospaced))
        XCTAssertEqual(result[1].text, "  ·  OK  ·  10.147.19.2")
        XCTAssertEqual(result[1].font, .system(size: 10.5, weight: .regular))
    }

    func testNetworkTitleWithID() {
        let result = runs("Network 8286ac0e4c123456", size: 12.5, weight: .medium)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].text, "Network ")
        XCTAssertEqual(result[0].font, .system(size: 12.5, weight: .medium))
        XCTAssertEqual(result[1].text, "8286ac0e4c123456")
        XCTAssertEqual(result[1].font, .system(size: 12.5, weight: .medium, design: .monospaced))
    }

    func testMonospacedNameSuffix() {
        let result = runs("Network legacy-lab", size: 12.5, weight: .medium,
                          monospacedAfterFirstWord: true)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].text, "Network ")
        XCTAssertEqual(result[0].font, .system(size: 12.5, weight: .medium))
        XCTAssertEqual(result[1].text, "legacy-lab")
        XCTAssertEqual(result[1].font, .system(size: 12.5, weight: .medium, design: .monospaced))
    }

    func testMonospacedNameSuffixWithIDName() {
        let result = runs("Network 8286ac0e4c123456", size: 17, weight: .semibold,
                          monospacedAfterFirstWord: true)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[1].text, "8286ac0e4c123456")
        XCTAssertEqual(result[1].font, .system(size: 17, weight: .semibold, design: .monospaced))
    }

    func testSuffixFlagOffKeepsNameProportional() {
        let result = runs("Network legacy-lab", size: 12.5, weight: .medium)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].font, .system(size: 12.5, weight: .medium))
    }

    func testNodeAddressStaysProportional() {
        let result = runs("My Address: 8ac7230489", size: 12.5, weight: .medium)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].font, .system(size: 12.5, weight: .medium))
    }

    func testZoomedSizeAndWeight() {
        let result = runs("Network ID: 8286ac0e4c123456", size: 17, weight: .semibold)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[1].font, .system(size: 17, weight: .semibold, design: .monospaced))
    }

    func testPlainTextUntouched() {
        let result = runs("Join New Network...", size: 12.5, weight: .medium)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].text, "Join New Network...")
        XCTAssertEqual(result[0].font, .system(size: 12.5, weight: .medium))
    }

    func testLongerHexTokenIsNotAnID() {
        let result = runs("abc 8286ac0e4c1234567 def", size: 10.5, weight: .regular)
        XCTAssertEqual(result.count, 1, "17 hex chars are not a network ID")
        XCTAssertEqual(result[0].font, .system(size: 10.5, weight: .regular))
    }

    func testMultipleIDsInOneString() {
        let result = runs("8286ac0e4c123456 via 17d7a0472eabcdef", size: 13, weight: .regular)
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result[0].font, .system(size: 13, weight: .regular, design: .monospaced))
        XCTAssertEqual(result[1].text, " via ")
        XCTAssertEqual(result[2].font, .system(size: 13, weight: .regular, design: .monospaced))
    }
}
