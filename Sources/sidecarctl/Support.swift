import Foundation
import Security

enum Config {
    static let version = "0.1.0"
    static let defaultPort: UInt16 = 18765
    static let label = "local.sidecar-auto"

    static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/sidecar-auto", isDirectory: true)
    }

    static var tokenFile: URL { supportDir.appendingPathComponent("token") }

    /// 读取访问令牌；不存在时生成一个 48 位十六进制令牌，文件权限 0600。
    static func token(rotate: Bool = false) throws -> String {
        let fm = FileManager.default
        if !rotate, let data = try? Data(contentsOf: tokenFile),
           let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !s.isEmpty {
            return s
        }
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var bytes = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw SidecarError.failed("无法生成随机令牌")
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try Data((token + "\n").utf8).write(to: tokenFile, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
        return token
    }

    static func existingToken() -> String? {
        guard let data = try? Data(contentsOf: tokenFile),
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }
}

enum Session {
    /// 当前进程是否处于有图形访问权限的登录会话（Aqua）。
    /// SSH 登录的会话没有图形访问权限，随航调用需要转交给图形会话中的守护进程。
    static func hasGraphicAccess() -> Bool {
        var sid = SecuritySessionId()
        var attrs = SessionAttributeBits()
        let callerSession = SecuritySessionId(bitPattern: -1) // callerSecuritySession
        guard SessionGetInfo(callerSession, &sid, &attrs) == errSecSuccess else { return true }
        return attrs.contains(.sessionHasGraphicAccess)
    }
}

enum Log {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    private static let lock = NSLock()

    static func info(_ msg: String) {
        lock.lock(); defer { lock.unlock() }
        FileHandle.standardError.write(Data("[\(formatter.string(from: Date()))] \(msg)\n".utf8))
    }
}

/// 常量时间比较，避免按字节提前返回泄露令牌信息。
func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    for i in 0..<max(x.count, y.count) {
        let p = i < x.count ? x[i] : 0
        let q = i < y.count ? y[i] : 0
        diff |= p ^ q
    }
    return diff == 0
}
