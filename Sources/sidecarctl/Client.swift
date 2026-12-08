import Foundation

/// SSH 等非图形会话里无法直接调用随航，改为请求本机守护进程的 HTTP 接口。
enum Client {
    static func call(path: String, query: [String: String], port: UInt16, timeout: TimeInterval = 150) throws -> ActionResult {
        guard let token = Config.existingToken() else {
            throw SidecarError.failed("找不到令牌文件 \(Config.tokenFile.path)，守护进程可能尚未安装")
        }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        comps.path = path
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = comps.url else { throw SidecarError.failed("URL 无效") }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        final class Box: @unchecked Sendable { var data: Data?; var error: Error? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, _, error in
            box.data = data
            box.error = error
            sem.signal()
        }.resume()
        sem.wait()

        if let error = box.error {
            throw SidecarError.failed("无法连接本机守护进程（127.0.0.1:\(port)）：\(error.localizedDescription)。请确认已登录图形界面且 LaunchAgent 在运行")
        }
        guard let data = box.data, let result = try? JSONDecoder().decode(ActionResult.self, from: data) else {
            throw SidecarError.failed("守护进程返回了无法解析的内容")
        }
        return result
    }
}
