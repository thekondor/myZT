// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit

struct AppleScriptElevator: TokenElevator {
    func elevatedCopyToken(fromGlobalPath path: String) -> String? {
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        let source = "do shell script \"cat '\(escaped)'\" with administrator privileges"
        var result: String?
        let work = {
            var error: NSDictionary?
            if let script = NSAppleScript(source: source) {
                let output = script.executeAndReturnError(&error)
                if error == nil {
                    result = output.stringValue
                }
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
        return result
    }
}
