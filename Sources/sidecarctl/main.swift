import Foundation

let usage = """
sidecarctl — 没有显示器时把 iPad 作为 Mac 的随航屏幕

用法：
  sidecarctl list                 列出附近可用的 iPad
  sidecarctl status               显示随航和显示器状态
  sidecarctl connect              连接 iPad（已连接则不操作）
  sidecarctl disconnect           断开随航
  sidecarctl toggle               已连接则断开，否则连接
  sidecarctl auto                 没有显示器时自动连接 iPad，有显示器则不操作
  sidecarctl daemon               常驻：登录后自动检测 + 显示器监视 + HTTP 接口
  sidecarctl token [--rotate]     打印（或重新生成）HTTP 访问令牌
  sidecarctl login                登录窗口阶段：通过本机屏幕共享输入密码登录（密码从标准输入或终端读取）
  sidecarctl up                   一键：未登录则先 login，再连接 iPad
  sidecarctl discover             局域网 UDP 广播探测 Mac 的当前动态 IP 与登录阶段
  sidecarctl nethelper            系统级守护：登录前热点看门狗 + UDP 广播应答 + 登录即刻唤醒
  sidecarctl version              显示版本号

login / up 选项：
  --user <账户名>                默认当前账户
  --auth-only                     只验证屏幕共享认证，不输入密码（已登录时自测用）

通用选项：
  --device <名称或标识>           指定 iPad，名称做包含匹配；默认优先最近用过的 iPad
  --wait <秒>                     等待 iPad 出现的最长时间（connect 默认 30，auto 默认 60）
  --json                          以 JSON 输出
  --port <端口>                   HTTP 端口，默认 \(Config.defaultPort)
  --direct                        在 SSH 会话中也直接调用随航，不转交守护进程

auto 选项：
  --settle <秒>                   检测前先等待（daemon 默认 1.5，auto 默认 0）
  --retries <次数>                连接失败重试次数，默认 3
  --ignore-builtin                不把内建屏（MacBook）算作显示器
  --ignore-display <vendor:model> 不把该显示器算作显示器（可重复），标识见 status 输出

daemon / nethelper 选项：
  --bind <local|all|IP>           HTTP 监听地址，默认 local（仅本机 SSH 转交）；all 允许局域网访问
  --ssid <热点名称>               离线时主动扫描的手机热点（可重复；指定后才启用 Wi-Fi 看门狗）
  --discovery / --no-discovery    开启或关闭 18766 端口局域网发现应答（daemon 默认关，传 --ssid 时自动开）
  --no-auto / --no-watch / --no-http   分别关闭登录检测、显示器监视、HTTP 接口
"""

struct Args {
    var command = "help"
    var device: String?
    var wait: TimeInterval?
    var settle: TimeInterval?
    var retries: Int?
    var port: UInt16 = Config.defaultPort
    var bind: String?
    var json = false
    var direct = false
    var rotate = false
    var ignoreBuiltin = false
    var ignoreDisplays: [String] = []
    var discovery = false
    var noDiscovery = false
    var noAuto = false
    var noWatch = false
    var noHTTP = false
    var user: String?
    var authOnly = false
    var ssids: [String] = []
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("错误：\(msg)\n".utf8))
    exit(2)
}

func parseArgs() -> Args {
    var a = Args()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    var gotCommand = false
    func value(_ name: String) -> String {
        guard let v = it.next() else { fail("\(name) 需要参数") }
        return v
    }
    func number<T: LosslessStringConvertible>(_ name: String) -> T {
        guard let n = T(value(name)) else { fail("\(name) 的参数无效") }
        return n
    }
    while let arg = it.next() {
        switch arg {
        case "--device": a.device = value(arg)
        case "--wait": a.wait = number(arg) as TimeInterval
        case "--settle": a.settle = number(arg) as TimeInterval
        case "--retries": a.retries = number(arg) as Int
        case "--port": a.port = number(arg)
        case "--bind": a.bind = value(arg)
        case "--json": a.json = true
        case "--direct": a.direct = true
        case "--rotate": a.rotate = true
        case "--ignore-builtin": a.ignoreBuiltin = true
        case "--ignore-display":
            let v = value(arg)
            guard let k = Displays.parseKey(v) else { fail("--ignore-display 格式应为 vendor:model，例如 0x1e6d:0x5cbd") }
            a.ignoreDisplays.append(v)
            Displays.ignored.insert(k)
        case "--no-auto": a.noAuto = true
        case "--no-watch": a.noWatch = true
        case "--no-http": a.noHTTP = true
        case "--discovery": a.discovery = true
        case "--no-discovery": a.noDiscovery = true
        case "--user": a.user = value(arg)
        case "--auth-only": a.authOnly = true
        case "--ssid": a.ssids.append(value(arg))
        case "-v", "--version": a.command = "version"; gotCommand = true
        case "-h", "--help": a.command = "help"; gotCommand = true
        default:
            if arg.hasPrefix("-") { fail("未知选项 \(arg)") }
            if gotCommand { fail("多余的参数 \(arg)") }
            a.command = arg
            gotCommand = true
        }
    }
    return a
}

func emit(_ r: ActionResult, json: Bool) -> Never {
    if json {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(r), let s = String(data: data, encoding: .utf8) { print(s) }
    } else {
        print(r.message)
        if r.action == "status", let d = r.displays {
            for e in d.displays {
                print("  显示器 \(e.id)：\(Displays.describe(e))")
            }
        }
    }
    exit(r.ok ? 0 : 1)
}

let args = parseArgs()

switch args.command {
case "help":
    print(usage)
    exit(0)

case "version":
    print("sidecarctl \(Config.version)")
    exit(0)

case "virtual-test":
    // 诊断：创建虚拟屏，保持几秒，打印显示器列表后退出
    guard let v = VirtualDisplay() else { fail("创建虚拟屏失败") }
    print("虚拟屏 ID \(v.id)")
    sleep(seconds: args.wait ?? 3)
    for e in Displays.snapshot(sidecarConnected: 0).displays { print("  显示器 \(e.id)：\(Displays.describe(e))") }
    exit(0)

case "token":
    do { print(try Config.token(rotate: args.rotate)) } catch { fail("\(error)") }
    exit(0)

case "discover":
    do {
        let found = try DiscoveryClient.discover(timeout: args.wait ?? 2.0)
        if args.json {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? enc.encode(found), let s = String(data: data, encoding: .utf8) { print(s) }
        } else if found.isEmpty {
            print("未收到局域网应答（也可直接连接 Bonjour 主机名 \(NetInfo.localHost())）")
        } else {
            for item in found {
                let ips = item.ips.isEmpty ? "无 IPv4" : item.ips.joined(separator: ", ")
                print("\(item.host)  IP=[\(ips)]  阶段=\(item.stage)  SSH=\(item.sshPort)")
            }
        }
        exit(found.isEmpty ? 1 : 0)
    } catch { fail("\(error)") }

case "nethelper":
    NetHelperDaemon(ssids: args.ssids, discovery: !args.noDiscovery).run()

case "list", "devices", "status", "connect", "disconnect", "toggle", "auto":
    // SSH 会话没有图形访问权限，转交给图形会话里的守护进程。
    // 图形会话里也优先交给守护进程：无显示器时需要守护进程持有虚拟屏。守护进程不在时才直接调用。
    // 设置 SIDECARCTL_REMOTE=1 可强制走转交路径（调试用）。
    let forceRemote = ProcessInfo.processInfo.environment["SIDECARCTL_REMOTE"] == "1"
    let gui = Session.hasGraphicAccess()
    if forceRemote || (!args.direct && (!gui || Config.existingToken() != nil)) {
        var q: [String: String] = [:]
        if let d = args.device { q["device"] = d }
        if let w = args.wait { q["wait"] = String(Int(w)) }
        let path = ["list": "/devices", "devices": "/devices"][args.command] ?? "/\(args.command)"
        do {
            emit(try Client.call(path: path, query: q, port: args.port), json: args.json)
        } catch {
            if forceRemote || !gui { fail("\(error)") }
            // 图形会话里守护进程不可用，退回直接调用
        }
    }

    let controller: Controller
    do {
        controller = Controller(bridge: try SidecarBridge(), log: Log.info)
    } catch { fail("\(error)") }

    switch args.command {
    case "list", "devices":
        emit(controller.list(wait: args.wait ?? 5), json: args.json)
    case "status":
        emit(controller.status(ignoreBuiltin: args.ignoreBuiltin), json: args.json)
    case "connect":
        emit(controller.connect(query: args.device, wait: args.wait ?? 30, retries: args.retries ?? 2), json: args.json)
    case "disconnect":
        emit(controller.disconnect(query: args.device), json: args.json)
    case "toggle":
        emit(controller.toggle(query: args.device, wait: args.wait ?? 30, retries: args.retries ?? 2), json: args.json)
    default:
        let opt = AutoOptions(deviceQuery: args.device, settle: args.settle ?? 0,
                              waitDevice: args.wait ?? 60, retries: args.retries ?? 3,
                              ignoreBuiltin: args.ignoreBuiltin)
        emit(controller.auto(opt), json: args.json)
    }

case "daemon":
    var o = DaemonOptions()
    o.auto = !args.noAuto
    o.watch = !args.noWatch
    o.http = !args.noHTTP
    o.discovery = args.discovery
    o.noDiscovery = args.noDiscovery
    o.port = args.port
    switch args.bind ?? "local" {
    case "all": o.bind = nil
    case "local": o.bind = "127.0.0.1"
    default: o.bind = args.bind
    }
    if !args.ssids.isEmpty { o.hotspotSSIDs = args.ssids }
    o.autoOptions = AutoOptions(deviceQuery: args.device, settle: args.settle ?? 1.5,
                                waitDevice: args.wait ?? 90, retries: args.retries ?? 3,
                                ignoreBuiltin: args.ignoreBuiltin)
    do {
        let controller = Controller(bridge: try SidecarBridge(), log: Log.info)
        try Daemon(controller: controller, options: o).run()
    } catch { fail("\(error)") }

case "login", "up":
    let user = args.user ?? NSUserName()
    do {
        if Console.user() != user {
            let r = try performLogin(user: user, authOnly: args.authOnly)
            if args.command == "login" || args.authOnly { emit(r, json: args.json) }
            Log.info(r.message)
        } else if args.command == "login" && !args.authOnly {
            emit(ActionResult(ok: true, action: "already_logged_in", message: "\(user) 已经登录"), json: args.json)
        } else if args.authOnly {
            emit(try performLogin(user: user, authOnly: true), json: args.json)
        }
        // up：登录后连接 iPad。先试守护进程（无显示器时由它持有虚拟屏）。
        var q: [String: String] = [:]
        if let d = args.device { q["device"] = d }
        if Session.hasGraphicAccess() && ProcessInfo.processInfo.environment["SIDECARCTL_REMOTE"] != "1",
           (try? Client.call(path: "/status", query: [:], port: args.port, timeout: 3)) == nil {
            let controller = Controller(bridge: try SidecarBridge(), log: Log.info)
            emit(controller.connect(query: args.device, wait: args.wait ?? 30, retries: 2), json: args.json)
        }
        // 登录刚完成时 launchd 图形域处于 on-demand-only 模式，RunAtLoad 的 LaunchAgent 默认会推迟约 60 秒，
        // 且 otherbsd 注册 plist 也要约 2 秒；在等待循环中持续按需 bootstrap + kickstart 立即唤醒守护进程。
        emit(try waitForDaemonThenCall(path: "/connect", query: q, port: args.port, wait: 90), json: args.json)
    } catch { fail("\(error)") }

default:
    fail("未知命令 \(args.command)，运行 sidecarctl help 查看用法")
}

/// 登录窗口阶段登录。authOnly 时只做屏幕共享认证。
func performLogin(user: String, authOnly: Bool) throws -> ActionResult {
    if !authOnly, let other = Console.user(), other != user {
        throw SidecarError.failed("当前登录的是 \(other)，不是 \(user)")
    }
    var password = try Password.read(prompt: "\(user) 的 Mac 密码：")
    defer { password = "" }
    let trace = LoginTrace()
    let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    for f in (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []
    where f.hasPrefix("sidecar-auto-login-") && f.hasSuffix(".png") && !f.contains("auth-test") {
        try? FileManager.default.removeItem(at: logs.appendingPathComponent(f))
    }
    trace.write("开始 login（账户 \(user)，authOnly=\(authOnly)，当前控制台用户 \(Console.user() ?? "登录窗口")）")
    let rfb = try RFBLogin()
    rfb.trace = trace.write
    rfb.snapshotDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    rfb.isLoggedIn = { Console.user() == user }
    rfb.savePNG = ProcessInfo.processInfo.environment["SIDECARCTL_SNAPSHOTS"] == "1"
    do {
        try rfb.login(user: user, password: password, typePassword: !authOnly)
    } catch {
        trace.write("失败：\(error)")
        throw error
    }
    if authOnly {
        return ActionResult(ok: true, action: "auth_ok", message: "屏幕共享认证成功")
    }
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
        if Console.user() == user {
            trace.write("已登录")
            return ActionResult(ok: true, action: "logged_in", message: "\(user) 已登录")
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    trace.write("15 秒内未登录")
    throw SidecarError.failed("密码已输入 3 次仍未登录。请检查密码，或查看 ~/Library/Logs/sidecar-auto-login-*.png 截图")
}

/// login 的步骤记录：同时写标准错误和 ~/Library/Logs/sidecar-auto-login.log（不记录密码）。
final class LoginTrace {
    private let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/sidecar-auto-login.log")

    func write(_ msg: String) {
        Log.info(msg)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = Data("[\(f.string(from: Date()))] \(msg)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

/// 运行 launchctl 子命令并返回退出码。
@discardableResult
func runLaunchctl(_ arguments: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = arguments
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

/// 确保图形域中的守护进程已注册并立即启动（绕过登录后 launchd 约 60 秒的 on-demand-only 延迟）。
func ensureDaemonRunning() {
    let uid = getuid()
    let service = "gui/\(uid)/\(Config.label)"
    let rc = runLaunchctl(["kickstart", service])
    if rc == 0 { return }
    let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(Config.label).plist").path
    if FileManager.default.fileExists(atPath: plist) {
        _ = runLaunchctl(["bootstrap", "gui/\(uid)", plist])
        _ = runLaunchctl(["kickstart", service])
    }
}

/// 轮询守护进程就绪后发起调用；未就绪期间按需唤醒守护进程。
func waitForDaemonThenCall(path: String, query: [String: String], port: UInt16, wait: TimeInterval) throws -> ActionResult {
    let deadline = Date().addingTimeInterval(wait)
    var lastKick = Date.distantPast
    var lastError: Error?
    while Date() < deadline {
        do {
            _ = try Client.call(path: "/health", query: [:], port: port, timeout: 1.5)
            return try Client.call(path: path, query: query, port: port)
        } catch {
            lastError = error
            if Date().timeIntervalSince(lastKick) >= 0.5 {
                ensureDaemonRunning()
                lastKick = Date()
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
    throw lastError ?? SidecarError.timeout("等待守护进程")
}
