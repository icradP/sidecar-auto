import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

struct DiscoveryReply: Codable {
    let service: String
    let host: String
    let ips: [String]
    let stage: String
    let sshPort: Int
}

struct HotspotCredential: Codable {
    let ssid: String
    let password: String?
}

enum NetInfo {
    static let discoveryPort: UInt16 = 18766
    static let discoveryProbe = "SIDECAR_AUTO?"

    struct InterfaceIPv4 {
        let name: String
        let ip: String
        let broadcast: String?
        let isLoopback: Bool
        let isLinkLocal: Bool
    }

    static func localHost() -> String {
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty {
            return "\(name).local"
        }
        let h = ProcessInfo.processInfo.hostName
        return h.hasSuffix(".local") ? h : "\(h).local"
    }

    static func ipv4Interfaces() -> [InterfaceIPv4] {
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return [] }
        defer { freeifaddrs(ptr) }

        var result: [InterfaceIPv4] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cur?.pointee {
            defer { cur = ifa.ifa_next }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0,
                  let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard let ip = ipv4String(addr) else { continue }
            var bcast: String?
            if (flags & IFF_BROADCAST) != 0, let dst = ifa.ifa_dstaddr, dst.pointee.sa_family == sa_family_t(AF_INET) {
                bcast = ipv4String(dst)
            }
            result.append(InterfaceIPv4(
                name: name,
                ip: ip,
                broadcast: bcast,
                isLoopback: (flags & IFF_LOOPBACK) != 0 || ip.hasPrefix("127."),
                isLinkLocal: ip.hasPrefix("169.254.")
            ))
        }
        return result
    }

    /// 判断当前是否有可用网络：
    /// - 有线网卡（非 Wi-Fi 的 en*）只要有 IPv4（含 169.254 网线直连）即视为在线；
    /// - Wi-Fi 网卡需要拿到非 169.254 的 IPv4（路由器或手机热点 DHCP）才视为在线。
    static func hasReachableNetwork(wifiInterface: String) -> Bool {
        for item in ipv4Interfaces() where !item.isLoopback {
            if item.name == wifiInterface {
                if !item.isLinkLocal { return true }
            } else if item.name.hasPrefix("en") || item.name.hasPrefix("bridge") {
                return true
            }
        }
        return false
    }

    private static func ipv4String(_ sa: UnsafePointer<sockaddr>) -> String? {
        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
            var addr = sinPtr.pointee.sin_addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
            return String(cString: buf)
        }
    }
}

/// 局域网发现应答器（18766 端口）：
/// - UDP：收到 "SIDECAR_AUTO?" 广播时返回主机名、物理网卡 IPv4 与登录阶段；
/// - TCP：GET /ping 返回同一份只读身份 JSON，供 iPad 快捷指令在手机热点（组播受限）下快速定位 172.20.10.x 地址。
final class DiscoveryResponder {
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var httpPing: HTTPServer?
    private let queue = DispatchQueue(label: "sidecar-auto.discovery")

    @discardableResult
    func start(port: UInt16 = NetInfo.discoveryPort) -> Bool {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(sock)
            return false
        }
        fd = sock

        let src = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        src.setEventHandler { [weak self] in self?.handlePacket() }
        src.setCancelHandler { close(sock) }
        src.resume()
        source = src
        if let srv = try? HTTPServer(port: port, bind: nil, handler: { req, respond in
            guard req.method == "GET" && (req.path == "/ping" || req.path == "/") else {
                respond(.json(["ok": false], status: 404))
                return
            }
            respond(.json(Self.makeReply()))
        }) {
            srv.start()
            httpPing = srv
        }
        Log.info("局域网发现应答已监听 UDP/TCP 端口 \(port)")
        return true
    }

    static func makeReply() -> DiscoveryReply {
        let loggedIn = Console.user() != nil
        let ips = NetInfo.ipv4Interfaces()
            .filter { !$0.isLoopback && ($0.name.hasPrefix("en") || $0.name.hasPrefix("bridge")) }
            .map(\.ip)
        return DiscoveryReply(
            service: "sidecar-auto",
            host: NetInfo.localHost(),
            ips: Array(Set(ips)).sorted(),
            stage: loggedIn ? "desktop" : "loginwindow",
            sshPort: 22
        )
    }

    private func handlePacket() {
        var buf = [UInt8](repeating: 0, count: 512)
        var peer = sockaddr_in()
        var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = buf.withUnsafeMutableBytes { rawPtr in
            withUnsafeMutablePointer(to: &peer) { peerPtr in
                peerPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(fd, rawPtr.baseAddress, rawPtr.count, 0, saPtr, &peerLen)
                }
            }
        }
        guard n > 0 else { return }
        let msg = String(decoding: buf.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard msg.hasPrefix(NetInfo.discoveryProbe) else { return }

        let reply = Self.makeReply()
        guard let data = try? JSONEncoder().encode(reply) else { return }
        _ = data.withUnsafeBytes { rawPtr in
            withUnsafePointer(to: &peer) { peerPtr in
                peerPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(fd, rawPtr.baseAddress, data.count, 0, saPtr, peerLen)
                }
            }
        }
    }
}

/// 局域网主动广播探测（供其它设备或脚本寻找本机动态 IP）。
enum DiscoveryClient {
    static func discover(port: UInt16 = NetInfo.discoveryPort, timeout: TimeInterval = 2.0) throws -> [DiscoveryReply] {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { throw SidecarError.failed("创建 UDP 套接字失败") }
        defer { close(sock) }

        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var targets = Set(["255.255.255.255"])
        for item in NetInfo.ipv4Interfaces() where !item.isLoopback {
            if let b = item.broadcast { targets.insert(b) }
        }
        let payload = Array(NetInfo.discoveryProbe.utf8)
        for target in targets {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = port.bigEndian
            guard inet_pton(AF_INET, target, &dst.sin_addr) == 1 else { continue }
            _ = payload.withUnsafeBytes { rawPtr in
                withUnsafePointer(to: &dst) { dstPtr in
                    dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        sendto(sock, rawPtr.baseAddress, payload.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        var found: [String: DiscoveryReply] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 2048)
        while Date() < deadline {
            let n = buf.withUnsafeMutableBytes { recv(sock, $0.baseAddress, $0.count, 0) }
            if n > 0, let reply = try? JSONDecoder().decode(DiscoveryReply.self, from: Data(buf.prefix(n))) {
                found[reply.host] = reply
            }
        }
        return found.values.sorted { $0.host < $1.host }
    }
}

/// Wi-Fi 与手机热点兜底看门狗：
/// 连续检测不到有线或 Wi-Fi 可用 IPv4 时，先触发硬件扫描并尝试关联指定热点，仍离线则重启 Wi-Fi 触发系统钥匙串自动重连。
final class HotspotWatchdog {
    private let preferredSSIDs: [String]
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "sidecar-auto.wifi-watchdog")
    private var offlineTicks = 0

    static func shouldRun(ssids: [String]) -> Bool {
        !ssids.isEmpty || loadHotspotCredential() != nil
    }

    init(ssids: [String]) {
        if !ssids.isEmpty {
            self.preferredSSIDs = ssids
        } else if let cred = Self.loadHotspotCredential() {
            self.preferredSSIDs = [cred.ssid]
        } else {
            self.preferredSSIDs = []
        }
    }

    func start(interval: TimeInterval = 10) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        Log.info("网络看门狗已启动（候选热点：\(preferredSSIDs.joined(separator: ", "))）")
    }

    private func tick() {
        let iface = CWWiFiClient.shared().interface()
        let wifiName = iface?.interfaceName ?? "en1"
        if NetInfo.hasReachableNetwork(wifiInterface: wifiName) {
            if offlineTicks > 0 {
                let ips = NetInfo.ipv4Interfaces().filter { !$0.isLoopback }.map { "\($0.name)=\($0.ip)" }
                Log.info("网络已恢复：\(ips.joined(separator: ", "))")
            }
            offlineTicks = 0
            return
        }

        offlineTicks += 1
        guard let iface else { return }

        if !iface.powerOn() {
            Log.info("检测到离线且 Wi-Fi 关闭，正在打开 \(wifiName)")
            try? iface.setPower(true)
            return
        }

        // 第 2 次离线采样（约 20 秒）：主动扫描，若配置了热点密码则直接关联，否则唤醒 airportd 自动重连。
        if offlineTicks == 2 {
            Log.info("连续 20 秒无可用 IPv4，主动扫描热点 \(preferredSSIDs.joined(separator: ", "))")
            if let cred = Self.loadHotspotCredential(),
               let nets = try? iface.scanForNetworks(withName: cred.ssid),
               let target = nets.first {
                do {
                    try iface.associate(to: target, password: cred.password)
                    Log.info("已向热点 \(cred.ssid) 发起关联")
                    return
                } catch {
                    Log.info("直接关联 \(cred.ssid) 失败：\(error.localizedDescription)")
                }
            }
            for ssid in preferredSSIDs { _ = try? iface.scanForNetworks(withName: ssid) }
            _ = try? iface.scanForNetworks(withName: nil)
            return
        }

        // 第 4 次及之后每 4 次（约每 40 秒）：开关一次 Wi-Fi 电源，强制 airportd 用系统钥匙串重新接入首选网络或手机热点。
        if offlineTicks >= 4 && offlineTicks % 4 == 0 {
            Log.info("仍无可用网络（第 \(offlineTicks * 10) 秒），重启 \(wifiName) 以触发系统钥匙串重连已知 Wi-Fi / 手机热点")
            try? iface.setPower(false)
            Thread.sleep(forTimeInterval: 1.5)
            try? iface.setPower(true)
        }
    }

    private static func loadHotspotCredential() -> HotspotCredential? {
        let paths = [
            URL(fileURLWithPath: "/Library/Application Support/sidecar-auto/hotspot.json"),
            Config.supportDir.appendingPathComponent("hotspot.json"),
        ]
        for url in paths {
            if let data = try? Data(contentsOf: url),
               let cred = try? JSONDecoder().decode(HotspotCredential.self, from: data),
               !cred.ssid.isEmpty {
                return cred
            }
        }
        return nil
    }
}

/// 系统级守护进程（LaunchDaemon，root 运行）：
/// 1. 在登录窗口阶段即提供热点兜底看门狗与 UDP 广播发现；
/// 2. 监听控制台用户登录事件，登录瞬间立即 kickstart 用户的 local.sidecar-auto，消除手动登录时 60 秒的 launchd 挂起。
final class NetHelperDaemon {
    private let responder = DiscoveryResponder()
    private let ssids: [String]
    private let enableDiscovery: Bool
    private var watchdog: HotspotWatchdog?
    private var lastUID: uid_t = 0

    init(ssids: [String], discovery: Bool = true) {
        self.ssids = ssids
        self.enableDiscovery = discovery
    }

    func run(port: UInt16 = NetInfo.discoveryPort) -> Never {
        Log.info("sidecar-auto nethelper 启动（pid \(getpid())，主机 \(NetInfo.localHost())）")
        if enableDiscovery {
            responder.start(port: port)
        }
        if HotspotWatchdog.shouldRun(ssids: ssids) {
            let w = HotspotWatchdog(ssids: ssids)
            w.start()
            watchdog = w
        } else {
            Log.info("未配置候选热点（--ssid 或 hotspot.json），仅启用发现与登录唤醒")
        }
        watchConsoleLogin()
        RunLoop.main.run()
        exit(0)
    }

    private func watchConsoleLogin() {
        checkConsoleAndKickstart()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkConsoleAndKickstart()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkConsoleAndKickstart() {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
              !name.isEmpty, name != "loginwindow", uid >= 500 else {
            lastUID = 0
            return
        }
        guard uid != lastUID else { return }
        lastUID = uid
        Log.info("检测到用户 \(name)（uid \(uid)）登录桌面，唤醒 LaunchAgent")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            let service = "gui/\(uid)/\(Config.label)"
            if runLaunchctl(["kickstart", service]) != 0,
               let pw = getpwuid(uid), let homePtr = pw.pointee.pw_dir {
                let plist = String(cString: homePtr) + "/Library/LaunchAgents/\(Config.label).plist"
                if FileManager.default.fileExists(atPath: plist) {
                    _ = runLaunchctl(["bootstrap", "gui/\(uid)", plist])
                    _ = runLaunchctl(["kickstart", service])
                }
            }
        }
    }
}
