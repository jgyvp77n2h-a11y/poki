import Darwin
import Foundation
import Network
import PokiCore

/// The owner's own MCP endpoint on this phone, for clients on the same tailnet.
///
/// Streamable HTTP (POST /mcp, JSON answers only) with a bearer token, handed to `PokiCore.handle`
/// — the same MCP server the relay forwards to. Nothing else is here: no relay, no account, no
/// listener beyond the tailnet. A connection from any other address is dropped before its request
/// is read, so the phone's Wi-Fi network cannot reach it even while the listener runs.
final class LocalMCPServer: @unchecked Sendable {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Poki's own port, away from the daemon's 47825 and WDA's 8100.
    static let defaultPort: UInt16 = 47830
    static let bodyLimit = 8 << 20

    let port: UInt16
    private let token: String
    private let handler: @Sendable (RelayRequest) async -> RelayResponse
    private let queue = DispatchQueue(label: "nz.zheha.poki.local-mcp")
    private var listener: NWListener?
    private(set) var running = false
    var onState: (@Sendable (Bool, String?) -> Void)?

    init(port: UInt16 = LocalMCPServer.defaultPort, token: String,
         handler: @escaping @Sendable (RelayRequest) async -> RelayResponse) {
        self.port = port
        self.token = token
        self.handler = handler
    }

    // MARK: Life

    func start() throws {
        guard listener == nil else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw Failure(message: "Port \(port) is not one iOS takes.")
        }
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.running = true
                self.onState?(true, nil)
            case .failed(let error):
                self.running = false
                self.listener?.cancel()
                self.listener = nil
                self.onState?(false, error.localizedDescription)
            case .cancelled:
                self.running = false
                self.onState?(false, nil)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        // Only the tailnet: 100.64.0.0/10 (Tailscale's IPv4 range), the phone's own loopback for
        // in-app checks, and Tailscale's fd7a:115c:a1e0::/48. Everything else is dropped, so opening
        // this listener never opens the phone to the Wi-Fi network.
        guard Self.isTailnet(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        Task { [weak self] in
            guard let self else { connection.cancel(); return }
            await self.serve(connection)
        }
    }

    static func isTailnet(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        let text = "\(host)".lowercased()
        return text.hasPrefix("100.") || text.hasPrefix("127.") || text == "::1"
            || text.hasPrefix("fd7a:115c:a1e0") || text.hasPrefix("fd7a:115c:a1e1")
    }

    private func serve(_ connection: NWConnection) async {
        defer { connection.cancel() }
        while true {
            guard let request = await readRequest(connection) else { return }
            if request.path == "/health" {
                await send(connection, status: 200, headers: ["content-type": "application/json"],
                           body: "{\"ok\":true,\"server\":\"poki-local-mcp\",\"port\":\(port)}",
                           keepAlive: request.keepAlive)
                if !request.keepAlive { return }
                continue
            }
            guard request.path == "/mcp" || request.path == "/mcp/" else {
                await send(connection, status: 404, headers: ["content-type": "application/json"],
                           body: "{\"error\":\"not found\"}", keepAlive: request.keepAlive)
                if !request.keepAlive { return }
                continue
            }
            guard let given = request.headers["authorization"], authorized(given) else {
                await send(connection, status: 401,
                           headers: ["content-type": "application/json",
                                     "www-authenticate": "Bearer realm=\"poki\""],
                           body: "{\"error\":\"unauthorized\"}", keepAlive: request.keepAlive)
                if !request.keepAlive { return }
                continue
            }
            let relay = RelayRequest(id: UUID().uuidString.lowercased(),
                                     method: request.method,
                                     headers: request.headers,
                                     body: request.body,
                                     answerBy: nil)
            let response = await handler(relay)
            await send(connection, status: response.status, headers: response.headers,
                       body: response.body, keepAlive: request.keepAlive)
            if !request.keepAlive { return }
        }
    }

    private func authorized(_ header: String) -> Bool {
        let prefix = "bearer "
        guard header.lowercased().hasPrefix(prefix) else { return false }
        let given = String(header.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return Self.constantTimeEquals(given, token)
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    // MARK: HTTP

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: String
        var keepAlive: Bool
    }

    private func readRequest(_ connection: NWConnection) async -> HTTPRequest? {
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard let chunk = await receive(connection), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            if buffer.count > 96 * 1024 { return nil }
            headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
        }
        guard let end = headerEnd,
              let text = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let path = target.split(separator: "?").first.map(String.init) ?? target
        var body = Data(buffer[end.upperBound...])

        if let encoding = headers["transfer-encoding"], encoding.lowercased().contains("chunked") {
            while true {
                if let decoded = dechunk(body) {
                    body = decoded
                    break
                }
                guard body.count <= Self.bodyLimit, let chunk = await receive(connection), !chunk.isEmpty else { return nil }
                body.append(chunk)
            }
        } else if let lengthText = headers["content-length"], let length = Int(lengthText) {
            guard length >= 0, length <= Self.bodyLimit else { return nil }
            while body.count < length {
                guard let chunk = await receive(connection), !chunk.isEmpty else { return nil }
                body.append(chunk)
            }
            body = Data(body.prefix(length))
        } else {
            body = Data()
        }

        let keepAlive: Bool
        if let connectionHeader = headers["connection"]?.lowercased() {
            keepAlive = connectionHeader.contains("keep-alive")
        } else {
            keepAlive = true
        }
        return HTTPRequest(method: method, path: path, headers: headers,
                           body: String(decoding: body, as: UTF8.self), keepAlive: keepAlive)
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete || error != nil {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func dechunk(_ data: Data) -> Data? {
        var rest = data[...]
        var out = Data()
        while true {
            guard let lineEnd = rest.range(of: Data("\r\n".utf8)) else { return nil }
            let line = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self)
            let sizeText = line.split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            rest = rest[lineEnd.upperBound...]
            if size == 0 { return out }
            guard rest.count >= size + 2 else { return nil }
            out.append(rest.prefix(size))
            rest = rest.dropFirst(size + 2)
        }
    }

    private func send(_ connection: NWConnection, status: Int, headers: [String: String],
                      body: String, keepAlive: Bool) async {
        var merged = headers
        merged["content-length"] = String(body.utf8.count)
        merged["connection"] = keepAlive ? "keep-alive" : "close"
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (key, value) in merged.sorted(by: { $0.key < $1.key }) {
            text += "\(key): \(value)\r\n"
        }
        text += "\r\n"
        var data = Data(text.utf8)
        data.append(Data(body.utf8))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

// MARK: - The phone's tailnet addresses

extension LocalMCPServer {
    /// The IPv4 addresses Tailscale gives this phone (100.64.0.0/10, on its utun interface). Empty
    /// when Tailscale is off or not signed in, which the settings page says instead of a dead URL.
    static func tailnetAddresses() -> [String] {
        var addresses: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let interface = pointer.pointee
            defer { cursor = interface.ifa_next }
            guard let size = interface.ifa_addr, size.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("utun") else { continue }
            let address = size.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let ip = String(cString: inet_ntoa(address))
            if ip.hasPrefix("100.") { addresses.append(ip) }
        }
        return addresses
    }
}
