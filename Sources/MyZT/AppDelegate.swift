// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var model: AppModel!
    private var panelController: PanelController!
    private var fakeService: FakeZeroTierService?
    private var launchShow: DispatchWorkItem?
    /// When the visible panel was shown by a launch-show, reopen or second instance that nobody
    /// has used since. Intent activity shortly after it reverts the show (setting off).
    /// Internal so the self-test can backdate it.
    var unattendedShowAt: Date?
    /// Last intent or picker-query activity. A reopen or second-instance show right after it is
    /// caused by the automation, not the user, and is skipped (setting off). Internal for the self-test.
    var lastAutomationActivity: Date?
    /// How long after an unattended show intent activity still reverts it. Covers a cold launch,
    /// where the intent arrives a few seconds after the launch-show fired.
    private static let automationRevertWindow: TimeInterval = 5
    /// How long after intent activity a reopen or second-instance show is treated as automation.
    private static let automationSuppressWindow: TimeInterval = 2

    /// Value after `--screenshots`; implies the fake service.
    private var screenshotsDirectory: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--screenshots"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let backend: LiveBackend
        let hermetic = CommandLine.arguments.contains("--fake-service") || screenshotsDirectory != nil
        if hermetic {
            // Isolated stand-in for the ZeroTier service: temp token/port/saved files, no real I/O.
            let fake = FakeZeroTierService()
            do {
                try fake.start()
            } catch {
                NSLog("myZT: fake service failed to start: %@", String(describing: error))
                NSApp.terminate(nil)
                return
            }
            fake.seedConnected(id: "8286ac0e4c123456", name: "home-lab")
            fakeService = fake
            backend = LiveBackend(client: ServiceClient(paths: fake.paths, elevator: nil))
        } else {
            backend = LiveBackend()
        }
        // Automated runs (either self-test mode, screenshots) keep copies in memory: the real
        // pasteboard must stay the user's, and real addresses must not reach clipboard managers.
        let clipboard: ClipboardWriting = hermetic || CommandLine.arguments.contains("--selftest")
            ? RecordingClipboard() : SystemClipboard()
        if hermetic {
            // Never touch the real Notification Center, login-item database or saved preferences.
            model = AppModel(backend: backend, notifier: RecordingNotifier(),
                             preferences: InMemoryPreferences(), clipboard: clipboard,
                             loginItem: FakeLoginItemManager())
        } else {
            model = AppModel(backend: backend, notifier: LiveNotifier(),
                             preferences: UserDefaultsPreferences(), clipboard: clipboard,
                             loginItem: LiveLoginItemManager())
        }
        panelController = PanelController(model: model)
        AutomationBridge.model = model
        // Any intent or entity-query activity cancels a still-pending launch show, so a
        // background launch to run a Shortcuts action stays tray-only (like --login).
        AutomationBridge.onActivity = { [weak self] in self?.handleAutomationActivity() }
        model.onUserInteraction = { [weak self] in self?.unattendedShowAt = nil }
        // Automated runs must not take the user's keyboard focus.
        let background = CommandLine.arguments.contains("--background") || screenshotsDirectory != nil
        panelController.background = background
        backend.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "network", accessibilityDescription: "ZeroTier")
            image?.isTemplate = true
            button.image = image
            button.target = self
            button.action = #selector(statusItemClicked)
            NSLog("myZT: status item created, image=%@", image != nil ? "network" : "nil")
        }

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showPanelFromSecondInstance),
            name: SingleInstance.showNotification, object: nil)

        if let directory = screenshotsDirectory, let fake = fakeService {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                await Screenshots(model: self.model, panel: self.panelController,
                                  fake: fake, directory: directory).run()
            }
        } else if CommandLine.arguments.contains("--selftest") {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                let mode: SelfTest.Mode = self.fakeService.map { .hermetic($0) } ?? .liveSmoke
                await SelfTest(model: self.model, panel: self.panelController, mode: mode,
                                background: background).run()
            }
        } else if CommandLine.arguments.contains("--login") {
            // Login-item launch: menu-bar item and polling only, no panel. The next manual
            // summon (menu-bar click, reopen, second instance) shows it normally.
            NSLog("myZT: login-item launch, staying in the menu bar")
        } else {
            armLaunchShow()
        }
    }

    /// The deferred first-launch panel show, cancellable by intent activity during the window.
    func armLaunchShow() {
        launchShow?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.launchShow = nil
            self?.unattendedShowAt = Date()
            self?.panelController.show()
        }
        launchShow = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func cancelLaunchShow() {
        launchShow?.cancel()
        launchShow = nil
    }

    /// Intent/query activity: cancel a pending launch show, and revert an unattended show
    /// (launch, reopen, second instance) that fired just before it — unless the user opted into
    /// panel activation. Works for a long-running app too, not only right after launch.
    private func handleAutomationActivity() {
        lastAutomationActivity = Date()
        cancelLaunchShow()
        guard !model.isAutomationPanelEnabled, let shownAt = unattendedShowAt, panelController.isVisible,
              Date().timeIntervalSince(shownAt) < Self.automationRevertWindow else { return }
        unattendedShowAt = nil
        diagLog.notice("automation activity reverted an unattended show")
        panelController.hide()
    }

    /// Shows the panel for a reopen or second-instance request, unless intent activity just
    /// happened and the user has not opted into panel activation: then the request came from
    /// the automation (Shortcuts may reopen or relaunch the app to run an action).
    private func showUnattended(source: String) {
        if !model.isAutomationPanelEnabled, let last = lastAutomationActivity,
           Date().timeIntervalSince(last) < Self.automationSuppressWindow {
            diagLog.notice("\(source, privacy: .public) show skipped: follows automation activity")
            return
        }
        unattendedShowAt = Date()
        panelController.show()
    }

    /// Bundle id or process name of the current Apple Event's sender, for reopen diagnostics.
    private func appleEventSender() -> String {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value else {
            return "unknown"
        }
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { return id }
        var name = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return "pid \(pid)" }
        return String(cString: name)
    }

    func applicationWillTerminate(_ notification: Notification) {
        AutomationBridge.model = nil
        AutomationBridge.onActivity = nil
        model.onUserInteraction = nil
        fakeService?.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSLog("myZT: reopen event")
        let from = appleEventSender()
        diagLog.notice("reopen hasVisibleWindows=\(flag, privacy: .public) sender=\(from, privacy: .public)")
        handleReopen(sender: from)
        return true
    }

    /// Processes that send a reopen right before running an action (Shortcuts reopens the app
    /// about 0.1 s before the intent arrives). Matched by bundle id or process name.
    static let shortcutsReopenSenders: Set<String> = ["BackgroundShortcutRunner"]

    /// Reopen with its sender resolved. A Shortcuts runner's reopen never shows the panel while the
    /// setting is off, so an action does not flash it; other senders (Dock, launchers) show it.
    /// Internal so the self-test can pass a sender.
    func handleReopen(sender: String) {
        if !model.isAutomationPanelEnabled, Self.shortcutsReopenSenders.contains(sender) {
            diagLog.notice("reopen show skipped: sender is a Shortcuts runner")
            return
        }
        showUnattended(source: "reopen")
    }

    @objc private func statusItemClicked() {
        diagLog.info("status-item click")
        unattendedShowAt = nil
        panelController.toggle()
    }

    /// Internal so the self-test can drive it without a system-wide distributed notification.
    @objc func showPanelFromSecondInstance() {
        NSLog("myZT: second-instance notification received")
        diagLog.notice("second-instance show request")
        showUnattended(source: "second-instance")
    }
}
