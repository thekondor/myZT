// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

final class SavedNetworksStore {
    let path: String
    private(set) var entries: [String: SavedNetwork] = [:]

    init(path: String) {
        self.path = path
        reload()
    }

    func reload() {
        entries = [:]
        guard let data = FileManager.default.contents(atPath: path),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        for (key, value) in obj {
            guard let dict = value as? [String: Any],
                let id = dict["id"] as? String, id.count == NetworkID.length,
                    id.allSatisfy({ $0.isHexDigit })
            else { continue }
            entries[key] = SavedNetwork(
                id: id,
                name: dict["name"] as? String ?? "",
                settings: dict["settings"] as? String ?? "")
        }
    }

    var sorted: [SavedNetwork] {
        entries.values.sorted { $0.id < $1.id }
    }

    /// Returns false when the entry could not be written; the in-memory entry is then rolled back.
    @discardableResult
    func remember(_ network: SavedNetwork) -> Bool {
        let previous = entries[network.id]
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
