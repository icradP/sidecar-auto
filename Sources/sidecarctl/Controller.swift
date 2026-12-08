import CoreGraphics
import Foundation

/// CLI 和 HTTP 共用的返回结构。
struct ActionResult: Codable {
    var ok: Bool
    /// connected / already_connected / display_present / disconnected / not_connected /
    /// status / devices / failed
    var action: String
    var message: String
    var device: DeviceInfo?
    var devices: [DeviceInfo]?
    var displays: DisplaySnapshot?
}

struct AutoOptions {
    var deviceQuery: String?
    /// 开始检测前等待的秒数，给外接显示器上电、唤醒留时间。
    var settle: TimeInterval = 0
    /// 等待 iPad 出现在随航设备列表中的最长秒数。
    var waitDevice: TimeInterval = 60
    var retries: Int = 3
    var ignoreBuiltin: Bool = false
}

final class Controller {
    let bridge: SidecarBridge
    let log: (String) -> Void
    /// 仅在常驻的守护进程里启用：虚拟屏随进程退出而消失，短命的命令行进程用不上。
    var enableVirtual = false
    /// true：虚拟屏镜像随航；false：扩展排列，随航为主屏
    var mirrorVirtual = true
    private(set) var virtualDisplay: VirtualDisplay?

    init(bridge: SidecarBridge, log: @escaping (String) -> Void) {
        self.bridge = bridge
        self.log = log
    }

    func status(ignoreBuiltin: Bool = false) -> ActionResult {
        if bridge.connectedDevices().isEmpty && bridge.devices().isEmpty {
            waitUntil(seconds: 0.4) { !self.bridge.connectedDevices().isEmpty || !self.bridge.devices().isEmpty }
        }
        let connected = bridge.connectedDevices().map(bridge.info)
        let devices = bridge.devices().map(bridge.info)
        let snap = Displays.snapshot(sidecarConnected: connected.count, ignoreBuiltin: ignoreBuiltin)
        let msg: String
        var activeDevice = connected.first
        if let first = activeDevice {
            let via = first.transportSummary.map { "（\($0)）" } ?? ""
            msg = "随航已连接：\(first.name)\(via)；其他显示器 \(snap.physical) 个"
        } else if snap.sidecarDisplays > 0 {
            let fallback = SidecarTransport.active(statusFlags: 0)
            let temp = DeviceInfo(name: "iPad", identifier: "", model: "iPad", connected: true,
                                  transport: fallback?.transport, transportInterface: fallback?.interface)
            activeDevice = temp
            let via = temp.transportSummary.map { "（\($0)）" } ?? ""
            msg = "随航已连接\(via)；其他显示器 \(snap.physical) 个"
        } else {
            msg = "随航未连接；其他显示器 \(snap.physical) 个；可用 iPad \(devices.count) 台"
        }
        return ActionResult(ok: true, action: "status", message: msg,
                            device: activeDevice, devices: devices, displays: snap)
    }

    func list(wait: TimeInterval) -> ActionResult {
        if bridge.devices().isEmpty && wait > 0 {
            _ = bridge.waitForDevices(timeout: wait, query: nil, log: log)
        }
        let devices = bridge.devices().map(bridge.info)
        let msg = devices.isEmpty
            ? SidecarError.noDevice(nil).description
            : devices.map { d in
                var tag = ""
                if d.connected {
                    tag = d.transportSummary.map { "  [已连接: \($0)]" } ?? "  [已连接]"
                } else if let avail = d.availableSummary {
                    tag = "  [可用: \(avail)]"
                }
                return "\(d.name)  \(d.model)  \(d.identifier)\(tag)"
            }.joined(separator: "\n")
        return ActionResult(ok: !devices.isEmpty, action: "devices", message: msg, devices: devices)
    }

    func connect(query: String?, wait: TimeInterval, retries: Int) -> ActionResult {
        if let already = connectedMatching(query) {
            let via = already.transportSummary.map { "（\($0)）" } ?? ""
            return ActionResult(ok: true, action: "already_connected",
                                message: "已经连接到 \(already.name)\(via)", device: already)
        }
        guard let device = bridge.waitForDevices(timeout: wait, query: query, log: log) else {
            return ActionResult(ok: false, action: "failed", message: SidecarError.noDevice(query).description)
        }
        let info = bridge.info(device)
        prepareVirtualDisplayIfHeadless()
        var lastError = ""
        for attempt in 1...max(1, retries) {
            log("连接 \(info.name)（第 \(attempt) 次）…")
            do {
                try bridge.connect(device)
                waitUntil(seconds: 5) { self.bridge.isConnected(device) }
                // 连上后立即将随航设为主屏，不让 iPad 先停留在空白扩展屏。
                arrangeWithVirtualDisplay()
                // 随航成为唯一显示器时会在 1 秒内被系统关闭；有虚拟屏兜底时只需短暂确认未掉线。
                sleep(seconds: virtualDisplay != nil ? 0.4 : 1.2)
                guard bridge.isConnected(device) else {
                    throw SidecarError.failed("连接后又被系统断开")
                }
                let connectedInfo = bridge.info(device)
                let via = connectedInfo.transportSummary.map { "（\($0)）" } ?? ""
                log("已连接 \(connectedInfo.name)\(via)")
                return ActionResult(ok: true, action: "connected", message: "已连接 \(connectedInfo.name)\(via)",
                                    device: connectedInfo)
            } catch {
                lastError = String(describing: error)
                log("连接失败：\(lastError)")
                if attempt < retries { sleep(seconds: 5) }
            }
        }
        return ActionResult(ok: false, action: "failed", message: "连接 \(info.name) 失败：\(lastError)",
                            device: info)
    }

    func disconnect(query: String?) -> ActionResult {
        let targets = bridge.connectedDevices().filter { dev in
            guard let q = query, !q.isEmpty else { return true }
            let i = bridge.info(dev)
            return i.identifier.caseInsensitiveCompare(q) == .orderedSame || i.name.localizedCaseInsensitiveContains(q)
        }
        if targets.isEmpty {
            return ActionResult(ok: true, action: "not_connected", message: "随航当前没有连接")
        }
        var errors: [String] = []
        var last: DeviceInfo?
        for dev in targets {
            let i = bridge.info(dev)
            last = i
            do {
                try bridge.disconnect(dev)
                log("已断开 \(i.name)")
            } catch {
                errors.append("\(i.name)：\(error)")
            }
        }
        if errors.isEmpty {
            return ActionResult(ok: true, action: "disconnected", message: "已断开 \(last?.name ?? "iPad")", device: last)
        }
        return ActionResult(ok: false, action: "failed", message: "断开失败：" + errors.joined(separator: "；"), device: last)
    }

    func toggle(query: String?, wait: TimeInterval, retries: Int) -> ActionResult {
        if connectedMatching(query) != nil { return disconnect(query: query) }
        return connect(query: query, wait: wait, retries: retries)
    }

    /// 自动模式：已经有其他显示器或随航已连接时什么都不做，否则寻找 iPad 并连接。
    func auto(_ opt: AutoOptions) -> ActionResult {
        if opt.settle > 0 {
            let pre = Displays.snapshot(sidecarConnected: bridge.connectedDevices().count, ignoreBuiltin: opt.ignoreBuiltin)
            if pre.physical == 0 && bridge.connectedDevices().isEmpty {
                log("暂未检测到显示器，等待 \(String(format: "%.1f", opt.settle)) 秒确认…")
                sleep(seconds: opt.settle)
            }
        }
        let connected = bridge.connectedDevices()
        let snap = Displays.snapshot(sidecarConnected: connected.count, ignoreBuiltin: opt.ignoreBuiltin)
        if let first = connected.first {
            let i = bridge.info(first)
            let via = i.transportSummary.map { "（\($0)）" } ?? ""
            return ActionResult(ok: true, action: "already_connected", message: "随航已连接 \(i.name)\(via)，无需操作",
                                device: i, displays: snap)
        }
        if snap.physical > 0 {
            let list = snap.displays.filter { !$0.sidecar && !$0.ignored }.map(Displays.describe)
            return ActionResult(ok: true, action: "display_present",
                                message: "检测到 \(snap.physical) 个显示器，不启用随航（\(list.joined(separator: "；"))）",
                                displays: snap)
        }
        log("没有检测到显示器，开始寻找 iPad")
        var result = connect(query: opt.deviceQuery, wait: opt.waitDevice, retries: opt.retries)
        result.displays = Displays.snapshot(sidecarConnected: bridge.connectedDevices().count,
                                            ignoreBuiltin: opt.ignoreBuiltin)
        return result
    }

    private func connectedMatching(_ query: String?) -> DeviceInfo? {
        let infos = bridge.connectedDevices().map(bridge.info)
        guard let q = query, !q.isEmpty else { return infos.first }
        return infos.first { $0.identifier.caseInsensitiveCompare(q) == .orderedSame || $0.name.localizedCaseInsensitiveContains(q) }
    }

    private func waitUntil(seconds: TimeInterval, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !cond() && Date() < deadline { sleep(seconds: 0.05) }
    }

    // MARK: - 虚拟屏

    /// 没有其他显示器时创建虚拟屏，避免随航成为唯一显示器。
    private func prepareVirtualDisplayIfHeadless() {
        guard enableVirtual, virtualDisplay == nil else { return }
        let snap = Displays.snapshot(sidecarConnected: bridge.connectedDevices().count)
        guard snap.physical == 0 else { return }
        if let v = VirtualDisplay() {
            virtualDisplay = v
            log("没有其他显示器，已创建虚拟屏（ID \(v.id)）")
            waitUntil(seconds: 2) { Displays.onlineIDs().contains(v.id) }
            sleep(seconds: 0.05)
        } else {
            log("创建虚拟屏失败，随航可能会被系统断开")
        }
    }

    /// 随航连上后把它设为主屏。
    private func arrangeWithVirtualDisplay() {
        guard let v = virtualDisplay else { return }
        var sidecarID: CGDirectDisplayID?
        waitUntil(seconds: 5) {
            let ids = Displays.onlineIDs()
            sidecarID = ids.first {
                CGDisplayVendorNumber($0) == Displays.sidecarVendor && CGDisplayModelNumber($0) == Displays.sidecarModel
            } ?? (self.bridge.connectedDevices().isEmpty ? nil : ids.first { id in
                let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
                return id != v.id
                    && CGDisplayIsBuiltin(id) == 0
                    && !(vendor == Displays.placeholderVendor && model == Displays.placeholderModel)
                    && !Displays.ignored.contains(Displays.key(vendor, model))
            })
            return sidecarID != nil
        }
        guard let sid = sidecarID else { log("没找到随航屏，跳过排列"); return }
        let ok = v.makeMain(sidecar: sid, mirror: mirrorVirtual)
        let layout = mirrorVirtual ? "虚拟屏镜像" : "扩展排列"
        log("随航屏设为主屏（\(layout)）：\(ok ? "成功" : "失败")，主屏 ID \(CGMainDisplayID())")
    }

    /// 接入真实显示器后释放虚拟屏。
    func releaseVirtualDisplayIfNotNeeded(physical: Int) {
        guard virtualDisplay != nil, physical > 0 else { return }
        virtualDisplay = nil
        log("检测到其他显示器，已移除虚拟屏")
    }
}
