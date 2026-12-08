import CoreWLAN
import Foundation
import IOKit

/// 通过 Objective-C 运行时调用私有框架 SidecarCore。
/// 用到的接口：SidecarDisplayManager.sharedManager / devices / connectedDevices /
/// recentDevices / connectToDevice:completion: / disconnectFromDevice:completion:
struct DeviceInfo: Codable, Equatable {
    let name: String
    let identifier: String
    let model: String
    let connected: Bool
    /// 已连接时的实际传输方式："usb" / "wifi" / "ethernet"
    var transport: String? = nil
    /// 已连接时的具体网络接口名称，如 "en12"、"awdl0"、"en1"
    var transportInterface: String? = nil
    /// Rapport statusFlags 报告该设备当前可用的传输链路，如 ["usb", "wifi", "awdl"]
    var availableTransports: [String]? = nil

    /// 供命令行输出的传输方式摘要（例如 "USB, en12" 或 "Wi-Fi 直连, awdl0"）。
    var transportSummary: String? {
        guard let transport else { return nil }
        let label: String
        switch transport {
        case "usb":
            label = "USB"
        case "wifi":
            if let iface = transportInterface, iface.hasPrefix("awdl") || iface.hasPrefix("llw") {
                label = "Wi-Fi 直连"
            } else {
                label = "Wi-Fi"
            }
        case "ethernet":
            label = "有线网络"
        default:
            label = transport
        }
        if let iface = transportInterface, !iface.isEmpty {
            return "\(label), \(iface)"
        }
        return label
    }

    /// 供 list 命令展示的可用链路摘要（合并 wifi/awdl/wifi-p2p 为 "Wi-Fi"）。
    var availableSummary: String? {
        guard let list = availableTransports, !list.isEmpty else { return nil }
        var items: [String] = []
        if list.contains("usb") { items.append("USB") }
        if list.contains("wifi") || list.contains("awdl") || list.contains("wifi-p2p") { items.append("Wi-Fi") }
        return items.isEmpty ? nil : items.joined(separator: "/")
    }
}

enum SidecarTransport {
    // Rapport RPCompanionLinkDevice.statusFlags 位掩码（由 SidecarRelay 写入 SidecarDevice.status）
    private static let flagInfraWiFi: UInt64 = 1 << 2    // 0x4: iWiFi
    private static let flagAWDL: UInt64      = 1 << 3    // 0x8: AWDL
    private static let flagWiFiP2P: UInt64   = 1 << 9    // 0x200: WiFiP2P
    private static let flagUSB: UInt64       = 1 << 24   // 0x1000000: USB

    static func availableLinks(statusFlags: UInt64) -> [String] {
        var links: [String] = []
        if (statusFlags & flagUSB) != 0 { links.append("usb") }
        if (statusFlags & flagInfraWiFi) != 0 { links.append("wifi") }
        if (statusFlags & flagAWDL) != 0 { links.append("awdl") }
        if (statusFlags & flagWiFiP2P) != 0 { links.append("wifi-p2p") }
        return links
    }

    /// 检测当前活跃随航会话的实际传输方式与网卡名；套接字尚未就绪时退回按 statusFlags 优先级推断。
    static func active(statusFlags: UInt64) -> (transport: String, interface: String?)? {
        var buf = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        var isUSB: ObjCBool = false
        let found = buf.withUnsafeMutableBufferPointer { ptr in
            SidecarGetActiveInterface(ptr.baseAddress!, ptr.count, &isUSB)
        }
        if found {
            let iface = String(cString: buf)
            if isUSB.boolValue {
                return ("usb", iface)
            }
            if iface.hasPrefix("awdl") || iface.hasPrefix("llw") {
                return ("wifi", iface)
            }
            let wifiName = CWWiFiClient.shared().interface()?.interfaceName
            if iface == wifiName {
                return ("wifi", iface)
            }
            return ("ethernet", iface)
        }
        // 套接字瞬时未命中时，按 macOS 随航默认优先级（USB > Wi-Fi）从设备在线链路推断
        if (statusFlags & flagUSB) != 0 { return ("usb", nil) }
        if (statusFlags & (flagInfraWiFi | flagAWDL | flagWiFiP2P)) != 0 { return ("wifi", nil) }
        return nil
    }
}

enum SidecarError: Error, CustomStringConvertible {
    case frameworkUnavailable(String)
    case unsupported
    case noDevice(String?)
    case timeout(String)
    case failed(String)

    var description: String {
        switch self {
        case .frameworkUnavailable(let why): return "SidecarCore 不可用：\(why)"
        case .unsupported: return "这台 Mac 不支持随航（Sidecar）"
        case .noDevice(let query):
            if let query { return "没有找到匹配 \"\(query)\" 的 iPad（确认 iPad 已解锁、同一 Apple 账户、蓝牙和 Wi-Fi 已打开，或用 USB 连接）" }
            return "附近没有可用的 iPad（确认 iPad 已解锁、同一 Apple 账户、蓝牙和 Wi-Fi 已打开，或用 USB 连接）"
        case .timeout(let op): return "\(op) 超时"
        case .failed(let why): return why
        }
    }
}

final class SidecarBridge {
    static let frameworkPath = "/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore"

    private let manager: NSObject

    init() throws {
        guard dlopen(Self.frameworkPath, RTLD_NOW) != nil else {
            let why = dlerror().map { String(cString: $0) } ?? "dlopen 失败"
            throw SidecarError.frameworkUnavailable(why)
        }
        guard let cls = NSClassFromString("SidecarDisplayManager") as? NSObject.Type else {
            throw SidecarError.frameworkUnavailable("找不到 SidecarDisplayManager")
        }
        if let supported = (cls as AnyObject).value(forKey: "isSupported") as? Bool, !supported {
            throw SidecarError.unsupported
        }
        let sel = NSSelectorFromString("sharedManager")
        guard cls.responds(to: sel),
              let obj = cls.perform(sel)?.takeUnretainedValue() as? NSObject else {
            throw SidecarError.frameworkUnavailable("sharedManager 不可用")
        }
        manager = obj
    }

    // MARK: - 设备查询

    func devices() -> [NSObject] {
        objects(forKey: "devices").filter { !Self.isReality($0) }
    }

    func connectedDevices() -> [NSObject] {
        objects(forKey: "connectedDevices")
    }

    /// 最近用过的设备标识，用于在没有指定设备时优先选择。
    func recentIdentifiers() -> [String] {
        let sel = NSSelectorFromString("recentDevices")
        guard manager.responds(to: sel) else { return [] }
        guard let list = manager.value(forKey: "recentDevices") as? [Any] else { return [] }
        return list.compactMap { item in
            if let obj = item as? NSObject, obj.responds(to: NSSelectorFromString("identifier")) {
                return Self.identifier(of: obj)
            }
            if let s = item as? String { return s }
            if let u = item as? UUID { return u.uuidString }
            return nil
        }
    }

    func info(_ device: NSObject) -> DeviceInfo {
        let id = Self.identifier(of: device)
        let connected = connectedDevices().contains { Self.identifier(of: $0) == id }
        let flags = Self.statusFlags(of: device)
        let avail = SidecarTransport.availableLinks(statusFlags: flags)
        let active = connected ? SidecarTransport.active(statusFlags: flags) : nil
        return DeviceInfo(
            name: (device.value(forKey: "name") as? String) ?? "?",
            identifier: id,
            model: (device.value(forKey: "model") as? String) ?? "?",
            connected: connected,
            transport: active?.transport,
            transportInterface: active?.interface,
            availableTransports: avail.isEmpty ? nil : avail
        )
    }

    /// 轮询等待设备出现。刚启动时 SidecarRelay 的 XPC 列表通常在百毫秒内返回，前 2 秒高频轮询。
    func waitForDevices(timeout: TimeInterval, query: String?, log: (String) -> Void) -> NSObject? {
        let deadline = Date().addingTimeInterval(timeout)
        var attempt = 0
        var announced = false
        while true {
            if let dev = pick(query: query) { return dev }
            if Date() >= deadline { return nil }
            attempt += 1
            if !announced && attempt >= 5 {
                log("等待 iPad 出现（最多 \(Int(timeout)) 秒）…")
                announced = true
            }
            sleep(seconds: attempt <= 20 ? 0.1 : 0.5)
        }
    }

    /// 选择目标设备：指定了 query 时按名称包含或标识精确匹配；否则优先最近用过的设备。
    func pick(query: String?) -> NSObject? {
        let devs = devices()
        if devs.isEmpty { return nil }
        if let q = query?.trimmingCharacters(in: .whitespaces), !q.isEmpty {
            return devs.first { dev in
                let name = (dev.value(forKey: "name") as? String) ?? ""
                return Self.identifier(of: dev).caseInsensitiveCompare(q) == .orderedSame
                    || name.localizedCaseInsensitiveContains(q)
            }
        }
        for rid in recentIdentifiers() {
            if let dev = devs.first(where: { Self.identifier(of: $0) == rid }) { return dev }
        }
        return devs.first
    }

    func isConnected(_ device: NSObject) -> Bool {
        let id = Self.identifier(of: device)
        return connectedDevices().contains { Self.identifier(of: $0) == id }
    }

    // MARK: - 连接与断开

    func connect(_ device: NSObject, timeout: TimeInterval = 30) throws {
        try invoke("connectToDevice:completion:", device: device, timeout: timeout)
    }

    func disconnect(_ device: NSObject, timeout: TimeInterval = 15) throws {
        try invoke("disconnectFromDevice:completion:", device: device, timeout: timeout)
    }

    private typealias Completion = @convention(block) (NSError?) -> Void
    private typealias Call = @convention(c) (AnyObject, Selector, AnyObject, Completion) -> Void

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _error: NSError?
        var error: NSError? { lock.lock(); defer { lock.unlock() }; return _error }
        func set(_ e: NSError?) { lock.lock(); _error = e; lock.unlock() }
    }

    private func invoke(_ selectorName: String, device: NSObject, timeout: TimeInterval) throws {
        let sel = NSSelectorFromString(selectorName)
        guard manager.responds(to: sel) else {
            throw SidecarError.failed("当前系统的 SidecarCore 没有 \(selectorName)")
        }
        let fn = unsafeBitCast(manager.method(for: sel), to: Call.self)
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let completion: Completion = { err in
            box.set(err)
            sem.signal()
        }
        fn(manager, sel, device, completion)

        if Thread.isMainThread {
            // 主线程上需要转动 RunLoop，防止回调被投递到主队列时死锁。
            let deadline = Date().addingTimeInterval(timeout)
            while sem.wait(timeout: .now()) == .timedOut {
                if Date() >= deadline { throw SidecarError.timeout(selectorName) }
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
            }
        } else if sem.wait(timeout: .now() + timeout) == .timedOut {
            throw SidecarError.timeout(selectorName)
        }
        if let err = box.error {
            throw SidecarError.failed("\(err.localizedDescription)（\(err.domain) \(err.code)）")
        }
    }

    // MARK: - 工具

    private func objects(forKey key: String) -> [NSObject] {
        guard manager.responds(to: NSSelectorFromString(key)) else { return [] }
        return (manager.value(forKey: key) as? [NSObject]) ?? []
    }

    static func identifier(of device: NSObject) -> String {
        let raw = device.value(forKey: "identifier")
        if let u = raw as? UUID { return u.uuidString }
        if let s = raw as? String { return s }
        return raw.map { String(describing: $0) } ?? ""
    }

    static func statusFlags(of device: NSObject) -> UInt64 {
        guard device.responds(to: NSSelectorFromString("status")) else { return 0 }
        if let n = device.value(forKey: "status") as? NSNumber { return n.uint64Value }
        if let u = device.value(forKey: "status") as? UInt64 { return u }
        return 0
    }

    private static func isReality(_ device: NSObject) -> Bool {
        let sel = NSSelectorFromString("isRealityDevice")
        guard device.responds(to: sel) else { return false }
        return (device.value(forKey: "isRealityDevice") as? Bool) ?? false
    }
}

/// 在主线程上睡眠时继续转动 RunLoop，其他线程直接睡眠。
func sleep(seconds: TimeInterval) {
    if Thread.isMainThread {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    } else {
        Thread.sleep(forTimeInterval: seconds)
    }
}
