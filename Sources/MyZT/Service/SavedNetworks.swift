// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

final class SavedNetworksStore {
    let path: String
    private(set) var entries: [String: SavedNetwork] = [:]

    /// Set by `reload()` when the file parsed but held more than the allowlisted settings.
    private var fileHasExtraFields = false

    init(path: String) {
        self.path = path
        reload()
        migrateAtStartup()
    }

    /// Entries are reduced to the permission flags in memory on every reload. The file itself is
    /// rewritten only at startup (and by our own saves): it is shared with DesktopUI, and
    /// rewriting on every sync would fight it if it writes the full form again.
    func reload() {
        entries = [:]
        fileHasExtraFields = false
        guard let data = FileManager.default.contents(atPath: path),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        for (key, value) in obj {
            guard let dict = value as? [String: Any],
                let id = dict["id"] as? String, id.count == NetworkID.length,
                    id.allSatisfy({ $0.isHexDigit })
            else { continue }
            let rawSettings = dict["settings"] as? String ?? ""
            let settings = SavedNetwork.normalizedSettings(rawSettings)
            if settings != rawSettings && !(rawSettings.isEmpty && settings == "{}") {
                fileHasExtraFields = true
            }
            entries[key] = SavedNetwork(
                id: id, name: dict["name"] as? String ?? "", settings: settings)
        }
    }

    /// Makes an existing file owner-only and drops legacy fields from it, once per launch.
    /// A file that did not parse is left alone: rewriting it would erase what is there.
    private func migrateAtStartup() {
        let parsed = FileManager.default.contents(atPath: path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } != nil
        guard parsed, fileHasExtraFields || PrivateFiles.needsTightening(path) else { return }
        if !persist() { NSLog("myZT: could not tighten the saved networks file") }
        fileHasExtraFields = false
    }

    var sorted: [SavedNetwork] {
        entries.values.sorted { $0.id < $1.id }
    }

    /// Returns false when the entry could not be written; the in-memory entry is then rolled back.
    @discardableResult
    func remember(_ network: SavedNetwork) -> Bool {
        let previous = entries[network.id]
        var network = network
        network.settings = SavedNetwork.normalizedSettings(network.settings)
        entries[network.id] = network
        if persist() { return true }
        entries[network.id] = previous
        return false
    }

    /// Returns false when the removal could not be written; the entry is then put back, so the
    /// UI never shows a network as forgotten while its details are still on disk.
    @discardableResult
    func forget(_ id: String) -> Bool {
        guard let previous = entries.removeValue(forKey: id) else { return true }
        if persist() { return true }
        entries[id] = previous
        return false
    }

    @discardableResult
    private func persist() -> Bool {
        var obj: [String: Any] = [:]
        for (key, nw) in entries {
            obj[key] = ["id": nw.id, "name": nw.name, "settings": nw.settings]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return false
        }
        return PrivateFiles.write(data, to: path)
    }
}
