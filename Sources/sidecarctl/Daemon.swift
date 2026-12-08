import AppKit
import CoreGraphics
import Foundation

struct DaemonOptions {
    var auto = true
    var http = true
    var watch = true
    var discovery = false
    var noDiscovery = false
    var port: UInt16 = Config.defaultPort
    var bind: String? = "127.0.0.1"
    var pollInterval: TimeInterval = 5
    var hotspotSSIDs: [String] = []
    var autoOptions = AutoOptions(settle: 1.5)
}

/// 常驻进程，由 LaunchAgent 在图形会话中启动：
/// 1. 登录后自动检测：没有显示器就寻找 iPad 并连接；
/// 2. 监听显示器变化：外接屏全部拔掉后自动连接 iPad；Mac 唤醒后再检测一次；
/// 3. 提供 HTTP 接口，供 iPad 快捷指令或 SSH 会话调用。
final class Daemon {
    private let controller: Controller
    private let opts: DaemonOptions
    private let work = DispatchQueue(label: "sidecar-auto.work")
    private var server: HTTPServer?
    private let discovery = DiscoveryResponder()
    private var watchdog: HotspotWatchdog?
    private var timer: DispatchSourceTimer?
    private var reconfigItem: DispatchWorkItem?
    private var token = ""
    private var lastPhysical: Int?
    private var lastSidecar: Int?

    init(controller: Controller, options: DaemonOptions) {
        self.controller = controller
        self.opts = options
    }

    func run() throws -> Never {
        Log.info("sidecar-auto 守护进程启动（pid \(getpid())）")
        controller.enableVirtual = true
        if opts.http {
            token = try Config.token()
            server = try HTTPServer(port: opts.port, bind: opts.bind) { [weak self] req, respond in
                self?.handle(req, respond: respond)
            }
            server?.start()
        }
        if opts.auto {
            scheduleAuto(reason: "登录启动", settle: opts.autoOptions.settle)
        }
        if opts.watch {
            startWatching()
            let wantWatchdog = HotspotWatchdog.shouldRun(ssids: opts.hotspotSSIDs)
            let wantDiscovery = !opts.noDiscovery && (opts.discovery || wantWatchdog)
            let discoveryStarted = wantDiscovery ? discovery.start() : false
            if wantWatchdog {
                // 系统级 nethelper 已安装或已占用发现端口时，由 nethelper 负责巡检热点，避免双进程重复操作 Wi-Fi。
                let nethelperInstalled = FileManager.default.fileExists(
                    atPath: "/Library/LaunchDaemons/local.sidecar-auto.nethelper.plist"
                )
                if discoveryStarted || (!wantDiscovery && !nethelperInstalled) {
                    let w = HotspotWatchdog(ssids: opts.hotspotSSIDs)
                    w.start()
                    watchdog = w
                }
            }
        }
        RunLoop.main.run()
        exit(0)
    }

    // MARK: - 自动检测

    /// 等待显示器就绪的时间用 asyncAfter 延后，不占用 work 队列，期间 HTTP 请求可以立即处理。
    private func scheduleAuto(reason: String, settle: TimeInterval) {
        if settle > 0 { Log.info("\(String(format: "%.1f", settle)) 秒后自动检测（\(reason)）") }
        work.asyncAfter(deadline: .now() + settle) { self.runAuto(reason: reason, settle: 0) }
    }

    /// 只能在 work 队列上调用。
    private func runAuto(reason: String, settle: TimeInterval) {
        var o = opts.autoOptions
        o.settle = settle
        Log.info("自动检测（\(reason)）")
        let r = controller.auto(o)
        Log.info("自动检测结果：\(r.action) \(r.message)")
        recordSample()
    }

    private static let displayCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
        let daemon = Unmanaged<Daemon>.fromOpaque(userInfo).takeUnretainedValue()
        daemon.onDisplayReconfigured()
    }

    private func startWatching() {
        recordSampleAsync()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(Self.displayCallback, selfPtr)

        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + opts.pollInterval, repeating: opts.pollInterval)
        t.setEventHandler { [weak self] in self?.poll(settleOnRemove: 0.5) }
        t.resume()
        timer = t

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.scheduleAuto(reason: "系统唤醒", settle: 2.0)
        }
    }

    /// CoreGraphics 显示器热插拔回调（合并短时间内的连续事件，不必等 5 秒轮询）。
    private func onDisplayReconfigured() {
        work.async { [weak self] in
            guard let self else { return }
            self.reconfigItem?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.poll(settleOnRemove: 0.4) }
            self.reconfigItem = item
            self.work.asyncAfter(deadline: .now() + 0.25, execute: item)
        }
    }

    private func recordSampleAsync() { work.async { self.recordSample() } }

    private func recordSample() {
        let api = controller.bridge.connectedDevices().count
        let snap = Displays.snapshot(sidecarConnected: api, ignoreBuiltin: opts.autoOptions.ignoreBuiltin)
        lastPhysical = snap.physical
        lastSidecar = max(api, snap.sidecarDisplays)
    }

    /// 外接屏从有变无时触发自动连接；接入真实显示器后释放虚拟屏。
    /// 手动断开随航不改变外接屏数量，不会被立刻重连。
    private func poll(settleOnRemove: TimeInterval = 0.5) {
        let api = controller.bridge.connectedDevices().count
        let snap = Displays.snapshot(sidecarConnected: api, ignoreBuiltin: opts.autoOptions.ignoreBuiltin)
        let sidecar = max(api, snap.sidecarDisplays)
        let removed = (lastPhysical ?? 0) > 0 && snap.physical == 0
        lastPhysical = snap.physical
        lastSidecar = sidecar
        controller.releaseVirtualDisplayIfNotNeeded(physical: snap.physical)
        if removed {
            Log.info("外接显示器已全部断开")
            runAuto(reason: "显示器断开", settle: settleOnRemove)
        }
    }

    // MARK: - HTTP

    private func handle(_ req: HTTPRequest, respond: @escaping (HTTPResponse) -> Void) {
        if req.path == "/health" {
            respond(.json(ActionResult(ok: true, action: "health", message: "ok")))
            return
        }
        guard authorized(req) else {
            Log.info("拒绝未授权请求：\(req.remote) \(req.method) \(req.path)")
            work.asyncAfter(deadline: .now() + 1) {
                respond(.json(ActionResult(ok: false, action: "unauthorized", message: "令牌无效"), status: 401))
            }
            return
        }
        guard req.method == "GET" || req.method == "POST" else {
            respond(.json(ActionResult(ok: false, action: "failed", message: "只支持 GET/POST"), status: 405))
            return
        }
        let device = nonEmpty(req.query["device"]) ?? opts.autoOptions.deviceQuery
        let wait = Double(req.query["wait"] ?? "") ?? 30

        work.async {
            let result: ActionResult
            switch req.path {
            case "/", "/status":
                result = self.controller.status(ignoreBuiltin: self.opts.autoOptions.ignoreBuiltin)
            case "/devices":
                result = self.controller.list(wait: 0)
            case "/connect":
                result = self.controller.connect(query: device, wait: wait, retries: 2)
            case "/disconnect":
                result = self.controller.disconnect(query: nonEmpty(req.query["device"]))
            case "/toggle":
                result = self.controller.toggle(query: device, wait: wait, retries: 2)
            case "/auto":
                var o = self.opts.autoOptions
                o.settle = 0
                o.deviceQuery = device
                o.waitDevice = wait
                result = self.controller.auto(o)
            default:
                respond(.json(ActionResult(ok: false, action: "failed", message: "未知路径 \(req.path)"), status: 404))
                return
            }
            self.recordSample()
            Log.info("\(req.remote) \(req.method) \(req.path) -> \(result.action)")
            respond(.json(result))
        }
    }

    private func authorized(_ req: HTTPRequest) -> Bool {
        var supplied = req.headers["x-token"] ?? ""
        if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            supplied = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return !token.isEmpty && constantTimeEquals(supplied, token)
    }
}

func nonEmpty(_ s: String?) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
    return s
}
