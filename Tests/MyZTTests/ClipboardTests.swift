// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import XCTest
@testable import MyZT

final class ClipboardTests: XCTestCase {
    func testSystemClipboardWritesToItsOwnPasteboardOnly() {
        // A uniquely named pasteboard: clipboard managers watch `.general`, which stays untouched.
        let own = NSPasteboard.withUniqueName()
        defer { own.releaseGlobally() }
        let generalBefore = NSPasteboard.general.changeCount
        SystemClipboard(pasteboard: own).copy("10.147.19.2")
        XCTAssertEqual(own.string(forType: .string), "10.147.19.2")
        XCTAssertEqual(NSPasteboard.general.changeCount, generalBefore)
    }

    func testRecordingClipboardKeepsCopiesInMemory() {
        let generalBefore = NSPasteboard.general.changeCount
        let rec = RecordingClipboard()
        rec.copy("a"); rec.copy("b")
        XCTAssertEqual(rec.copied, ["a", "b"])
        XCTAssertEqual(rec.last, "b")
        XCTAssertEqual(NSPasteboard.general.changeCount, generalBefore)
    }
}
