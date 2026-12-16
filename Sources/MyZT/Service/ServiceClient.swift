// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

/// The token travels in a header on every request; never follow a redirect with it.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor ServiceClient {
    private let paths: ServicePaths
    private let session: URLSession
    private let elevator: TokenElevator?
    private let savedStore: SavedNetworksStore
    private let listenerVerifier: ListenerVerifier?
    /// A verified result is reused for this long, so the check costs one `netstat` per sync
    /// interval rather than one per request.
    private let listenerCacheSeconds: TimeInterval = 2
    private var listenerCache: (check: ListenerCheck, at: Date, port: UInt16)?
    private var listenerRefused = false

    private var token = ""
    private var port: UInt16 = 0
    private var useIPv6 = false
    private var online = false
    private var checked = false
    private var state = ServiceState()
    private var postQueue: [(path: String, body: String, action: String)] = []
    private var deleteQueue: [(path: String, action: String)] = []
    private var rejectedToken: String?
    private var failureSerial: UInt64 = 0
    private var failures: [MutationFailure] = []
    private let failureHistoryLimit = 16
    private var ticking = false
    private var tickRequested = false
    private var elevationAttempts = 0
    private var mutationGeneration: UInt64 = 0

    private var lastNotifiedState: ServiceState?
    private var lastNotifiedOnline: Bool?
    private var lastNotifiedChecked = false
    private var lastNotifiedSaved: [SavedNetwork]?
    private var lastNotifiedGeneration: UInt64 = 0
    private var lastNotifiedFailureSerial: UInt64 = 0
    private var lastNotifiedListenerRefused = false

    // Start due so the first tick syncs immediately instead of ~2.5 s after launch.
    private var tickCount: UInt64 = 10
    private var loopTask: Task<Void, Never>?
    private var updateHandler: (@Sendable (ServiceSnapshot) -> Void)?

    private let tickIntervalMs: UInt64 = 250
    private let syncEveryTicks: UInt64 = 10

    init(
        paths: ServicePaths = .default,
        session: URLSession? = nil,
        elevator: TokenElevator? = AppleScriptElevator(),
        savedStore: SavedNetworksStore? = nil,
        listenerVerifier: ListenerVerifier? = LiveListenerVerifier()
    ) {
        self.listenerVerifier = listenerVerifier
        self.paths = paths
        self.session = session ?? Self.makeSession()
        self.elevator = elevator
        self.savedStore = savedStore ?? SavedNetworksStore(path: paths.savedNetworksPath)
    }

    var isInitialized: Bool { !token.isEmpty && port != 0 }

    var snapshot: ServiceSnapshot {
        ServiceSnapshot(
            online: online, checked: checked, state: state, savedNetworks: savedStore.sorted,
            mutationGeneration: mutationGeneration,
            failureSerial: failureSerial, failures: failures,
            listenerRefused: listenerRefused)
    }

    /// Dedicated session for the local service: no disk cache, cookies or credential storage,
    /// because every request carries the service token.
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }

    func setUpdateHandler(_ handler: @escaping @Sendable (ServiceSnapshot) -> Void) {
        updateHandler = handler
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// Ticks never overlap: actor calls interleave at every `await`, so a second tick starting
    /// mid-sync could mix mutations and state. A tick requested while one runs is coalesced into
    /// a follow-up pass of the running tick, so queued mutations still go out promptly.
    func tick() async {
        if ticking {
            tickRequested = true
            return
        }
        ticking = true
        defer { ticking = false }
        repeat {
            tickRequested = false
            await tickOnce()
        } while tickRequested
    }

    private func tickOnce() async {
        let posted = await doPosts()
        if posted {
            await sync()
            tickCount = 0
        } else {
            tickCount += 1
            if tickCount >= syncEveryTicks {
                tickCount = 0
                await sync()
            }
        }
    }

    func enqueuePost(path: String, body: String, action: String = "update") {
        postQueue.append((path, body, action))
    }

    func enqueueDelete(path: String, action: String = "disconnect") {
        deleteQueue.append((path, action))
    }

    func join(_ id: String) async {
        enqueuePost(path: "network/\(id)", body: "{}", action: "join")
        await tick()
    }

    func setToggle(_ id: String, field: String, value: Bool) async {
        enqueuePost(path: "network/\(id)", body: "{\"\(field)\": \(value)}", action: "update")
        await tick()
    }

    func disconnectAndRemember(_ id: String) async {
        if let nw = state.networks.first(where: { $0.id == id }) {
            let saved = SavedNetwork(id: id, name: nw.name, settings: nw.reconnectSettings)
            // Without a saved copy the user could not reconnect with their settings: do not leave.
            guard savedStore.remember(saved) else {
                recordFailure(MutationFailure(networkID: id, action: "save settings for", status: 0))
                notifyIfChanged()
                return
            }
        }
        enqueueDelete(path: "network/\(id)", action: "disconnect")
        await tick()
    }

    func reconnect(_ saved: SavedNetwork) async {
        enqueuePost(path: "network/\(saved.id)", body: SavedNetwork.normalizedSettings(saved.settings),
                    action: "reconnect")
        await tick()
    }

    func forget(_ id: String) {
        if !savedStore.forget(id) {
            recordFailure(MutationFailure(networkID: id, action: "forget", status: 0))
        }
        notifyIfChanged()
    }

    func doPosts() async -> Bool {
        if !isInitialized || !online {
            syncClientConfig()
        }
        guard isInitialized else { return false }
        // Queued mutations wait (as they do offline) until the listener is verified.
        guard await listenerAllowed() else { return false }
        var posted = false
        while !postQueue.isEmpty {
            let item = postQueue.removeFirst()
            posted = true
            let (code, _) = await httpRequest(method: "POST", path: item.path, body: item.body)
            if !(200..<300).contains(code) { recordMutationFailure(path: item.path, action: item.action, status: code) }
        }
        while !deleteQueue.isEmpty {
            let item = deleteQueue.removeFirst()
            posted = true
            let (code, _) = await httpRequest(method: "DELETE", path: item.path, body: nil)
            // 404: already gone, which is what the user asked for.
            if !(200..<300).contains(code) && code != 404 {
                recordMutationFailure(path: item.path, action: item.action, status: code)
            }
        }
        if posted {
            mutationGeneration += 1
        }
        return posted
    }

    private func recordMutationFailure(path: String, action: String, status: UInt16) {
        let id = path.split(separator: "/").last.map(String.init)
        recordFailure(MutationFailure(networkID: id, action: action, status: status))
        if status == 401 || status == 403 { dropCredentials() }
    }

    private func recordFailure(_ failure: MutationFailure) {
        failureSerial += 1
        var numbered = failure
        numbered.serial = failureSerial
        failures.append(numbered)
        if failures.count > failureHistoryLimit {
            failures.removeFirst(failures.count - failureHistoryLimit)
        }
    }

    func sync() async {
        if !isInitialized || !online {
            syncClientConfig()
        }
        guard isInitialized else {
            checked = true
            notifyIfChanged()
            return
        }

        guard await listenerAllowed() else {
            // Not sending the token: report offline, keep the credentials, try again next cycle.
            online = false
            checked = true
            savedStore.reload()
            notifyIfChanged()
            return
        }

        let wasOnline = online
        var newState = state
        var anyFailure = false

        let (statusHTTP, statusData) = await httpGet("status")
        if statusHTTP == 200, let data = statusData,
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let parsed = ZTStatus(json: obj)
        {
            newState.status = parsed
            online = true
        } else {
            anyFailure = true
            handleFailure(httpStatus: statusHTTP)
        }

        let (netHTTP, netData) = await httpGet("network")
        if netHTTP == 200, let data = netData,
            let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        {
            newState.networks = arr.compactMap { ZTNetwork(json: $0) }.sorted { $0.id < $1.id }
            online = true
        } else {
            anyFailure = true
            handleFailure(httpStatus: netHTTP)
        }

        if !anyFailure {
            state = newState
        }
        if online != wasOnline {
            // force notify on online/offline transition even if state hash unchanged
            lastNotifiedState = nil
        }
        checked = true
        savedStore.reload()
        notifyIfChanged()
    }

    private func handleFailure(httpStatus: UInt16) {
        online = false
        if httpStatus == 0 {
            useIPv6.toggle()
        } else {
            dropCredentials(refused: httpStatus == 401 || httpStatus == 403)
        }
    }

    /// The service refused the token: forget it and remember which one, so rediscovery cannot
    /// pick the same stale copy up again from the user-dir cache.
    private func dropCredentials(refused: Bool = true) {
        // Only an auth refusal marks the token as bad; a 500 must not trigger elevation prompts.
        if refused, !token.isEmpty { rejectedToken = token }
        token = ""
        port = 0
    }

    private func syncClientConfig() {
        let allowElevation = token.isEmpty && elevationAttempts < 2
        if allowElevation { elevationAttempts += 1 }
        if let creds = TokenDiscovery.discover(
            paths: paths, elevator: elevator, allowElevation: allowElevation,
            rejectedToken: rejectedToken)
        {
            if creds.token != token || creds.port != port {
                token = creds.token
                port = creds.port
            }
        }
    }

    /// Looks at who listens on the port before the token goes anywhere. `nobody` and `refused`
    /// both mean "do not send"; only `refused` raises the flag the UI shows.
    private func listenerAllowed() async -> Bool {
        guard let verifier = listenerVerifier else { return true }
        let check: ListenerCheck
        if let cached = listenerCache, cached.port == port,
            Date().timeIntervalSince(cached.at) < listenerCacheSeconds
        {
            check = cached.check
        } else {
            check = await verifier.verify(port: port)
            listenerCache = (check, Date(), port)
        }
        switch check {
        case .trusted:
            listenerRefused = false
            return true
        case .nobody:
            listenerRefused = false
            return false
        case .refused(let reason):
            if !listenerRefused { NSLog("myZT: not sending the service token: %@", reason) }
            listenerRefused = true
            return false
        }
    }

    private var baseURL: String {
        let host = useIPv6 ? "[::1]" : "127.0.0.1"
        return "http://\(host):\(port)/"
    }

    private func httpGet(_ path: String) async -> (UInt16, Data?) {
        await httpRequest(method: "GET", path: path, body: nil)
    }

    private func httpRequest(method: String, path: String, body: String?) async -> (UInt16, Data?) {
        guard isInitialized, let url = URL(string: baseURL + path) else { return (0, nil) }
        var request = URLRequest(url: url, timeoutInterval: 2.0)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(token, forHTTPHeaderField: "X-ZT1-Auth")
        if let body {
            request.httpBody = body.data(using: .utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await session.data(for: request, delegate: RefuseRedirects())
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (UInt16(code), data)
        } catch {
            return (0, nil)
        }
    }

    private func notifyIfChanged() {
        let saved = savedStore.sorted
        let changed = state != lastNotifiedState || online != lastNotifiedOnline
            || checked != lastNotifiedChecked
            || saved != lastNotifiedSaved || mutationGeneration != lastNotifiedGeneration
            || failureSerial != lastNotifiedFailureSerial
            || listenerRefused != lastNotifiedListenerRefused
        guard changed else { return }
        lastNotifiedState = state
        lastNotifiedOnline = online
        lastNotifiedChecked = checked
        lastNotifiedSaved = saved
        lastNotifiedGeneration = mutationGeneration
        lastNotifiedFailureSerial = failureSerial
        lastNotifiedListenerRefused = listenerRefused
        updateHandler?(snapshot)
    }
}