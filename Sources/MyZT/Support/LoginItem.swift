// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import ServiceManagement

enum LoginItemState: Equatable {
    case enabled, requiresApproval, notRegistered, unavailable
}

/// The system login-item registration, injected so tests and hermetic runs never touch the
/// real login-item database. The registration state is the source of truth, not a preference.
@MainActor
protocol LoginItemManaging: AnyObject {
    var state: LoginItemState { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

/// Real registration via a bundled LaunchAgent (`SMAppService.agent`). The agent's plist launches
/// the executable with `--login`, which keeps the panel closed on a login launch. Bundle-only,
/// like notifications: a bare executable has no login-item identity.
@MainActor
final class LiveLoginItemManager: LoginItemManaging {
    static let plistName = "xyz.kondor.myzt.login-item.plist"

    nonisolated init() {}

    private var usable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private var service: SMAppService { SMAppService.agent(plistName: Self.plistName) }

    var state: LoginItemState {
        guard usable else { return .unavailable }
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .notRegistered
        }
    }

    func register() throws {
        guard usable else { return }
        try service.register()
    }

    func unregister() throws {
        guard usable else { return }
        try service.unregister()
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Stand-in for unit tests and hermetic runs (`--fake-service`, `--screenshots`): scriptable
/// state and failure injection, records calls instead of talking to the login-item database.
@MainActor
final class FakeLoginItemManager: LoginItemManaging {
    var state: LoginItemState = .notRegistered
    /// State a successful `register()` lands in (`.requiresApproval` exercises the approval dialog).
    var stateAfterRegister: LoginItemState = .enabled
    var registerError: Error?
    var unregisterError: Error?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0
    private(set) var settingsOpened = 0

    func register() throws {
        registerCalls += 1
        if let registerError { throw registerError }
        state = stateAfterRegister
    }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError { throw unregisterError }
        state = .notRegistered
    }

    func openSystemSettingsLoginItems() { settingsOpened += 1 }
}
