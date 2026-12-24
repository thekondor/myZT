// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

struct ZTRoute: Equatable {
    var target: String
    var via: String
}

struct ZTNetwork: Equatable {
    let id: String
    var name: String
    var status: String
    var type: String
    var mac: String
    var portDeviceName: String
    var allowManaged: Bool
    var allowGlobal: Bool
    var allowDefault: Bool
    var allowDNS: Bool
    var assignedAddresses: [String]
    var routes: [ZTRoute]
    var dnsDomain: String
    var ssoEnabled: Bool
    var authenticationURL: String
    var authenticationExpiryTime: Int64
    var rawJSON: String

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, id.count == 16 else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        status = json["status"] as? String ?? "REQUESTING_CONFIGURATION"
        type = json["type"] as? String ?? ""
        mac = json["mac"] as? String ?? ""
        portDeviceName = json["portDeviceName"] as? String ?? ""
        allowManaged = json["allowManaged"] as? Bool ?? false
        allowGlobal = json["allowGlobal"] as? Bool ?? false
        allowDefault = json["allowDefault"] as? Bool ?? false
        allowDNS = json["allowDNS"] as? Bool ?? false
        assignedAddresses = json["assignedAddresses"] as? [String] ?? []
        routes = (json["routes"] as? [[String: Any]] ?? []).compactMap { r in
            guard let t = r["target"] as? String else { return nil }
            return ZTRoute(target: t, via: r["via"] as? String ?? "")
        }
        dnsDomain = (json["dns"] as? [String: Any])?["domain"] as? String ?? ""
        ssoEnabled = json["ssoEnabled"] as? Bool ?? false
        authenticationURL = json["authenticationURL"] as? String ?? ""
        authenticationExpiryTime = (json["authenticationExpiryTime"] as? NSNumber)?.int64Value ?? 0
        rawJSON = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// What reconnect needs: the four permission flags only. The full service response also
    /// carries addresses, routes, MAC, interface name and SSO URLs, which must not be persisted.
    var reconnectSettings: String {
        let flags: [String: Any] = [
            "allowManaged": allowManaged, "allowGlobal": allowGlobal,
            "allowDefault": allowDefault, "allowDNS": allowDNS,
        ]
        return (try? JSONSerialization.data(withJSONObject: flags, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func == (lhs: ZTNetwork, rhs: ZTNetwork) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.status == rhs.status
            && lhs.type == rhs.type && lhs.mac == rhs.mac
            && lhs.portDeviceName == rhs.portDeviceName
            && lhs.allowManaged == rhs.allowManaged && lhs.allowGlobal == rhs.allowGlobal
            && lhs.allowDefault == rhs.allowDefault && lhs.allowDNS == rhs.allowDNS
            && lhs.assignedAddresses == rhs.assignedAddresses && lhs.routes == rhs.routes
            && lhs.dnsDomain == rhs.dnsDomain && lhs.ssoEnabled == rhs.ssoEnabled
            && lhs.authenticationURL == rhs.authenticationURL
            && lhs.authenticationExpiryTime == rhs.authenticationExpiryTime
    }
}

struct ZTStatus: Equatable {
    var address: String
    var version: String

    init?(json: [String: Any]) {
        guard let address = json["address"] as? String else { return nil }
        self.address = address
        version = json["version"] as? String ?? ""
    }
}

struct ServiceState: Equatable {
    var status: ZTStatus?
    var networks: [ZTNetwork] = []
}

struct SavedNetwork: Equatable {
    var id: String
    var name: String
    var settings: String

    static let settingFlags = ["allowManaged", "allowGlobal", "allowDefault", "allowDNS"]

    /// Reduces a stored `settings` string to the four boolean permission flags. Older files (and
    /// the official DesktopUI) keep the whole network JSON there, with addresses, routes, MAC,
    /// interface name and SSO URLs that must neither be kept nor posted back. Anything that is
    /// not a JSON object becomes `{}`.
    static func normalizedSettings(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return "{}" }
        var flags: [String: Bool] = [:]
        for key in settingFlags {
            // `as? Bool` also accepts 0/1 numbers, so check the value really is a JSON boolean.
            if let n = obj[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                flags[key] = n.boolValue
            }
        }
        return (try? JSONSerialization.data(withJSONObject: flags, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// A queued POST/DELETE that the service refused (or that never reached it).
struct MutationFailure: Equatable {
    var networkID: String?
    var action: String
    var status: UInt16
    /// Position in the client's failure sequence; 0 until the client numbers it.
    var serial: UInt64 = 0
}

struct ServiceSnapshot {
    var online: Bool = false
    /// True once the first service check has finished, whatever its outcome.
    /// Distinguishes "not reached yet" from "confirmed unreachable".
    var checked: Bool = false
    var state = ServiceState()
    var savedNetworks: [SavedNetwork] = []
    var mutationGeneration: UInt64 = 0
    /// Highest serial among `failures`; bumps on every failed mutation.
    var failureSerial: UInt64 = 0
    /// The most recent failures (oldest first), each numbered, so none is lost when several
    /// happen before the model sees a snapshot.
    var failures: [MutationFailure] = []
    /// True while the token is withheld because the service port is held by an unverified
    /// listener (another user's process, or one that could not be identified).
    var listenerRefused: Bool = false
}
