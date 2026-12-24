// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import AppKit
import SwiftUI

enum Screen: Equatable {
    case root
    case network(id: String)
    case addresses(id: String)
    case routes(id: String)
    case saved(id: String)
    case about
    case settings
}

enum ToggleField: String, CaseIterable {
    case allowManaged, allowGlobal, allowDefault, allowDNS

    var label: String {
        switch self {
        case .allowManaged: return "Allow Managed Addresses"
        case .allowGlobal: return "Allow Global IPs"
        case .allowDefault: return "Allow Default Route"
        case .allowDNS: return "Allow DNS Configuration"
        }
    }

    var symbol: String {
        switch self {
        case .allowManaged: return "number"
        case .allowGlobal: return "globe"
        case .allowDefault: return "arrow.triangle.branch"
        case .allowDNS: return "textformat.abc.dottedunderline"
        }
    }

    func value(in network: ZTNetwork) -> Bool {
        switch self {
        case .allowManaged: return network.allowManaged
        case .allowGlobal: return network.allowGlobal
        case .allowDefault: return network.allowDefault
        case .allowDNS: return network.allowDNS
        }
    }
}

enum TileAccent {
    case neutral, accent, ok, warn, danger, info
}

enum TileRole {
    case status, action
}

enum TileKind: Equatable {
    case copyNodeAddress
    case joinPrompt
    case join(id: String)
    case about
    case settings
    case setting(NotificationEvent)
    case startAtLogin
    case automationPanel
    /// Only used as a confirmation: notifications are blocked, offer System Settings.
    case blockedNotifications
    /// Only used as a confirmation: the login item needs approval, offer Login Items settings.
    case blockedLoginItem
    case quit
    case network(id: String)
    case joining(id: String)
    case savedNetwork(id: String)
    case sso(id: String)
    case toggle(id: String, field: ToggleField)
    case copyNetworkID(id: String)
    case copyEthernetAddress(id: String)
    case copyDeviceName(id: String)
    case info
    case addresses(id: String)
    case routes(id: String)
    case disconnect(id: String)
    case copyAddressItem(address: String)
    case copyRouteItem(label: String)
    case reconnect(id: String)
    case forget(id: String)
    case waiting

    var role: TileRole {
        switch self {
        case .info, .waiting, .joining,
             .copyNodeAddress, .copyNetworkID, .copyEthernetAddress, .copyDeviceName,
             .copyAddressItem, .copyRouteItem:
            return .status
        default: return .action
        }
    }

    var isCopy: Bool {
        switch self {
        case .copyNodeAddress, .copyNetworkID, .copyEthernetAddress, .copyDeviceName,
             .copyAddressItem, .copyRouteItem: return true
        default: return false
        }
    }

    var isSavedNetwork: Bool {
        if case .savedNetwork = self { return true }
        return false
    }
}

struct Tile: Identifiable, Equatable {
    var id: String
    var kind: TileKind
    var title: String
    var subtitle: String = ""
    var symbol: String = "square"
    var pinned: Bool = false
    var disabled: Bool = false
    var isToggle: Bool = false
    var toggleOn: Bool = false
    var pending: Bool = false
    var connecting: Bool = false
    var accent: TileAccent = .neutral
    /// Extra fuzzy-search terms that are not part of the visible label.
    var searchKeywords: [String] = []
    /// Render the title after its first word in a monospaced face (network names).
    var monoTitleSuffix: Bool = false
    /// Shown as a clickable line when the tile is zoomed (the subtitle line equal to its absolute string).
    var link: URL?

    var role: TileRole { kind.role }
    var searchTexts: [String] { [title, subtitle] + searchKeywords }
}

struct TileSection: Identifiable {
    let id: String
    let label: String
    let role: TileRole
    let tiles: [Tile]
}

@MainActor
protocol ServiceBackend: AnyObject {
    var onSnapshot: ((ServiceSnapshot) -> Void)? { get set }
    func start()
    func join(_ id: String)
    func toggle(_ nwid: String, field: ToggleField, value: Bool)
    func disconnect(_ nwid: String)
    func reconnect(_ saved: SavedNetwork)
    func forget(_ id: String)
}

@MainActor
final class LiveBackend: ServiceBackend {
    let client: ServiceClient
    var onSnapshot: ((ServiceSnapshot) -> Void)?

    init(client: ServiceClient = ServiceClient()) {
        self.client = client
    }

    func start() {
        Task { [weak self] in
            guard let self else { return }
            await self.client.setUpdateHandler { snapshot in
                Task { @MainActor [weak self] in self?.onSnapshot?(snapshot) }
            }
            await self.client.start()
        }
    }

    func join(_ id: String) {
        Task { await client.join(id) }
    }

    func toggle(_ nwid: String, field: ToggleField, value: Bool) {
        Task { await client.setToggle(nwid, field: field.rawValue, value: value) }
    }

    func disconnect(_ nwid: String) {
        Task { await client.disconnectAndRemember(nwid) }
    }

    func reconnect(_ saved: SavedNetwork) {
        Task { await client.reconnect(saved) }
    }

    func forget(_ id: String) {
        Task { await client.forget(id) }
    }
}

enum ConfirmationButton: Equatable {
    case cancel, confirm
}

/// A destructive action waiting for an explicit confirm. Only `AppModel.confirmPending()` runs it.
struct Confirmation: Equatable {
    var kind: TileKind

    var confirmLabel: String {
        switch kind {
        case .forget: return "Forget"
        case .blockedNotifications, .blockedLoginItem: return "Open Settings"
        default: return "Disconnect"
        }
    }
}

/// The join-by-ID dialog. `input` is always kept sanitized (lowercase hex, at most 16 characters).
struct JoinDialog: Equatable {
    var input = ""
    var message: String?

    var isValid: Bool { input.count == NetworkID.length }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var query = "" {
        didSet {
            if query != oldValue {
                zoomedTileID = nil
                pendingConfirmation = nil
                selectedIndex = firstSelectableIndex()
            }
        }
    }
    @Published var stack: [Screen] = [.root]
    @Published var snapshot = ServiceSnapshot()
    @Published var selectedIndex = 0
    @Published var inputFocused = false
    @Published var joiningIDs: Set<String> = []
    @Published var zoomedTileID: String?
    @Published var connectingOverlay = false
    /// Set on every fresh root (launch, panel show); consumed when the service-wait overlay
    /// is raised, when the service is seen online, or when the user leaves the root.
    private var serviceWaitPending = false
    @Published var pendingConfirmation: Confirmation?
    @Published var joinDialog: JoinDialog?
    @Published var confirmationFocus: ConfirmationButton = .confirm
    @Published var toast: String?
    private var toastGeneration: UInt64 = 0

    private struct PendingToggle {
        var desired: Bool
        var generation: UInt64
    }
    private var pendingToggles: [String: PendingToggle] = [:]
    /// Authentication episodes already announced. Marked on first sight, whatever the setting says,
    /// so turning a setting on mid-episode does not replay it.
    private var ssoNotified: Set<String> = []
    private var lastNetworkStatuses: [String: String]?
    private var seenFailureSerial: UInt64 = 0
    private var lastNetworkNames: [String: String] = [:]

    /// Set by `PanelController`. Decides how a network event is announced: toast while visible,
    /// system notification (if enabled) while hidden.
    var panelVisible = false
    @Published private(set) var enabledNotifications: Set<NotificationEvent> = []
    /// Events whose permission request is still running.
    @Published private(set) var pendingNotifications: Set<NotificationEvent> = []

    let backend: ServiceBackend
    let notifier: Notifier
    let clipboard: ClipboardWriting
    let loginItem: LoginItemManaging
    private let preferences: PreferencesStore
    /// The real system login-item state; the Start at Login toggle displays this, never a preference.
    @Published private(set) var loginItemState: LoginItemState = .notRegistered
    @Published private(set) var automationPanelEnabled = false
    static let automationPanelKey = "automation.showPanel"
    var requestHide: () -> Void = {}
    var requestShow: () -> Void = {}
    var requestFocusInput: () -> Void = {}
    /// Set by `AppDelegate`: deliberate user input clears the unattended-launch-show provenance.
    var onUserInteraction: (() -> Void)?

    init(backend: ServiceBackend, notifier: Notifier,
         preferences: PreferencesStore = InMemoryPreferences(),
         clipboard: ClipboardWriting = SystemClipboard(),
         loginItem: LoginItemManaging = LiveLoginItemManager()) {
        self.backend = backend
        self.notifier = notifier
        self.clipboard = clipboard
        self.loginItem = loginItem
        self.preferences = preferences
        enabledNotifications = Set(NotificationEvent.allCases.filter {
            preferences.bool(forKey: $0.defaultsKey)
        })
        loginItemState = loginItem.state
        automationPanelEnabled = preferences.bool(forKey: Self.automationPanelKey)
        backend.onSnapshot = { [weak self] snapshot in
            self?.apply(snapshot)
        }
    }

    var currentScreen: Screen { stack.last ?? .root }

    var breadcrumb: [String] {
        stack.map { screen in
            switch screen {
            case .root: return "myZT"
            case .network(let id): return network(id)?.name.nonEmpty ?? id
            case .addresses: return "Managed Addresses"
            case .routes: return "Managed Routes"
            case .saved(let id): return savedNetwork(id)?.name.nonEmpty ?? id
            case .about: return "About"
            case .settings: return "Settings"
            }
        }
    }

    func network(_ id: String) -> ZTNetwork? {
        snapshot.state.networks.first { $0.id == id }
    }

    func isConnecting(_ id: String) -> Bool {
        joiningIDs.contains(id) || network(id)?.status == "REQUESTING_CONFIGURATION"
    }

    func savedNetwork(_ id: String) -> SavedNetwork? {
        snapshot.savedNetworks.first { $0.id == id }
    }

    // MARK: - Navigation

    func push(_ screen: Screen) {
        stack.append(screen)
        query = ""
        zoomedTileID = nil
        pendingConfirmation = nil
        joinDialog = nil
        connectingOverlay = false
        serviceWaitPending = false
        if case .network(let id) = screen {
            connectingOverlay = isConnecting(id)
        }
        if case .settings = screen { refreshLoginItemState() }
        selectedIndex = firstSelectableIndex()
    }

    func pop() {
        if stack.count > 1 { popTo(depth: stack.count - 2) }
    }

    /// Returns to the view at `depth` in the stack (0 = root). No-op for the current or an invalid depth.
    func popTo(depth: Int) {
        guard depth >= 0, depth < stack.count - 1 else { return }
        stack.removeSubrange((depth + 1)...)
        query = ""
        zoomedTileID = nil
        pendingConfirmation = nil
        joinDialog = nil
        connectingOverlay = false
        selectedIndex = firstSelectableIndex()
    }

    func resetToRoot() {
        stack = [.root]
        query = ""
        zoomedTileID = nil
        pendingConfirmation = nil
        joinDialog = nil
        connectingOverlay = false
        toast = nil
        serviceWaitPending = true
        refreshLoginItemState()
        raiseServiceWaitOverlayIfNeeded()
        selectedIndex = firstSelectableIndex()
    }

    /// Raises the service-wait overlay once, and only when the service has been checked and
    /// found unreachable while the user is still on a fresh root.
    private func raiseServiceWaitOverlayIfNeeded() {
        guard serviceWaitPending, currentScreen == .root else { return }
        guard snapshot.checked else { return }
        serviceWaitPending = false
        if !snapshot.online {
            zoomedTileID = nil
            connectingOverlay = true
        }
    }

    func unzoom() {
        zoomedTileID = nil
    }

    func dismissConnectingOverlay() {
        connectingOverlay = false
    }

    /// Runs the pending Disconnect or Forget. This is the only path to those backend calls.
    func confirmPending() {
        guard let confirmation = pendingConfirmation else { return }
        pendingConfirmation = nil
        switch confirmation.kind {
        case .disconnect(let id):
            backend.disconnect(id)
            pop()
        case .forget(let id):
            backend.forget(id)
            pop()
        case .blockedNotifications:
            notifier.openSystemNotificationSettings() // the toggle is turned on again by the user afterwards
        case .blockedLoginItem:
            loginItem.openSystemSettingsLoginItems() // the toggle is turned on again by the user afterwards
        default:
            break
        }
    }

    /// Left/Up move focus to Cancel, Right/Down to the confirm button. Clamped, never cancels.
    func moveConfirmationFocus(_ delta: Int) {
        guard pendingConfirmation != nil else { return }
        confirmationFocus = delta < 0 ? .cancel : .confirm
    }

    /// Tab / Shift+Tab: switch to the other button. With two buttons this wraps in both directions.
    func toggleConfirmationFocus() {
        guard pendingConfirmation != nil else { return }
        confirmationFocus = confirmationFocus == .confirm ? .cancel : .confirm
    }

    /// Enter: activates whichever dialog button has focus.
    func activateConfirmationFocus() {
        switch confirmationFocus {
        case .confirm: confirmPending()
        case .cancel: cancelConfirmation()
        }
    }

    // MARK: - Settings

    /// Opens Settings above the current screen. Ignored while a dialog is open or when already there.
    func openSettings() {
        guard joinDialog == nil, pendingConfirmation == nil, currentScreen != .settings else { return }
        push(.settings)
    }

    func isNotificationEnabled(_ event: NotificationEvent) -> Bool {
        enabledNotifications.contains(event)
    }

    private func setNotification(_ event: NotificationEvent, enabled: Bool) {
        if enabled { enabledNotifications.insert(event) } else { enabledNotifications.remove(event) }
        preferences.set(enabled, forKey: event.defaultsKey)
    }

    /// Flips a notification setting. Turning one on asks macOS for permission first (the only place
    /// the app ever asks) and stays off if it is refused. The returned task finishes when that is settled.
    @discardableResult
    func toggleNotification(_ event: NotificationEvent) -> Task<Void, Never>? {
        guard !pendingNotifications.contains(event) else { return nil }
        if isNotificationEnabled(event) {
            setNotification(event, enabled: false)
            return nil
        }
        pendingNotifications.insert(event)
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let state = await self.notifier.authorizationState()
            var granted = state == .granted
            if state == .notDetermined { granted = await self.notifier.requestAuthorization() }
            self.pendingNotifications.remove(event)
            if granted {
                self.setNotification(event, enabled: true)
            } else if state == .unavailable {
                self.showToast("Notifications are unavailable outside the myZT app bundle")
            } else {
                self.offerNotificationSettings()
            }
        }
    }

    /// Notifications are blocked: ask whether to open System Settings. Never replaces a dialog the
    /// user already has open; falls back to a toast then.
    private func offerNotificationSettings() {
        guard joinDialog == nil, pendingConfirmation == nil else {
            showToast("Notifications are blocked. Allow myZT in System Settings > Notifications")
            return
        }
        confirmationFocus = .confirm
        pendingConfirmation = Confirmation(kind: .blockedNotifications)
    }

    // MARK: Start at Login

    func refreshLoginItemState() {
        loginItemState = loginItem.state
    }

    var isLoginItemEnabled: Bool { loginItemState == .enabled }

    /// Flips Start at Login against the real system registration. Enabling may need user approval
    /// in System Settings; the toggle only shows On when the registration is actually enabled.
    func toggleLoginItem() {
        refreshLoginItemState()
        switch loginItemState {
        case .enabled:
            do { try loginItem.unregister() } catch {
                showToast("Could not disable Start at Login: \(error.localizedDescription)")
            }
            refreshLoginItemState()
        case .unavailable:
            showToast("Start at Login requires the myZT app bundle")
        case .notRegistered, .requiresApproval:
            do { try loginItem.register() } catch {
                showToast("Could not enable Start at Login: \(error.localizedDescription)")
                refreshLoginItemState()
                return
            }
            refreshLoginItemState()
            if loginItemState == .requiresApproval { offerLoginItemApproval() }
        }
    }

    /// The login item needs approval: ask whether to open Login Items settings. Never replaces a
    /// dialog the user already has open; falls back to a toast then.
    private func offerLoginItemApproval() {
        guard joinDialog == nil, pendingConfirmation == nil else {
            showToast("Login item needs approval in System Settings > Login Items")
            return
        }
        confirmationFocus = .confirm
        pendingConfirmation = Confirmation(kind: .blockedLoginItem)
    }

    // MARK: Automation panel

    var isAutomationPanelEnabled: Bool { automationPanelEnabled }

    /// Flips whether a successful Shortcuts action shows the panel. No permission flow.
    func toggleAutomationPanel() {
        automationPanelEnabled.toggle()
        preferences.set(automationPanelEnabled, forKey: Self.automationPanelKey)
    }

    /// One router for network events: toast while the panel is visible; otherwise a system
    /// notification, only if the user turned that event on.
    private func announce(_ event: NotificationEvent, toast: String, body: String? = nil) {
        if panelVisible {
            showToast(toast)
        } else if isNotificationEnabled(event) {
            notifier.post(title: "ZeroTier", body: body ?? toast)
        }
    }

    // MARK: - Shortcuts automation

    /// Automation paths never navigate, open dialogs or announce: snapshots drive all visible
    /// feedback. The only UI effect is the opt-in Show Panel setting, which summons a hidden
    /// panel after a successful run. Returns false only for an invalid ID; no-ops return true.
    @discardableResult
    func automationConnect(id rawID: String) -> Bool {
        let id = rawID.lowercased()
        guard NetworkID.isValid(id) else { return false }
        let action: String
        if network(id) == nil, !joiningIDs.contains(id) {
            joiningIDs.insert(id)
            if let saved = savedNetwork(id) {
                backend.reconnect(saved)
                action = "reconnect-saved"
            } else {
                backend.join(id)
                action = "fresh-join"
            }
        } else {
            action = "no-op (already joined or joining)"
        }
        logAutomation("connect", id: id, action: action)
        presentPanelForAutomation()
        return true
    }

    @discardableResult
    func automationDisconnect(id rawID: String) -> Bool {
        let id = rawID.lowercased()
        guard NetworkID.isValid(id) else { return false }
        let action: String
        if network(id) != nil || joiningIDs.contains(id) {
            backend.disconnect(id)
            action = "disconnect-sent"
        } else {
            action = "no-op (not joined)"
        }
        logAutomation("disconnect", id: id, action: action)
        presentPanelForAutomation()
        return true
    }

    /// Persisted diagnostics for a Shortcuts action. Only the ID's last 4 digits, never names.
    private func logAutomation(_ intent: String, id: String, action: String) {
        diagLog.notice("""
            automation \(intent, privacy: .public) …\(String(id.suffix(4)), privacy: .public): \
            \(action, privacy: .public); online=\(self.snapshot.online, privacy: .public) \
            joined=\(self.snapshot.state.networks.count, privacy: .public) \
            saved=\(self.snapshot.savedNetworks.count, privacy: .public)
            """)
    }

    private func presentPanelForAutomation() {
        guard isAutomationPanelEnabled, !panelVisible else { return }
        requestShow()
    }

    // MARK: - Join dialog

    /// Opens the join dialog as the only modal layer. Nothing is sent until `submitJoinDialog()`.
    func openJoinDialog() {
        query = ""
        zoomedTileID = nil
        pendingConfirmation = nil
        connectingOverlay = false
        serviceWaitPending = false
        inputFocused = false // the search field gives up focus; the dialog field takes it
        joinDialog = JoinDialog()
    }

    /// Stores sanitized input (separators, case and extra characters are normalized) and clears any message.
    func setJoinInput(_ raw: String) {
        guard var dialog = joinDialog else { return }
        let cleaned = NetworkID.sanitized(raw)
        guard cleaned != dialog.input || raw != cleaned || dialog.message != nil else { return }
        dialog.input = cleaned
        dialog.message = nil
        joinDialog = dialog
    }

    /// Joins the entered ID through the same path as the Join tile. The dialog closes before the
    /// backend call, so a repeated submit cannot send a second request.
    func submitJoinDialog() {
        guard let dialog = joinDialog, dialog.isValid else { return }
        let id = dialog.input
        if network(id) != nil || joiningIDs.contains(id) {
            joinDialog?.message = "Already joined"
            return
        }
        joinDialog = nil
        joiningIDs.insert(id)
        backend.join(id)
        requestFocusInput()
    }

    /// Closes the join dialog without acting; screen, query and selection are untouched.
    func cancelJoinDialog() {
        guard joinDialog != nil else { return }
        joinDialog = nil
        requestFocusInput()
    }

    /// Closes the dialog without acting; screen, query and selection are untouched.
    func cancelConfirmation() {
        pendingConfirmation = nil
    }

    var confirmationTile: Tile? {
        guard let confirmation = pendingConfirmation else { return nil }
        switch confirmation.kind {
        case .disconnect(let id):
            let name = network(id)?.name.nonEmpty ?? id
            return Tile(
                id: "confirm-disconnect-\(id)", kind: .info, title: "Disconnect \(name)?",
                subtitle: "Leaves the network. Settings are kept for reconnect.",
                symbol: "minus.circle", accent: .danger)
        case .forget(let id):
            let name = savedNetwork(id)?.name.nonEmpty ?? id
            return Tile(
                id: "confirm-forget-\(id)", kind: .info, title: "Forget \(name)?",
                subtitle: "Saved settings are removed and cannot be recovered.",
                symbol: "trash", accent: .danger)
        case .blockedNotifications:
            return Tile(
                id: "confirm-blocked-notifications", kind: .info, title: "Notifications are blocked",
                subtitle: "Allow myZT in System Settings > Notifications, then turn this on again.",
                symbol: "bell.slash", accent: .danger)
        case .blockedLoginItem:
            return Tile(
                id: "confirm-blocked-login-item", kind: .info, title: "Login item needs approval",
                subtitle: "Allow myZT in System Settings > Login Items, then turn this on again.",
                symbol: "power.circle", accent: .danger)
        default:
            return nil
        }
    }

    var connectingOverlayTile: Tile? {
        guard connectingOverlay else { return nil }
        if currentScreen == .root {
            return Tile(
                id: "connecting-overlay-service", kind: .info,
                title: "Waiting for ZeroTier service…",
                subtitle: snapshot.listenerRefused
                    ? "Unverified listener on the ZeroTier port; the token was not sent"
                    : "The local service is not responding",
                symbol: "hourglass", connecting: true, accent: .info)
        }
        guard case .network(let id) = currentScreen else { return nil }
        let name = network(id)?.name ?? ""
        return Tile(
            id: "connecting-overlay-\(id)", kind: .info,
            title: "Establishing connection…",
            subtitle: name.isEmpty ? id : "\(name)  ·  \(id)",
            symbol: "hourglass", connecting: true, accent: .info)
    }

    func escape() {
        if stack.count > 1 { pop() } else { requestHide() }
    }

    func backspaceOnEmpty() {
        if query.isEmpty { pop() }
    }

    func moveSelection(_ delta: Int) {
        let tiles = visibleTiles
        guard !tiles.isEmpty else { return }
        var index = selectedIndex
        while true {
            index += delta
            if index < 0 || index >= tiles.count { return }
            if !tiles[index].disabled {
                selectedIndex = index
                return
            }
        }
    }

    private func firstSelectableIndex() -> Int {
        let tiles = visibleTiles
        if !query.isEmpty {
            if NetworkID.isComplete(query) {
                let jid = NetworkID.sanitized(query)
                if let index = tiles.firstIndex(where: { $0.kind == .join(id: jid) }) {
                    return index
                }
            }
            var bestIndex: Int?
            var bestScore = Int.min
            for (index, tile) in tiles.enumerated() where !tile.disabled {
                guard let score = Fuzzy.bestScore(query: query, texts: tile.searchTexts) else { continue }
                if score > bestScore {
                    bestScore = score
                    bestIndex = index
                }
            }
            if let bestIndex { return bestIndex }
        }
        return tiles.firstIndex { !$0.disabled } ?? 0
    }

    func executeSelected() {
        let tiles = visibleTiles
        guard tiles.indices.contains(selectedIndex) else { return }
        execute(tiles[selectedIndex])
    }

    // MARK: - Tiles

    var visibleSections: [TileSection] {
        let sections: [TileSection]
        switch currentScreen {
        case .root:
            let tiles = rootTiles()
            sections = [
                TileSection(id: "networks", label: snapshot.online ? "NETWORKS" : "SERVICE",
                            role: .action, tiles: tiles.filter { $0.pinned || $0.kind.isSavedNetwork }),
                TileSection(id: "actions", label: "ACTIONS",
                            role: .action, tiles: tiles.filter { !$0.pinned && !$0.kind.isSavedNetwork && $0.role == .action }),
                TileSection(id: "status", label: "STATUS",
                            role: .status, tiles: tiles.filter { !$0.pinned && $0.role == .status }),
            ]
        case .network(let id):
            let tiles = networkTiles(id)
            sections = [
                TileSection(id: "actions", label: "ACTIONS", role: .action,
                            tiles: tiles.filter { $0.role == .action }),
                TileSection(id: "status", label: "STATUS", role: .status,
                            tiles: tiles.filter { $0.role == .status }),
            ]
        case .addresses(let id):
            sections = [TileSection(id: "addresses", label: "ADDRESSES",
                                    role: .status, tiles: addressTiles(id))]
        case .routes(let id):
            sections = [TileSection(id: "routes", label: "ROUTES",
                                    role: .status, tiles: routeTiles(id))]
        case .saved(let id):
            sections = [TileSection(id: "actions", label: "ACTIONS",
                                    role: .action, tiles: savedTiles(id))]
        case .about:
            sections = [TileSection(id: "status", label: "STATUS",
                                    role: .status, tiles: aboutTiles())]
        case .settings:
            sections = [
                TileSection(id: "startup", label: "STARTUP",
                            role: .action, tiles: startupTiles()),
                TileSection(id: "automation", label: "AUTOMATION",
                            role: .action, tiles: automationTiles()),
                TileSection(id: "notifications", label: "NOTIFICATIONS",
                            role: .action, tiles: settingsTiles()),
            ]
        }
        return sections.filter { !$0.tiles.isEmpty }
    }

    var visibleTiles: [Tile] { visibleSections.flatMap(\.tiles) }

    /// The tile under the keyboard selection, or nil when the index is out of range.
    var selectedTile: Tile? {
        visibleTiles.indices.contains(selectedIndex) ? visibleTiles[selectedIndex] : nil
    }

    var pinnedTiles: [Tile] { visibleTiles.filter(\.pinned) }
    var actionTiles: [Tile] { visibleTiles.filter { !$0.pinned } }

    private func rootTiles() -> [Tile] {
        var pinned: [Tile] = []
        var actions: [Tile] = []
        let networks = snapshot.state.networks

        if !snapshot.online {
            pinned.append(Tile(
                id: "waiting", kind: .waiting,
                title: "Waiting for ZeroTier system service...",
                subtitle: "The local service is not responding",
                symbol: "antenna.radiowaves.left.and.right.slash",
                pinned: true, disabled: true, connecting: true, accent: .warn))
        } else {
            let scored = networks.map { nw -> (ZTNetwork, Int) in
                let texts = [nw.name, nw.id] + nw.assignedAddresses
                let score = Fuzzy.bestScore(query: query, texts: texts) ?? -1
                return (nw, score)
            }
            let ordered = scored.sorted { a, b in
                if (a.1 >= 0) != (b.1 >= 0) { return a.1 >= 0 }
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.id < b.0.id
            }
            for (nw, _) in ordered {
                pinned.append(networkTile(nw))
            }
            for id in joiningIDs.sorted() where !networks.contains(where: { $0.id == id }) {
                pinned.append(Tile(
                    id: "joining-\(id)", kind: .joining(id: id), title: id,
                    subtitle: "Joining...", symbol: "ellipsis.circle",
                    pinned: true, disabled: true, connecting: true, accent: .info))
            }

            if NetworkID.isComplete(query) {
                let jid = NetworkID.sanitized(query)
                actions.append(Tile(
                    id: "join-\(jid)", kind: .join(id: jid), title: "Join \(jid)",
                    subtitle: "Join this network now", symbol: "plus.circle.fill", accent: .accent))
            }
            if let address = snapshot.state.status?.address {
                actions.append(Tile(
                    id: "my-address", kind: .copyNodeAddress, title: "My Address: \(address)",
                    subtitle: "Copy this node's ZeroTier address", symbol: "person.crop.circle.badge.checkmark"))
            }
            actions.append(Tile(
                id: "join-prompt", kind: .joinPrompt, title: "Join New Network...",
                subtitle: "Type a 16-digit network ID", symbol: "plus.rectangle.on.rectangle"))
            let joinedIDs = Set(networks.map(\.id))
            let disconnected: [(tile: Tile, score: Int)] = snapshot.savedNetworks
                .filter { !joinedIDs.contains($0.id) }
                .map { saved in
                    let tile = Tile(
                        id: "saved-\(saved.id)", kind: .savedNetwork(id: saved.id),
                        title: "Network \(saved.name.nonEmpty ?? saved.id)",
                        subtitle: "\(saved.id)  ·  Disconnected",
                        symbol: "arrow.uturn.forward.circle", accent: .info,
                        searchKeywords: ["connect", "network"], monoTitleSuffix: true)
                    let score = Fuzzy.bestScore(query: query, texts: tile.searchTexts) ?? -1
                    return (tile, score)
                }
                .sorted { a, b in
                    if a.score != b.score { return a.score > b.score }
                    return a.tile.id < b.tile.id
                }
            actions.append(contentsOf: disconnected.map(\.tile))
            for nw in networks where nw.status == "AUTHENTICATION_REQUIRED" && !nw.authenticationURL.isEmpty {
                actions.append(Tile(
                    id: "sso-root-\(nw.id)", kind: .sso(id: nw.id),
                    title: "\(nw.id)  Open SSO Login URL...",
                    subtitle: ssoDestinationNote(nw.authenticationURL),
                    symbol: "person.badge.key", accent: .warn))
            }
        }
        actions.append(Tile(
            id: "settings", kind: .settings, title: "Settings",
            subtitle: "Preferences  ·  ⌘,", symbol: "gearshape"))
        actions.append(Tile(
            id: "about", kind: .about, title: "About", subtitle: "Version information",
            symbol: "info.circle"))
        actions.append(Tile(
            id: "quit", kind: .quit, title: "Quit myZT",
            subtitle: "Leave the service running", symbol: "power", accent: .danger))

        if !query.isEmpty {
            actions = actions.filter { tile in
                if case .join = tile.kind { return true }
                return Fuzzy.bestScore(query: query, texts: tile.searchTexts) != nil
            }
        }
        return pinned + actions
    }

    private func networkTile(_ nw: ZTNetwork) -> Tile {
        let accent: TileAccent
        let statusText: String
        switch nw.status {
        case "OK": accent = .ok; statusText = "OK"
        case "AUTHENTICATION_REQUIRED": accent = .warn; statusText = "SSO login required"
        case "ACCESS_DENIED": accent = .danger; statusText = "Access denied"
        case "NOT_FOUND": accent = .danger; statusText = "Network not found"
        default: accent = .info; statusText = nw.status.replacingOccurrences(of: "_", with: " ").lowercased()
        }
        let ip = nw.assignedAddresses.first.map(NetworkFormatting.strippedAddress) ?? ""
        return Tile(
            id: "net-\(nw.id)", kind: .network(id: nw.id),
            title: nw.name.nonEmpty ?? nw.id,
            subtitle: "\(nw.id)  ·  \(statusText)\(ip.isEmpty ? "" : "  ·  \(ip)")",
            symbol: "point.3.connected.trianglepath.dotted",
            pinned: true, connecting: isConnecting(nw.id), accent: accent)
    }

    private func networkTiles(_ id: String) -> [Tile] {
        guard let nw = network(id) else {
            return [Tile(id: "gone", kind: .info, title: "Network no longer joined",
                         subtitle: "Press esc to go back", symbol: "questionmark.circle", disabled: true)]
        }
        var tiles: [Tile] = []
        for field in ToggleField.allCases {
            let key = "\(id).\(field.rawValue)"
            let serviceValue = field.value(in: nw)
            let pending = pendingToggles[key]
            tiles.append(Tile(
                id: "toggle-\(key)", kind: .toggle(id: id, field: field),
                title: field.label,
                subtitle: pending != nil ? "Applying..." : (serviceValue ? "On" : "Off"),
                symbol: field.symbol, isToggle: true,
                toggleOn: pending?.desired ?? serviceValue, pending: pending != nil,
                accent: .accent))
        }
        tiles.append(Tile(
            id: "copy-id-\(id)", kind: .copyNetworkID(id: id), title: "Network ID: \(id)",
            subtitle: "Copy network ID", symbol: "number.circle"))
        if nw.status == "AUTHENTICATION_REQUIRED" && !nw.authenticationURL.isEmpty {
            tiles.append(Tile(
                id: "sso-\(id)", kind: .sso(id: id), title: "Open SSO Login URL...",
                subtitle: ssoDestinationNote(nw.authenticationURL),
                symbol: "person.badge.key", accent: .warn))
        }
        if !nw.mac.isEmpty {
            tiles.append(Tile(
                id: "eth-\(id)", kind: .copyEthernetAddress(id: id), title: "Ethernet: \(nw.mac)",
                subtitle: "Copy virtual interface MAC", symbol: "info.square"))
        }
        if !nw.portDeviceName.isEmpty {
            tiles.append(Tile(
                id: "dev-\(id)", kind: .copyDeviceName(id: id), title: "Device: \(nw.portDeviceName)",
                subtitle: "Copy OS interface name", symbol: "info.square"))
        }
        if !nw.type.isEmpty {
            tiles.append(infoTile("type-\(id)", "Type: \(nw.type)", "Network type"))
        }
        if !nw.dnsDomain.isEmpty {
            tiles.append(infoTile("dns-\(id)", "DNS Domain: \(nw.dnsDomain)", "Managed DNS domain"))
        }
        tiles.append(infoTile("status-\(id)", "Status: \(nw.status)", "Service-reported status"))
        if nw.status == "OK" && nw.authenticationExpiryTime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(nw.authenticationExpiryTime) / 1000)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            tiles.append(infoTile(
                "authexp-\(id)", "Auth Expire: \(formatter.string(from: date))",
                "SSO authentication expiry"))
        }
        if !nw.assignedAddresses.isEmpty {
            tiles.append(Tile(
                id: "addresses-\(id)", kind: .addresses(id: id), title: "Managed Addresses",
                subtitle: "\(nw.assignedAddresses.count) assigned", symbol: "list.bullet.rectangle"))
        }
        if !nw.routes.isEmpty {
            tiles.append(Tile(
                id: "routes-\(id)", kind: .routes(id: id), title: "Managed Routes",
                subtitle: "\(nw.routes.count) routes", symbol: "arrow.triangle.branch"))
        }
        tiles.append(Tile(
            id: "disconnect-\(id)", kind: .disconnect(id: id), title: "Disconnect",
            subtitle: "Leave network, keep settings for reconnect", symbol: "minus.circle",
            accent: .danger))
        let connecting = isConnecting(id)
        let locked = tiles.map { tile -> Tile in
            // Disconnect stays live so a stuck connection attempt can be abandoned.
            if case .disconnect = tile.kind { return tile }
            guard connecting, tile.role == .action || tile.kind.isCopy else { return tile }
            var lockedTile = tile
            lockedTile.disabled = true
            lockedTile.connecting = true
            return lockedTile
        }
        return filterByQuery(locked)
    }

    private func infoTile(_ id: String, _ title: String, _ subtitle: String) -> Tile {
        Tile(id: id, kind: .info, title: title, subtitle: subtitle, symbol: "info.square")
    }

    private func addressTiles(_ id: String) -> [Tile] {
        guard let nw = network(id) else { return [] }
        let tiles = nw.assignedAddresses.map { address in
            Tile(
                id: "addr-\(address)", kind: .copyAddressItem(address: address),
                title: NetworkFormatting.strippedAddress(address), subtitle: address,
                symbol: "doc.on.doc", accent: .accent)
        }
        return filterByQuery(tiles)
    }

    private func routeTiles(_ id: String) -> [Tile] {
        guard let nw = network(id) else { return [] }
        let sorted = nw.routes.sorted { a, b in
            let aa = a.via.isEmpty ? nw.portDeviceName : a.via
            let bb = b.via.isEmpty ? nw.portDeviceName : b.via
            let aIP = aa.contains(".") || aa.contains(":")
            let bIP = bb.contains(".") || bb.contains(":")
            if aIP != bIP { return !aIP }
            return aa < bb
        }
        let tiles = sorted.map { route in
            let label = NetworkFormatting.routeLabel(route, device: nw.portDeviceName)
            return Tile(
                id: "route-\(label)", kind: .copyRouteItem(label: label),
                title: label, subtitle: "Copy managed route", symbol: "doc.on.doc", accent: .accent)
        }
        return filterByQuery(tiles)
    }

    private func savedTiles(_ id: String) -> [Tile] {
        guard savedNetwork(id) != nil else { return [] }
        return filterByQuery([
            Tile(id: "reconnect-\(id)", kind: .reconnect(id: id), title: "Reconnect",
                 subtitle: "Restore saved settings", symbol: "arrow.uturn.forward.circle",
                 accent: .ok),
            Tile(id: "forget-\(id)", kind: .forget(id: id), title: "Forget",
                 subtitle: "Remove from saved networks", symbol: "trash", accent: .danger),
        ])
    }

    private func aboutTiles() -> [Tile] {
        let info = Bundle.main.infoDictionary
        var appVersion = info?["CFBundleShortVersionString"] as? String ?? "dev"
        if let build = info?["CFBundleVersion"] as? String, build.count >= 7 {
            appVersion += " (\(build.prefix(7)))"
        }
        var appTile = infoTile(
            "about-app", "myZT \(appVersion)",
            ["Spotlight-style UI for the local ZeroTier service",
             AppLicense.copyright, AppLicense.name, AppLicense.projectURL].joined(separator: "\n"))
        appTile.link = URL(string: AppLicense.projectURL)
        var tiles = [appTile]
        if let version = snapshot.state.status?.version, !version.isEmpty {
            tiles.append(infoTile("about-service", "ZeroTier service \(version)", "Running local service version"))
        } else {
            tiles.append(infoTile("about-service", "ZeroTier service: not connected", "Service version unavailable"))
        }
        if let address = snapshot.state.status?.address {
            tiles.append(infoTile("about-address", "Node \(address)", "This node's ZeroTier address"))
        }
        return tiles
    }

    private func startupTiles() -> [Tile] {
        let on = isLoginItemEnabled
        return filterByQuery([Tile(
            id: "start-at-login", kind: .startAtLogin, title: "Start at Login",
            subtitle: (on ? "On" : "Off") + "  ·  menu bar only",
            symbol: "power.circle", isToggle: true, toggleOn: on, accent: .accent)])
    }

    private func automationTiles() -> [Tile] {
        let on = isAutomationPanelEnabled
        return filterByQuery([Tile(
            id: "setting-automation-panel", kind: .automationPanel, title: "Show Panel",
            subtitle: (on ? "On" : "Off") + "  ·  Shortcuts runs",
            symbol: "macwindow", isToggle: true, toggleOn: on, accent: .accent)])
    }

    private func settingsTiles() -> [Tile] {
        let tiles = NotificationEvent.allCases.map { event -> Tile in
            let pending = pendingNotifications.contains(event)
            let on = isNotificationEnabled(event)
            return Tile(
                id: "setting-\(event.rawValue)", kind: .setting(event), title: event.title,
                subtitle: pending ? "Applying..." : (on ? "On" : "Off") + "  ·  panel closed",
                symbol: event.symbol, isToggle: true, toggleOn: on, pending: pending, accent: .accent)
        }
        return filterByQuery(tiles)
    }

    private func filterByQuery(_ tiles: [Tile]) -> [Tile] {
        guard !query.isEmpty else { return tiles }
        return tiles.filter {
            Fuzzy.bestScore(query: query, texts: $0.searchTexts) != nil
        }
    }

    // MARK: - Execution

    func execute(_ tile: Tile) {
        onUserInteraction?()
        guard !tile.disabled else { return }
        if tile.role == .status {
            activateStatus(tile)
            return
        }
        switch tile.kind {
        case .joinPrompt:
            openJoinDialog()
        case .join(let id):
            joiningIDs.insert(id)
            backend.join(id)
            query = ""
        case .about:
            push(.about)
        case .settings:
            openSettings()
        case .setting(let event):
            toggleNotification(event)
        case .startAtLogin:
            toggleLoginItem()
        case .automationPanel:
            toggleAutomationPanel()
        case .quit:
            NSApp.terminate(nil)
        case .network(let id):
            push(.network(id: id))
        case .savedNetwork(let id):
            push(.saved(id: id))
        case .sso(let id):
            guard let url = network(id)?.authenticationURL else { break }
            if let link = SSOLink.validated(url), let host = link.host {
                NSWorkspace.shared.open(link)
                showToast("Opening \(host)")
            } else {
                showToast("Refused SSO link: not a plain https URL")
            }
        case .toggle(let id, let field):
            let current = pendingToggles["\(id).\(field.rawValue)"]?.desired
                ?? network(id).map { field.value(in: $0) } ?? false
            let desired = !current
            pendingToggles["\(id).\(field.rawValue)"] = PendingToggle(
                desired: desired, generation: snapshot.mutationGeneration)
            backend.toggle(id, field: field, value: desired)
        case .addresses(let id):
            push(.addresses(id: id))
        case .routes(let id):
            push(.routes(id: id))
        case .blockedNotifications, .blockedLoginItem:
            break
        case .disconnect, .forget:
            confirmationFocus = .confirm
            pendingConfirmation = Confirmation(kind: tile.kind)
        case .reconnect(let id):
            if let saved = savedNetwork(id) {
                joiningIDs.insert(id)
                backend.reconnect(saved)
            }
            pop()
        case .copyNodeAddress, .copyNetworkID, .copyEthernetAddress, .copyDeviceName,
             .copyAddressItem, .copyRouteItem,
             .info, .joining, .waiting:
            break
        }
    }

    private func activateStatus(_ tile: Tile) {
        guard zoomedTileID == tile.id else {
            if let index = visibleTiles.firstIndex(where: { $0.id == tile.id }) {
                selectedIndex = index
            }
            zoomedTileID = tile.id
            return
        }
        switch tile.kind {
        case .copyNodeAddress:
            if let address = snapshot.state.status?.address {
                copyWithToast(address, "Node address copied")
            }
            unzoom()
        case .copyNetworkID(let id):
            copyWithToast(id, "Network ID copied")
            unzoom()
        case .copyEthernetAddress(let id):
            if let mac = network(id)?.mac, !mac.isEmpty {
                copyWithToast(mac, "Ethernet address copied")
            }
            unzoom()
        case .copyDeviceName(let id):
            if let device = network(id)?.portDeviceName, !device.isEmpty {
                copyWithToast(device, "Device name copied")
            }
            unzoom()
        case .copyAddressItem(let address):
            copyWithToast(NetworkFormatting.strippedAddress(address), "Address copied")
            unzoom()
        case .copyRouteItem(let label):
            copyWithToast(label, "Route copied")
            unzoom()
        default:
            break
        }
    }

    /// Where an SSO tile will send the browser, shown before it is executed. The link comes from
    /// the network's controller, so the host is worth seeing. Just the host, no wording around
    /// it: the tile truncates, and a cut-off suffix would hide the part that matters. A link the
    /// open path would refuse shows no host.
    private func ssoDestinationNote(_ url: String) -> String {
        SSOLink.validated(url)?.host ?? "Link not allowed"
    }

    private func copyWithToast(_ string: String, _ message: String) {
        clipboard.copy(string)
        showToast(message)
    }

    func showToast(_ message: String) {
        toast = message
        toastGeneration += 1
        let generation = toastGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard let self, self.toastGeneration == generation else { return }
            self.toast = nil
        }
    }

    // MARK: - Snapshot application

    func apply(_ newSnapshot: ServiceSnapshot) {
        let newNetworks = newSnapshot.state.networks
        if let previous = lastNetworkStatuses {
            let newIDs = Set(newNetworks.map(\.id))
            for nw in newNetworks where nw.status == "OK"
                && (joiningIDs.contains(nw.id) || previous[nw.id] == "REQUESTING_CONFIGURATION") {
                announce(.connected, toast: "Connected to \(nw.name.nonEmpty ?? nw.id)")
            }
            for id in previous.keys where !newIDs.contains(id) {
                announce(.disconnected,
                         toast: "Disconnected from \(lastNetworkNames[id]?.nonEmpty ?? id)")
            }
        }
        lastNetworkStatuses = Dictionary(uniqueKeysWithValues: newNetworks.map { ($0.id, $0.status) })
        lastNetworkNames = Dictionary(uniqueKeysWithValues: newNetworks.map { ($0.id, $0.name) })

        let joinedIDs = Set(newNetworks.map(\.id))
        joiningIDs.subtract(joinedIDs)

        // A refused join/reconnect never produces a network, so release its "connecting" state
        // here instead of waiting forever; the optimistic toggle is retired by the generation bump.
        // Every failure newer than the last one seen is handled, not only the latest.
        let newFailures = newSnapshot.failures.filter { $0.serial > seenFailureSerial }
            .sorted { $0.serial < $1.serial }
        if let newest = newFailures.last {
            seenFailureSerial = max(newSnapshot.failureSerial, newest.serial)
            for failure in newFailures {
                if let id = failure.networkID, !joinedIDs.contains(id) { joiningIDs.remove(id) }
            }
            let first = newFailures[0]
            let name = first.networkID.flatMap { id in
                newNetworks.first { $0.id == id }?.name.nonEmpty
                    ?? newSnapshot.savedNetworks.first { $0.id == id }?.name.nonEmpty ?? id
            } ?? "network"
            let more = newFailures.count > 1 ? " (+\(newFailures.count - 1) more)" : ""
            showToast("Could not \(first.action) \(name)\(more)")
        }

        for nw in newSnapshot.state.networks {
            if nw.status == "AUTHENTICATION_REQUIRED", nw.ssoEnabled || !nw.authenticationURL.isEmpty {
                if !nw.authenticationURL.isEmpty && !ssoNotified.contains(nw.id) {
                    ssoNotified.insert(nw.id)
                    announce(
                        .authRequired,
                        toast: "\(nw.name.nonEmpty ?? nw.id) needs SSO login",
                        body: "Network \(nw.id) requires SSO authentication. Select 'Open SSO Login URL' to proceed.")
                }
            } else if nw.status == "OK" {
                ssoNotified.remove(nw.id)
            }
        }

        for (key, pending) in pendingToggles where newSnapshot.mutationGeneration > pending.generation {
            pendingToggles.removeValue(forKey: key)
        }

        snapshot = newSnapshot
        refreshLoginItemState()
        let tiles = visibleTiles
        let count = tiles.count
        if selectedIndex >= count { selectedIndex = max(0, count - 1) }
        if let zoomed = zoomedTileID, !tiles.contains(where: { $0.id == zoomed }) {
            zoomedTileID = nil
        }
        if connectingOverlay, case .network(let id) = currentScreen, !isConnecting(id) {
            connectingOverlay = false
        }
        if snapshot.online {
            serviceWaitPending = false
            if connectingOverlay, currentScreen == .root { connectingOverlay = false }
        }
        raiseServiceWaitOverlayIfNeeded()
        if let pending = pendingConfirmation {
            switch pending.kind {
            case .disconnect(let id) where network(id) == nil: pendingConfirmation = nil
            case .forget(let id) where savedNetwork(id) == nil: pendingConfirmation = nil
            default: break
            }
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
