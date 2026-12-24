// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import SwiftUI

/// Renders 16-hex network IDs inside tile text in a monospaced face at the surrounding size.
enum TileText {
    // Literal pattern: a failure is a programmer error, so crashing is correct.
    // swiftlint:disable:next force_try
    private static let networkIDPattern = try! NSRegularExpression(pattern: "\\b[0-9a-f]{16}\\b")

    static func attributed(_ text: String, size: CGFloat, weight: Font.Weight,
                           monospacedAfterFirstWord: Bool = false) -> AttributedString {
        var result = AttributedString(text)
        result.font = .system(size: size, weight: weight)
        let monospaced = Font.system(size: size, weight: weight, design: .monospaced)
        if monospacedAfterFirstWord, let space = text.firstIndex(of: " ") {
            let suffix = NSRange(text.index(after: space)..<text.endIndex, in: text)
            if let range = Range(suffix, in: result) {
                result[range].font = monospaced
            }
        }
        let length = (text as NSString).length
        for match in networkIDPattern.matches(in: text, range: NSRange(location: 0, length: length)) {
            if let range = Range(match.range, in: result) {
                result[range].font = monospaced
            }
        }
        return result
    }
}
