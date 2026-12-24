// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation
import Network

/// In-process stand-in for the ZeroTier One local HTTP service. Used by unit tests and by
/// `--selftest --fake-service`. It owns a temp directory holding the token, port and
/// saved-networks files, so nothing outside that directory is read or written.
final class FakeZeroTierService: @unchecked Sendable {
    static let nodeAddress = "8ac7230489"

    let directory: String
    let token: String
    private(set) var port: UInt16 = 0

    private let queue = DispatchQueue(label: "myzt.fake-zerotier")
    private let lock = NSLock()
    private var listener: NWListener?

    // Guarded by `lock`.
    private var networks: [String: [String: Any]] = [:]
    private var connectDelay: TimeInterval? = 1.5
    private var rejectAuth = false
    private var dropConnections = false
    private var responseDelay: TimeInterval = 0
    private var failNextPostStatus: Int?
    private var failPostsRemaining = 0
    private var requestLog: [String] = []
    private var bodyLog: [String] = []

    init() {
        directory = NSTemporaryDirectory() + "myzt-fake-\(UUID().uuidString)"
        token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    var paths: ServicePaths {
        ServicePaths(
            userHome: directory + "/user", globalV2: directory + "/globalV2",
            globalV1: directory + "/globalV1")
    }

    // MARK: - Lifecycle

    /// Binds a random loopback port and writes token and port files. Returns once listening.
    @discardableResult
    func start() throws -> UInt16 {
        let fm = FileManager.default
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let ready = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if outcome.set(nil) { ready.signal() }
            case .failed(let error):
                if outcome.set(error) { ready.signal() }
            default:
                break
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else {
            listener.cancel()
            throw FakeError.startTimeout
        }
        if let error = outcome.error {
            listener.cancel()
            throw error
        }
        guard let bound = listener.port?.rawValue else {
            listener.cancel()
            throw FakeError.noPort
        }
        self.listener = listener
        port = bound

        let p = paths
        let tokenPath = p.userTokenCandidates[0]
        try fm.createDirectory(
            atPath: (tokenPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try token.write(toFile: tokenPath, atomically: true, encoding: .utf8)
        let portPath = p.portCandidates[0]
        try fm.createDirectory(
            atPath: (portPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try String(bound).write(toFile: portPath, atomically: true, encoding: .utf8)
        return bound
    }

    func stop() {
        listener?.cancel()
        listener = nil
        try? FileManager.default.removeItem(atPath: directory)
    }

    enum FakeError: Error { case startTimeout, noPort }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private(set) var error: Error?
        /// Returns true for the first call only.
        func set(_ error: Error?) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            self.error = error
            return true
        }
    }

    // MARK: - Scripting API

    /// Delay before a joined network reaches OK. `nil` holds it in REQUESTING_CONFIGURATION.
    func setConnectDelay(_ delay: TimeInterval?) {
        locked { connectDelay = delay }
    }

    func setRejectAuth(_ on: Bool) { locked { rejectAuth = on } }
    func setDropConnections(_ on: Bool) { locked { dropConnections = on } }
    func setResponseDelay(_ delay: TimeInterval) { locked { responseDelay = delay } }
    /// Makes the next `count` POSTs answer `status` without changing any state; nil switches it off.
    func failNextPost(status: Int?, count: Int = 1) {
        locked {
            failNextPostStatus = status
            failPostsRemaining = status == nil ? 0 : max(count, 1)
        }
    }

    /// Adds a network that is already connected (status OK).
    func seedConnected(id: String, name: String, overrides: [String: Any] = [:]) {
        locked {
            var nw = Self.baseNetwork(id: id)
            nw["name"] = name
            Self.fillConnected(&nw)
            for (k, v) in overrides { nw[k] = v }
            networks[id] = nw
        }
    }

    func setStatus(_ id: String, _ status: String) {
        locked { networks[id]?["status"] = status }
    }

    /// Marks a network as needing SSO login, with an authentication URL.
    func requireAuthentication(id: String, url: String) {
        locked {
            networks[id]?["status"] = "AUTHENTICATION_REQUIRED"
            networks[id]?["ssoEnabled"] = true
            networks[id]?["authenticationURL"] = url
        }
    }

    /// Moves a connecting network to OK right now.
    func connectNow(_ id: String) {
        locked { Self.markConnected(&networks, id: id) }
    }

    func network(_ id: String) -> [String: Any]? {
        locked { networks[id] }
    }

    var networkIDs: [String] { locked { Array(networks.keys).sorted() } }

    /// "METHOD /path" for every request the fake has answered or dropped, oldest first.
    var requests: [String] { locked { requestLog } }

    /// Request body per logged request, same order as `requests` ("" for bodyless requests).
    var requestBodies: [String] { locked { bodyLog } }

    func resetRequests() { locked { requestLog = []; bodyLog = [] } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    // MARK: - Network state

    private static func baseNetwork(id: String) -> [String: Any] {
        [
            "id": id, "name": "", "status": "REQUESTING_CONFIGURATION", "type": "PRIVATE",
            "mac": "aa:bb:cc:dd:ee:ff", "portDeviceName": "ztfake0",
            "allowManaged": true, "allowGlobal": false, "allowDefault": false, "allowDNS": false,
            "assignedAddresses": [String](), "routes": [[String: String]](),
            "dns": [String: Any](), "ssoEnabled": false, "netconfRevision": 0,
        ]
    }

    private static func fillConnected(_ nw: inout [String: Any]) {
        nw["status"] = "OK"
        nw["assignedAddresses"] = ["10.147.19.2/24"]
        nw["routes"] = [["target": "10.147.19.0/24", "via": ""]]
        if (nw["name"] as? String ?? "").isEmpty {
            nw["name"] = "fake-" + String((nw["id"] as? String ?? "").prefix(6))
        }
        nw["netconfRevision"] = (nw["netconfRevision"] as? Int ?? 0) + 1
    }

    private static func markConnected(_ networks: inout [String: [String: Any]], id: String) {
        guard var nw = networks[id], nw["status"] as? String == "REQUESTING_CONFIGURATION" else { return }
        fillConnected(&nw)
        networks[id] = nw
    }

    private func scheduleConnect(_ id: String) {
        guard let delay = connectDelay else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.locked { Self.markConnected(&self.networks, id: id) }
        }
    }

    // MARK: - HTTP

    private struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private struct Reply {
        var status: Int
        var body: Data
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.respond(to: request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    /// Returns a request once the headers and the full Content-Length body have arrived.
    private static func parse(_ data: Data) -> Request? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: separator) else { return nil }
        // Lossy decoding is fine for a test server's request head.
        // swiftlint:disable:next optional_data_string_conversion
        let head = String(decoding: data[data.startIndex..<range.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = range.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return nil }
        let body = data[bodyStart..<(bodyStart + length)]
        return Request(
            method: String(requestLine[0]), path: String(requestLine[1]),
            headers: headers, body: Data(body))
    }

    private func respond(to request: Request, on connection: NWConnection) {
        let (reply, delay, drop): (Reply?, TimeInterval, Bool) = locked {
            requestLog.append("\(request.method) \(request.path)")
            // swiftlint:disable:next optional_data_string_conversion
            bodyLog.append(String(decoding: request.body, as: UTF8.self)) // log only; lossy is fine
            if dropConnections { return (nil, 0, true) }
            return (route(request), responseDelay, false)
        }
        if drop {
            connection.cancel()
            return
        }
        guard let reply else {
            connection.cancel()
            return
        }
        let send = {
            let head = "HTTP/1.1 \(reply.status) \(Self.reason(reply.status))\r\n"
                + "Content-Type: application/json\r\nContent-Length: \(reply.body.count)\r\n"
                + "Connection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(reply.body)
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
        }
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay, execute: send)
        } else {
            send()
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        default: return "Error"
        }
    }

    /// Must be called with `lock` held.
    private func route(_ request: Request) -> Reply {
        if rejectAuth || request.headers["x-zt1-auth"] != token {
            return json(403, ["error": "forbidden"])
        }
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        let parts = path.split(separator: "/").map(String.init)

        switch (request.method, parts.count) {
        case ("GET", 1) where parts[0] == "status":
            return json(200, [
                "address": Self.nodeAddress, "version": "1.14.0-fake", "online": true,
                "clock": Int(Date().timeIntervalSince1970 * 1000),
            ])
        case ("GET", 1) where parts[0] == "network":
            return json(200, networks.values.sorted { ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "") })
        case ("GET", 2) where parts[0] == "network":
            guard let nw = networks[parts[1]] else { return json(404, ["error": "not found"]) }
            return json(200, nw)
        case ("POST", 2) where parts[0] == "network":
            if let status = failNextPostStatus {
                failPostsRemaining -= 1
                if failPostsRemaining <= 0 { failNextPostStatus = nil }
                return json(status, ["error": "injected failure"])
            }
            return post(id: parts[1], body: request.body)
        case ("DELETE", 2) where parts[0] == "network":
            guard networks.removeValue(forKey: parts[1]) != nil else {
                return json(404, ["error": "not found"])
            }
            return json(200, ["result": true])
        default:
            return json(404, ["error": "not found"])
        }
    }

    /// Must be called with `lock` held.
    private func post(id: String, body: Data) -> Reply {
        guard id.count == 16, id.allSatisfy({ $0.isHexDigit }) else {
            return json(400, ["error": "invalid network id"])
        }
        var fields: [String: Any] = [:]
        if !body.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                return json(400, ["error": "invalid json"])
            }
            fields = parsed
        }
        // The service owns identity and status; everything else is a settable field.
        fields.removeValue(forKey: "id")
        fields.removeValue(forKey: "status")

        if var existing = networks[id] {
            for (k, v) in fields { existing[k] = v }
            networks[id] = existing
            return json(200, existing)
        }
        var created = Self.baseNetwork(id: id)
        for (k, v) in fields { created[k] = v }
        networks[id] = created
        scheduleConnect(id)
        return json(200, created)
    }

    private func json(_ status: Int, _ object: Any) -> Reply {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return Reply(status: status, body: data)
    }
}
