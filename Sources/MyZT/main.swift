// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

// Self-test runs never mutate the real install (fake service, or read-only smoke), so they
// may run beside the real app.
let isolated = CommandLine.arguments.contains("--fake-service")
    || CommandLine.arguments.contains("--selftest")
    || CommandLine.arguments.contains("--screenshots")

if !isolated && !SingleInstance.acquire() {
    // A login-item launch must stay silent even when the app is already running:
    // no show-notification, so the running instance keeps its panel hidden.
    if !CommandLine.arguments.contains("--login") {
        DistributedNotificationCenter.default().postNotificationName(
            SingleInstance.showNotification, object: nil)
    }
    exit(0)
}

let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
