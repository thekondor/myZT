// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

struct ServicePaths {
    var userHome: String
    var globalV2: String
    var globalV1: String

    static var `default`: ServicePaths {
        let home = NSHomeDirectory()
        return ServicePaths(
            userHome: "\(home)/Library/Application Support/ZeroTier",
            globalV2: "/Library/Application Support/ZeroTier",
            globalV1: "/Library/Application Support/ZeroTier/One")
    }

    var userTokenCandidates: [String] {
        ["\(userHome)/One/authtoken.secret", "\(userHome)/authtoken.secret"]
    }

    var globalTokenCandidates: [String] {
        ["\(globalV2)/authtoken.secret", "\(globalV1)/authtoken.secret"]
    }

    var portCandidates: [String] {
        [
            "\(globalV2)/zerotier.port", "\(globalV2)/zerotier-one.port",
            "\(globalV1)/zerotier.port", "\(globalV1)/zerotier-one.port",
        ]
    }

    var savedNetworksPath: String { "\(userHome)/saved_networks.json" }
}

struct Credentials: Equatable {
    var token: String
    var port: UInt16
}

protocol TokenElevator {
    func elevatedCopyToken(fromGlobalPath path: String) -> String?
}

/// Owner-only file helpers for anything that holds credentials or network settings.
enum PrivateFiles {
    /// Creates `dir` with mode 0700 when missing. An existing directory keeps its mode: it may
    /// be shared with other ZeroTier tools, and the files inside are protected individually.
    static func ensureDirectory(_ dir: String) {
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    /// True when `path` exists but is readable by anyone besides its owner, or is owned by someone
    /// else (an elevated copy leaves root-owned files in the user's directory). `uid` is a
    /// parameter so tests can stand in for a foreign owner.
    static func needsTightening(_ path: String, uid: uid_t = getuid()) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value ?? uid
        return mode & 0o077 != 0 || owner != uid
    }

    /// Rewrites a loose or foreign-owned file with the same bytes as an owner-only file of ours.
    /// `chmod` would not do: we cannot change the mode of a root-owned file, but we can replace it
    /// because the directory is ours. A failed rewrite leaves the file as it was.
    static func tighten(_ path: String, uid: uid_t = getuid()) {
        guard needsTightening(path, uid: uid), let data = FileManager.default.contents(atPath: path)
        else { return }
        if !write(data, to: path) { NSLog("myZT: could not make a credential file owner-only") }
    }

    /// Writes `data` atomically and leaves the file at mode 0600. The temp file is created
    /// 0600 before any bytes land in it, so the content is never readable by other users.
    @discardableResult
    static func write(_ data: Data, to path: String) -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        ensureDirectory(dir)
        let tmp = dir + "/.\((path as NSString).lastPathComponent).\(UUID().uuidString).tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        var ok = true
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { ok = false; break }
                offset += n
            }
        }
        close(fd)
        if ok, rename(tmp, path) == 0 { return true }
        unlink(tmp)
        return false
    }
}

enum TokenDiscovery {
    /// `rejectedToken` is a token the service just refused. Other sources (global file, then
    /// elevation) are tried before it, so a stale cached copy cannot shadow a valid token; it is
    /// used again only as a last resort, because a refusal can also be transient.
    static func discover(
        paths: ServicePaths,
        elevator: TokenElevator?,
        allowElevation: Bool,
        rejectedToken: String? = nil,
        uid: uid_t = getuid()
    ) -> Credentials? {
        // Caches written by older versions (or by the elevated copy) may be group-readable or
        // root-owned; fix them before they are read.
        for p in paths.userTokenCandidates { PrivateFiles.tighten(p, uid: uid) }
        var fallback: String?
        func usable(_ t: String?) -> String? {
            guard let t, !t.isEmpty else { return nil }
            if t == rejectedToken { fallback = t; return nil }
            return t
        }
        var token = ""
        for p in paths.userTokenCandidates {
            if let t = usable(readTrimmed(p)) { token = t; break }
        }
        if token.isEmpty {
            for p in paths.globalTokenCandidates {
                if let t = usable(readTrimmed(p)) {
                    token = t
                    cacheToken(t, paths: paths)
                    break
                }
            }
        }
        if token.isEmpty, allowElevation, let elevator {
            for p in paths.globalTokenCandidates {
                if FileManager.default.fileExists(atPath: p),
                    let t = usable(elevator.elevatedCopyToken(fromGlobalPath: p)?
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                {
                    token = t
                    cacheToken(t, paths: paths)
                    break
                }
            }
        }
        if token.isEmpty, let fallback { token = fallback }
        guard !token.isEmpty else { return nil }

        var port: UInt16 = 0
        for p in paths.portCandidates {
            if let s = readTrimmed(p), let v = UInt16(s.trimmingCharacters(in: .whitespaces)) {
                port = v
                break
            }
        }
        return Credentials(token: token, port: port == 0 ? 9993 : port)
    }

    private static func readTrimmed(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Both candidate locations are kept because other ZeroTier clients read either one.
    /// Each copy is written owner-only (0600) in a 0700 directory.
    private static func cacheToken(_ token: String, paths: ServicePaths) {
        for p in paths.userTokenCandidates {
            if !PrivateFiles.write(Data(token.utf8), to: p) {
                NSLog("myZT: could not cache the service token at a user path")
            }
        }
    }
}
