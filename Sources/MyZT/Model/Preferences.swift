// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

/// The network events that can raise a system notification while the panel is closed.
enum NotificationEvent: String, CaseIterable {
    case connected, disconnected, authRequired

    var defaultsKey: String { "notify.\(rawValue)" }

    var title: String {
        switch self {
        case .connected: return "Connected"
        case .disconnected: return "Disconnected"
        case .authRequired: return "Auth required"
        }
    }

    var symbol: String {
        switch self {
        case .connected: return "checkmark.circle"
        case .disconnected: return "minus.circle"
        case .authRequired: return "person.badge.key"
        }
    }
}

/// Persistent boolean preferences. Missing keys read as off.
protocol PreferencesStore: AnyObject {
    func bool(forKey key: String) -> Bool
    func set(_ value: Bool, forKey key: String)
}

final class UserDefaultsPreferences: PreferencesStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func bool(forKey key: String) -> Bool { defaults.bool(forKey: key) }
    func set(_ value: Bool, forKey key: String) { defaults.set(value, forKey: key) }
}

/// Used by tests and the hermetic modes so they never touch the user's real defaults.
final class InMemoryPreferences: PreferencesStore {
    private var values: [String: Bool] = [:]

    func bool(forKey key: String) -> Bool { values[key] ?? false }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
}
