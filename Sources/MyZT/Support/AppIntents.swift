// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppIntents
import Foundation

/// In-process seam between the App Intents surface and the running model. Set by `AppDelegate`
/// once the model exists; `onActivity` lets any intent or entity query cancel the pending
/// launch-show so an intent-driven background launch stays tray-only.
@MainActor
enum AutomationBridge {
    static weak var model: AppModel?
    static var onActivity: (() -> Void)?
}

enum AutomationError: LocalizedError {
    case notRunning
    case invalidID

    var errorDescription: String? {
        switch self {
        case .notRunning: return "myZT is not running."
        case .invalidID: return "The network ID is not a valid 16-character hex ID."
        }
    }
}

struct ZTNetworkEntity: AppEntity {
    static let defaultQuery = ZTNetworkQuery()
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "ZeroTier Network"

    var id: String
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name.isEmpty ? id : name)", subtitle: "\(id)")
    }
}

// Enumerable (allEntities) so Shortcuts lists networks inline; a plain EntityQuery opens the app panel.
struct ZTNetworkQuery: EnumerableEntityQuery {
    func entities(for identifiers: [String]) async throws -> [ZTNetworkEntity] {
        diagLog.info("query entities(for:) count=\(identifiers.count, privacy: .public)")
        return await MainActor.run {
            AutomationBridge.onActivity?()
            // Resolve any stored ID, even one no longer joined or saved, so an old automation
            // degrades to a fresh join / no-op instead of failing to resolve.
            return identifiers.compactMap { raw -> ZTNetworkEntity? in
                let id = raw.lowercased()
                guard NetworkID.isValid(id) else { return nil }
                let name = AutomationBridge.model?.network(id)?.name
                    ?? AutomationBridge.model?.savedNetwork(id)?.name ?? ""
                return ZTNetworkEntity(id: id, name: name)
            }
        }
    }

    func allEntities() async throws -> [ZTNetworkEntity] {
        await listedEntities()
    }

    func suggestedEntities() async throws -> [ZTNetworkEntity] {
        await listedEntities()
    }

    fileprivate func listedEntities() async -> [ZTNetworkEntity] {
        diagLog.info("query listedEntities (allEntities/suggested)")
        return await MainActor.run {
            AutomationBridge.onActivity?()
            guard let model = AutomationBridge.model else { return [] }
            let joined = model.snapshot.state.networks
            let joinedIDs = Set(joined.map(\.id))
            return joined.map { ZTNetworkEntity(id: $0.id, name: $0.name) }
                + model.snapshot.savedNetworks
                    .filter { !joinedIDs.contains($0.id) }
                    .map { ZTNetworkEntity(id: $0.id, name: $0.name) }
        }
    }
}

struct ConnectNetworkIntent: AppIntent {
    static let title: LocalizedStringResource = "Connect to Network"
    static let description = IntentDescription(
        "Connect a ZeroTier network through myZT. A saved network reconnects with its remembered settings.",
        searchKeywords: ["zerotier", "zt", "network", "myzt"])
    static let openAppWhenRun = false

    @Parameter(title: "Network")
    var network: ZTNetworkEntity

    func perform() async throws -> some IntentResult {
        diagLog.info("intent perform: Connect")
        try await MainActor.run {
            AutomationBridge.onActivity?()
            guard let model = AutomationBridge.model else {
                diagLog.notice("intent Connect failed: app model not ready")
                throw AutomationError.notRunning
            }
            guard model.automationConnect(id: network.id) else {
                diagLog.notice("intent Connect failed: invalid network ID")
                throw AutomationError.invalidID
            }
        }
        return .result()
    }
}

struct DisconnectNetworkIntent: AppIntent {
    static let title: LocalizedStringResource = "Disconnect Network"
    static let description = IntentDescription(
        "Disconnect a ZeroTier network through myZT, keeping its settings for a later reconnect.",
        searchKeywords: ["zerotier", "zt", "network", "myzt"])
    static let openAppWhenRun = false

    @Parameter(title: "Network")
    var network: ZTNetworkEntity

    func perform() async throws -> some IntentResult {
        diagLog.info("intent perform: Disconnect")
        try await MainActor.run {
            AutomationBridge.onActivity?()
            guard let model = AutomationBridge.model else {
                diagLog.notice("intent Disconnect failed: app model not ready")
                throw AutomationError.notRunning
            }
            guard model.automationDisconnect(id: network.id) else {
                diagLog.notice("intent Disconnect failed: invalid network ID")
                throw AutomationError.invalidID
            }
        }
        return .result()
    }
}
