import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let remote: String
}

struct HTTPResponse {
    var status: Int
    var body: Data
    var contentType = "application/json; charset=utf-8"

    static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? enc.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, body: data + Data("\n".utf8))
    }
}

/// 只处理简单 GET/POST 请求的最小 HTTP 服务，供 iPad 快捷指令调用。
final class HTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "sidecar-auto.http")
    private let handler: (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void

    init(port: UInt16, bind: String?, handler: @escaping (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw SidecarError.failed("端口无效：\(port)") }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let bind, !bind.isEmpty {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(bind), port: nwPort)
            listener = try NWListener(using: params)
        } else {
            listener = try NWListener(using: params, on: nwPort)
        }
        self.handler = handler
    }

    func start() {
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: Log.info("HTTP 服务已监听端口 \(self.listener.port?.rawValue ?? 0)")
            case .failed(let err):
                Log.info("HTTP 服务失败：\(err)，进程退出由 launchd 重启")
                exit(3)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 60) { conn.cancel() }
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = buf.subdata(in: buf.startIndex..<range.lowerBound)
                self.dispatch(conn, head: head)
            } else if error != nil || isComplete || buf.count > 32 * 1024 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func dispatch(_ conn: NWConnection, head: Data) {
        guard let text = String(data: head, encoding: .utf8) else { conn.cancel(); return }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ").map(String.init) ?? []
        guard parts.count >= 2 else { conn.cancel(); return }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let key = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        }
        let comps = URLComponents(string: parts[1])
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }

        var remote = "?"
        if case let .hostPort(host, _) = conn.endpoint { remote = "\(host)" }

        let req = HTTPRequest(method: parts[0].uppercased(), path: comps?.path ?? parts[1],
                              query: query, headers: headers, remote: remote)
        handler(req) { [weak self] resp in self?.send(conn, resp) }
    }

    private func send(_ conn: NWConnection, _ resp: HTTPResponse) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found",
                      405: "Method Not Allowed", 500: "Internal Server Error", 502: "Bad Gateway"][resp.status] ?? "OK"
        var head = "HTTP/1.1 \(resp.status) \(reason)\r\n"
        head += "Content-Type: \(resp.contentType)\r\n"
        head += "Content-Length: \(resp.body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + resp.body, completion: .contentProcessed { _ in conn.cancel() })
    }
}
