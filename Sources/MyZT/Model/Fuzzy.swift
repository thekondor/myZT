// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

enum Fuzzy {
    static func score(query: String, text: String) -> Int? {
        let q = Array(query.lowercased())
        if q.isEmpty { return 0 }
        let t = Array(text.lowercased())
        var qi = 0
        var score = 0
        var lastMatch = -2
        for (i, ch) in t.enumerated() {
            guard qi < q.count, ch == q[qi] else { continue }
            if i == 0 { score += 5 }
            if i == lastMatch + 1 { score += 3 }
            if i > 0, t[i - 1] == " " || t[i - 1] == "-" || t[i - 1] == "." { score += 2 }
            score += 1
            lastMatch = i
            qi += 1
        }
        return qi == q.count ? score : nil
    }

    static func bestScore(query: String, texts: [String]) -> Int? {
        texts.compactMap { score(query: query, text: $0) }.max()
    }
}

enum NetworkID {
    static let length = 16

    static func sanitized(_ input: String) -> String {
        let hex = input.lowercased().filter { "0123456789abcdef".contains($0) }
        return String(hex.prefix(length))
    }

    static func isComplete(_ input: String) -> Bool {
        sanitized(input).count == length
    }

    /// Strict form for externally supplied IDs (Shortcuts): no sanitization, exactly 16 lowercase hex.
    static func isValid(_ input: String) -> Bool {
        input.count == length && input.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

/// SSO links come from the service response, which is not trusted to name a safe destination:
/// only plain https URLs with a host and no embedded credentials are opened.
enum SSOLink {
    static func validated(_ raw: String) -> URL? {
        guard let comps = URLComponents(string: raw), comps.scheme?.lowercased() == "https",
            let host = comps.host, !host.isEmpty,
            comps.user == nil, comps.password == nil,
            let url = comps.url
        else { return nil }
        return url
    }
}

enum NetworkFormatting {
    static func strippedAddress(_ address: String) -> String {
        address.split(separator: "/").first.map(String.init) ?? address
    }

    static func routeLabel(_ route: ZTRoute, device: String) -> String {
        "\(route.target) via \(route.via.isEmpty ? device : route.via)"
    }
}
