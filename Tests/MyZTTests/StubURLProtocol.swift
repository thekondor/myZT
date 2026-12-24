// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Foundation

final class StubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int
        var body: Data
        var location: String?
        static func redirect(to location: String) -> Stub {
            Stub(status: 302, body: Data(), location: location)
        }
        static func json(_ status: Int, _ object: Any) -> Stub {
            guard let body = try? JSONSerialization.data(withJSONObject: object) else {
                preconditionFailure("stub object is not valid JSON: \(object)")
            }
            return Stub(status: status, body: body)
        }
    }

    static var handler: ((URLRequest) -> Stub?)?
    static var requests: [URLRequest] = []

    static func reset() {
        handler = nil
        requests = []
    }

    static func body(of request: URLRequest) -> String? {
        if let data = request.httpBody { return String(data: data, encoding: .utf8) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(data: data, encoding: .utf8)
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let stub = Self.handler?(request)
        guard let stub, stub.status != 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if let location = stub.location, let target = URL(string: location) {
            let redirect = HTTPURLResponse(
                url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
                headerFields: ["Location": location])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

enum Fixtures {
    static func status(clock: Int = 1000) -> [String: Any] {
        ["address": "8ac7230489", "version": "1.14.0", "clock": clock]
    }

    static func network(
        id: String = "8286ac0e4c123456",
        status: String = "OK",
        allowDNS: Bool = false,
        revision: Int = 5
    ) -> [String: Any] {
        [
            "id": id, "name": "home-lab", "status": status, "type": "PRIVATE",
            "mac": "aa:bb:cc:dd:ee:ff", "portDeviceName": "zt0",
            "allowManaged": true, "allowGlobal": false, "allowDefault": false,
            "allowDNS": allowDNS,
            "assignedAddresses": ["10.147.19.2/24"],
            "routes": [["target": "10.0.0.0/8", "via": "10.147.19.1"]],
            "dns": ["domain": "lab.zt"],
            "netconfRevision": revision,
        ]
    }
}
