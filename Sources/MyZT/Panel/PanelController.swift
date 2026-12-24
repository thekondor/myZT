// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import SwiftUI

final class SpotlightPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentView: NSView) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
        hidesOnDeactivate = false
        self.contentView = contentView
    }
}

@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    let model: AppModel
    private var panel: SpotlightPanel?
    private var keyMonitor: Any?
    private(set) var isVisible = false
    /// `--background`: never activates the app or takes keyboard focus. The panel is ordered in far
    /// off-screen so automated runs (self-test, screenshots) cannot interrupt the user's typing.
    var background = false

    var contentViewForTesting: NSView? { panel?.contentView }
    var isKeyForTesting: Bool { panel?.isKeyWindow ?? false }
    var isWindowVisibleForTesting: Bool { panel?.isVisible ?? false }

    init(model: AppModel) {
        self.model = model
        super.init()
        model.requestHide = { [weak self] in self?.hide() }
        model.requestShow = { [weak self] in self?.show() }
        model.requestFocusInput = { [weak self] in self?.focusInput() }
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func show() {
        diagLog.info("panel.show background=\(self.background, privacy: .public)")
        model.resetToRoot()
        let hosting = NSHostingView(rootView: PanelRootView(model: model))
        if panel == nil {
            panel = SpotlightPanel(contentView: hosting)
            panel?.delegate = self
        } else {
            panel?.contentView = hosting
        }
        guard let panel else { return }
        if background {
            panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        } else if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            let size = panel.frame.size
            let origin = NSPoint(
                x: frame.midX - size.width / 2,
                y: frame.midY - size.height / 2 + frame.height * 0.12)
            panel.setFrameOrigin(origin)
        }
        if background {
            panel.orderFrontRegardless()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
        isVisible = true
        model.panelVisible = true
        installKeyMonitor()
        focusInput()
        NSLog("myZT: panel shown key=%d visible=%d frame=%@",
              panel.isKeyWindow ? 1 : 0, panel.isVisible ? 1 : 0, NSStringFromRect(panel.frame))
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
        model.panelVisible = false
        removeKeyMonitor()
    }

    private func focusInput() {
        model.inputFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            // A join dialog opened inside the delay owns the focus; do not steal it back.
            if self?.model.joinDialog == nil { self?.model.inputFocused = true }
        }
    }

    nonisolated func windowDidResignKey(_ notification: Notification) {
        Task { @MainActor in self.hide() }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            self.model.onUserInteraction?()
            return self.handleKey(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    /// cmd+, with no other modifier (caps lock and fn are ignored).
    static func isSettingsShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        keyCode == 43 && modifiers.intersection([.command, .shift, .option, .control]) == .command
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if Self.isSettingsShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            model.openSettings() // cmd+, ; a no-op (but still consumed) while a dialog is open
            return true
        }
        if model.joinDialog != nil {
            switch event.keyCode {
            case 36, 76:                                    // enter submits once; a held key never repeats
                if !event.isARepeat { model.submitJoinDialog() }
                return true
            case 53: model.cancelJoinDialog(); return true  // esc cancels; backspace edits the field
            case 123, 124, 125, 126: return true            // modal: arrows never move the tiles below
            default: return false                           // typing and paste reach the dialog field
            }
        }
        if model.pendingConfirmation != nil {
            switch event.keyCode {
            case 36, 76:                                    // enter activates the focused button; a held key never does
                if !event.isARepeat { model.activateConfirmationFocus() }
                return true
            case 53, 51: model.cancelConfirmation(); return true // esc / backspace cancel only
            case 123, 126: model.moveConfirmationFocus(-1); return true // left / up -> Cancel
            case 124, 125: model.moveConfirmationFocus(1); return true  // right / down -> confirm
            case 48: model.toggleConfirmationFocus(); return true       // tab / shift+tab switch buttons
            default: return false                                // typing edits the query, which cancels
            }
        }
        if model.connectingOverlay {
            switch event.keyCode {
            case 53, 51, 36, 76: model.dismissConnectingOverlay(); return true // esc/backspace/enter dismiss only
            case 123, 124, 125, 126: model.dismissConnectingOverlay()          // arrows dismiss, then move below
            default: return false
            }
        }
        if model.zoomedTileID != nil {
            switch event.keyCode {
            case 53, 51: model.unzoom(); return true        // esc / backspace unzoom only
            case 36, 76:                                     // return copies zoomed copy tiles
                if !event.isARepeat { model.executeSelected() }
                return true
            case 123, 124, 125, 126: model.unzoom()          // arrows unzoom, then move below
            default: return false
            }
        }
        switch event.keyCode {
        case 126: model.moveSelection(-1); return true   // up
        case 125: model.moveSelection(1); return true    // down
        case 123: model.moveSelection(-1); return true   // left
        case 124: model.moveSelection(1); return true    // right
        case 36, 76:                                   // return / enter; a held key runs once, so the
            if !event.isARepeat { model.executeSelected() } // Enter that closes a dialog cannot re-run a tile
            return true
        case 53: model.escape(); return true             // esc
        case 51:                                       // backspace
            if model.query.isEmpty {
                model.backspaceOnEmpty()
                return true
            }
            return false
        default: return false
        }
    }
}
