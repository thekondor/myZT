// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import Darwin

enum SingleInstance {
    static let showNotification = Notification.Name("xyz.kondor.myzt.showPanel")

    private static var lockFD: Int32 = -1

    static func acquire() -> Bool {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("myZT", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = dir.appendingPathComponent("instance.lock").path
        lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { return true }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            close(lockFD)
            lockFD = -1
            return false
        }
        return true
    }
}
