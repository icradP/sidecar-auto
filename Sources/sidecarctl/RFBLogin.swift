import CommonCrypto
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SystemConfiguration

/// 本机屏幕共享（RFB）客户端：用 Apple 认证（安全类型 30，账户名 + 密码）登录，
/// 然后向登录窗口发送按键输入密码并回车。只连接 127.0.0.1，不经过网络。
final class RFBLogin {
    private let fd: Int32
    /// 步骤记录，不含密码
    var trace: (String) -> Void = { _ in }

    init(host: String = "127.0.0.1", port: UInt16 = 5900, timeout: TimeInterval = 15) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SidecarError.failed("创建套接字失败") }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            close(fd)
            throw SidecarError.failed("连不上屏幕共享（\(host):\(port)）。请确认「系统设置 → 通用 → 共享 → 屏幕共享」已打开")
        }
    }

    deinit { close(fd) }

    // MARK: - 流程

    /// 认证；typePassword 为 true 时随后在登录窗口输入密码并回车。
    func login(user: String, password: String, typePassword: Bool) throws {
        let version = try read(12)
        trace("服务端版本 \(String(bytes: version, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?")")
        guard String(bytes: version, encoding: .ascii)?.hasPrefix("RFB 003.") == true else {
            throw SidecarError.failed("屏幕共享返回了未知的协议版本")
        }
        try write(Array("RFB 003.008\n".utf8))

        let count = Int(try read(1)[0])
        if count == 0 { throw SidecarError.failed("屏幕共享拒绝连接：\(try readReason())") }
        let types = try read(count)
        trace("安全类型 \(types)")
        guard types.contains(30) else {
            throw SidecarError.failed("屏幕共享不提供 Apple 认证（类型 30），提供的是 \(types)")
        }
        try write([30])
        try appleAuth(user: user, password: password)
        trace("认证成功（账户 \(user)）")

        try write([1]) // ClientInit：共享模式
        let head = try read(24)
        let nameLen = Int(UInt32(bigEndian: head[20..<24].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        _ = try read(min(nameLen, 4096))
        width = Int(head[0]) << 8 | Int(head[1])
        height = Int(head[2]) << 8 | Int(head[3])
        trace("屏幕 \(width)x\(height)")

        // 32 位 BGRX、原始编码；先完整取一帧画面，确认会话已经就绪。
        try write([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        try write([2, 0, 0, 1, 0, 0, 0, 0])
        try snapshot(typePassword ? "1-before" : "auth-test", save: savePNG || !typePassword)
        guard typePassword else { return }

        // 移动鼠标、按一次 Shift 唤醒无头登录窗口，等密码框获得焦点后再输入
        try pointer(x: width / 2, y: height / 2)
        try tap(0xFFE1)
        Thread.sleep(forTimeInterval: 1.0)
        try snapshot("2-awake", save: savePNG)

        // 首轮用实测稳过的 0.14s 间隔；若未登录，3.5 秒内快速进入下一轮重试，避免白等 10 秒。
        let delays: [TimeInterval] = [0.14, 0.22, 0.35]
        for (i, delay) in delays.enumerated() {
            let n = i + 1
            if n > 1 {
                for _ in 0..<(password.unicodeScalars.count + 4) {
                    try tap(0xFF08, gap: 0.04) // BackSpace
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            for scalar in password.unicodeScalars {
                try type(scalar, gap: delay)
            }
            trace("第 \(n) 次：已发送 \(password.unicodeScalars.count) 个字符（间隔 \(delay) 秒）")
            Thread.sleep(forTimeInterval: 0.15)
            if savePNG { try? snapshot("3-typed-\(n)") }
            try tap(0xFF0D) // Return
            trace("第 \(n) 次：已发送回车")
            let waitSecs: TimeInterval = (n < delays.count) ? 3.5 : 8.0
            let deadline = Date().addingTimeInterval(waitSecs)
            while Date() < deadline {
                if isLoggedIn() { return }
                Thread.sleep(forTimeInterval: 0.1)
            }
            try? snapshot("4-after-\(n)")
        }
    }

    /// 为 true 时保存每一步的截图；默认只在输入后仍未登录时保存
    var savePNG = false

    /// 判断是否已登录，由调用方提供
    var isLoggedIn: () -> Bool = { false }

    // MARK: - 画面快照（诊断用）

    private var width = 0
    private var height = 0
    /// 快照保存目录；为 nil 时不保存
    var snapshotDir: URL?

    private func snapshot(_ name: String, save: Bool = true) throws {
        guard width > 0, height > 0 else { return }
        if !save {
            // 不写 PNG 文件，但仍向 screensharingd 请求完整帧（本机回环仅几十毫秒），确保无头虚拟控制台完成激活。
            try write([3, 0, 0, 0, 0, 0, UInt8(width >> 8), UInt8(width & 0xFF), UInt8(height >> 8), UInt8(height & 0xFF)])
            var dummy: [UInt8]? = nil
            try readUpdate(into: &dummy)
            return
        }
        guard let dir = snapshotDir else { return }
        var fb: [UInt8]? = [UInt8](repeating: 0, count: width * height * 4)
        try write([3, 0, 0, 0, 0, 0, UInt8(width >> 8), UInt8(width & 0xFF), UInt8(height >> 8), UInt8(height & 0xFF)])
        try readUpdate(into: &fb)
        guard let pixels = fb else { return }
        let url = dir.appendingPathComponent("sidecar-auto-login-\(name).png")
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            trace("快照 \(name) 生成失败")
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        trace("快照已保存 \(url.path)")
    }

    /// 读取服务端消息，直到收到一次 FramebufferUpdate。fb 为 nil 时丢弃像素数据。
    private func readUpdate(into fb: inout [UInt8]?) throws {
        while true {
            let type = try read(1)[0]
            switch type {
            case 0:
                _ = try read(1)
                let n = try read(2)
                let rects = Int(n[0]) << 8 | Int(n[1])
                for _ in 0..<rects {
                    let r = try read(12)
                    let x = Int(r[0]) << 8 | Int(r[1]), y = Int(r[2]) << 8 | Int(r[3])
                    let w = Int(r[4]) << 8 | Int(r[5]), h = Int(r[6]) << 8 | Int(r[7])
                    let enc = Int32(bitPattern: UInt32(r[8]) << 24 | UInt32(r[9]) << 16 | UInt32(r[10]) << 8 | UInt32(r[11]))
                    guard enc == 0 else { throw SidecarError.failed("屏幕共享返回了未请求的编码 \(enc)") }
                    let total = w * h * 4
                    if fb != nil {
                        let data = try read(total)
                        for row in 0..<h where y + row < height {
                            let cols = max(0, min(w, width - x))
                            guard cols > 0 else { continue }
                            let src = row * w * 4, dst = ((y + row) * width + x) * 4
                            fb!.replaceSubrange(dst..<dst + cols * 4, with: data[src..<src + cols * 4])
                        }
                    } else {
                        var left = total
                        while left > 0 {
                            let chunk = min(left, 65536)
                            _ = try read(chunk)
                            left -= chunk
                        }
                    }
                }
                return
            case 1:
                let h = try read(5)
                let colours = Int(h[3]) << 8 | Int(h[4])
                _ = try read(colours * 6)
            case 2:
                continue
            case 3:
                let h = try read(7)
                let len = Int(h[3]) << 24 | Int(h[4]) << 16 | Int(h[5]) << 8 | Int(h[6])
                _ = try read(min(len, 1 << 20))
            default:
                throw SidecarError.failed("屏幕共享返回了未知消息 \(type)")
            }
        }
    }

    private func pointer(x: Int, y: Int) throws {
        try write([5, 0, UInt8(x >> 8), UInt8(x & 0xFF), UInt8(y >> 8), UInt8(y & 0xFF)])
    }

    private func appleAuth(user: String, password: String) throws {
        let params = try read(4)
        let generator = UInt32(params[0]) << 8 | UInt32(params[1])
        let keyLen = Int(params[2]) << 8 | Int(params[3])
        guard keyLen > 0 && keyLen <= 1024 else { throw SidecarError.failed("认证参数异常（密钥长度 \(keyLen)）") }
        let prime = BigUInt(bytes: try read(keyLen))
        let serverPub = BigUInt(bytes: try read(keyLen))

        var privBytes = [UInt8](repeating: 0, count: keyLen)
        guard SecRandomCopyBytes(kSecRandomDefault, privBytes.count, &privBytes) == errSecSuccess else {
            throw SidecarError.failed("无法生成随机数")
        }
        let priv = BigUInt(bytes: privBytes)
        let pub = BigUInt.modPow(BigUInt(generator), priv, prime)
        let shared = BigUInt.modPow(serverPub, priv, prime)
        let key = Array(Insecure.MD5.hash(data: Data(shared.bytes(length: keyLen))))

        var creds = [UInt8](repeating: 0, count: 128)
        guard SecRandomCopyBytes(kSecRandomDefault, creds.count, &creds) == errSecSuccess else {
            throw SidecarError.failed("无法生成随机数")
        }
        let u = Array(user.utf8), p = Array(password.utf8)
        guard u.count < 64, p.count < 64 else { throw SidecarError.failed("账户名或密码超过 63 字节，Apple 认证不支持") }
        for (i, b) in u.enumerated() { creds[i] = b }
        creds[u.count] = 0
        for (i, b) in p.enumerated() { creds[64 + i] = b }
        creds[64 + p.count] = 0

        let encrypted = try aes128ECB(key: key, data: creds)
        for i in creds.indices { creds[i] = 0 }
        try write(encrypted + pub.bytes(length: keyLen))

        let result = try read(4)
        if result != [0, 0, 0, 0] {
            let reason = (try? readReason()) ?? ""
            throw SidecarError.failed("屏幕共享认证失败（账户名或密码错误）\(reason.isEmpty ? "" : "：\(reason)")")
        }
    }

    // MARK: - 按键

    private static let shifted = Set("~!@#$%^&*()_+{}|:\"<>?".unicodeScalars)

    private func type(_ s: Unicode.Scalar, gap: TimeInterval) throws {
        let v = s.value
        let keysym: UInt32 = (0x20...0x7E).contains(v) || (0xA0...0xFF).contains(v) ? v : (0x0100_0000 | v)
        let needShift = (0x41...0x5A).contains(v) || Self.shifted.contains(s)
        if needShift { try key(0xFFE1, down: true); Thread.sleep(forTimeInterval: 0.025) }
        try key(keysym, down: true)
        Thread.sleep(forTimeInterval: 0.025)
        try key(keysym, down: false)
        if needShift { Thread.sleep(forTimeInterval: 0.025); try key(0xFFE1, down: false) }
        Thread.sleep(forTimeInterval: gap)
    }

    private func tap(_ keysym: UInt32, gap: TimeInterval = 0.04) throws {
        try key(keysym, down: true)
        Thread.sleep(forTimeInterval: 0.025)
        try key(keysym, down: false)
        Thread.sleep(forTimeInterval: gap)
    }

    private func key(_ keysym: UInt32, down: Bool) throws {
        let k = keysym.bigEndian
        var msg: [UInt8] = [4, down ? 1 : 0, 0, 0]
        withUnsafeBytes(of: k) { msg.append(contentsOf: $0) }
        try write(msg)
    }

    // MARK: - IO

    private func read(_ n: Int) throws -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, n - got) }
            if r <= 0 { throw SidecarError.failed("屏幕共享连接中断或超时") }
            got += r
        }
        return buf
    }

    private func write(_ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let r = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
            if r <= 0 { throw SidecarError.failed("向屏幕共享写入失败") }
            sent += r
        }
    }

    private func readReason() throws -> String {
        let lenBytes = try read(4)
        let len = Int(UInt32(lenBytes[0]) << 24 | UInt32(lenBytes[1]) << 16 | UInt32(lenBytes[2]) << 8 | UInt32(lenBytes[3]))
        return String(bytes: try read(min(len, 1024)), encoding: .utf8) ?? ""
    }

    private func aes128ECB(key: [UInt8], data: [UInt8]) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, data, data.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw SidecarError.failed("AES 加密失败（\(status)）") }
        return Array(out.prefix(moved))
    }
}

enum Console {
    /// 当前占用屏幕的用户；登录窗口阶段返回 nil。
    static func user() -> String? {
        guard let name = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String? else { return nil }
        return (name.isEmpty || name == "loginwindow") ? nil : name
    }
}

enum Password {
    /// 读取顺序：环境变量 SIDECARCTL_PASSWORD → 终端无回显输入 → 标准输入第一行。
    /// 快捷指令推荐：在「通过 SSH 运行脚本」的「输入」中传入密码，脚本填 ~/.local/bin/sidecarctl up
    static func read(prompt: String) throws -> String {
        if let env = ProcessInfo.processInfo.environment["SIDECARCTL_PASSWORD"], !env.isEmpty {
            return env
        }
        if isatty(STDIN_FILENO) != 0 {
            var buf = [CChar](repeating: 0, count: 256)
            guard readpassphrase(prompt, &buf, buf.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) != nil else {
                throw SidecarError.failed("读取密码失败")
            }
            defer { for i in buf.indices { buf[i] = 0 } }
            return String(cString: buf)
        }
        guard let line = Swift.readLine(strippingNewline: true) else {
            throw SidecarError.failed("没有收到密码。请在快捷指令「通过 SSH 运行脚本」的「输入」中传入密码，脚本填 ~/.local/bin/sidecarctl up")
        }
        let pw = line.hasSuffix("\r") ? String(line.dropLast()) : line
        guard !pw.isEmpty else { throw SidecarError.failed("密码为空") }
        return pw
    }
}
