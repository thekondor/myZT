// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var model: AppModel!
    private var panelController: PanelController!
    private var fakeService: FakeZeroTierService?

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
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.panelController.show()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        fakeService?.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSLog("myZT: reopen event, showing panel")
        panelController.show()
        return true
    }

    @objc private func statusItemClicked() {
        panelController.toggle()
    }

    @objc private func showPanelFromSecondInstance() {
        NSLog("myZT: second-instance notification received, showing panel")
        panelController.show()
    }
}