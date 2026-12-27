import Foundation
import Network

struct OriginRequest {
    let path: String
    let range: String?
    let headers: [String: String]
}

struct OriginResponse {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    /// Send only this many body bytes, then follow `afterTruncation`.
    var sendOnly: Int?
    var afterTruncation: Truncation = .close
    /// Lets the client send more requests on the same connection.
    var keepAlive = false
    enum Truncation { case close, hang }

    static func text(_ string: String, status: Int = 200) -> OriginResponse {
        OriginResponse(status: status, body: Data(string.utf8))
    }

    /// Serves `body` the way a CDN does: 206 + Content-Range for a satisfiable range.
    static func file(_ body: Data, for request: OriginRequest) -> OriginResponse {
        guard let range = request.range?.replacingOccurrences(of: "bytes=", with: "") else {
            return OriginResponse(body: body)
        }
        let parts = range.components(separatedBy: "-")
        let start = Int(parts[0])!
        guard start < body.count else {
            return OriginResponse(status: 416, headers: ["Content-Range": "bytes */\(body.count)"])
        }
        let end = min(Int(parts[1]) ?? Int.max, body.count - 1)
        return OriginResponse(
            status: 206,
            headers: ["Content-Range": "bytes \(start)-\(end)/\(body.count)"],
            body: body.subdata(in: start..<(end + 1))
        )
    }
}

/// A scriptable stand-in for a CDN, which records every request that reaches it.
final class OriginServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "origin")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var log: [OriginRequest] = []
    private var handler: (OriginRequest) -> OriginResponse

    var port: Int { Int(listener.port!.rawValue) }
    var requests: [OriginRequest] { lock.withLock { log } }
    var connectionCount: Int { lock.withLock { connections.count } }

    init(_ handler: @escaping (OriginRequest) -> OriginResponse) throws {
        self.handler = handler
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    func url(_ path: String) -> String { "http://127.0.0.1:\(port)/\(path)" }

    func respond(_ handler: @escaping (OriginRequest) -> OriginResponse) {
        lock.withLock { self.handler = handler }
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections }.forEach { $0.forceCancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty else { return connection.cancel() }
            let buffer = buffered + data
            guard buffer.range(of: Data("\r\n\r\n".utf8)) != nil else { return self.read(connection, buffer) }
            let lines = String(decoding: buffer, as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let path = String(lines[0].components(separatedBy: " ")[1].dropFirst())
            let request = OriginRequest(path: path, range: headers["range"], headers: headers)
            let handler = self.lock.withLock { () -> (OriginRequest) -> OriginResponse in
                self.log.append(request)
                return self.handler
            }
            self.send(handler(request), on: connection)
        }
    }

    private func send(_ response: OriginResponse, on connection: NWConnection) {
        var headers = response.headers
        headers["Connection"] = response.keepAlive ? "keep-alive" : "close"
        if headers["Transfer-Encoding"] == nil { headers["Content-Length"] = "\(response.body.count)" }
        var data = Data("HTTP/1.1 \(response.status) X\r\n".utf8)
        for (key, value) in headers { data += Data("\(key): \(value)\r\n".utf8) }
        data += Data("\r\n".utf8) + response.body.prefix(response.sendOnly ?? response.body.count)
        let hang = response.sendOnly != nil && response.afterTruncation == .hang
        let staysOpen = hang || response.keepAlive
        connection.send(content: data, contentContext: staysOpen ? .defaultMessage : .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in })
        if response.keepAlive { read(connection, Data()) }
    }
}
