# sidecar-auto

没有外接显示器时，把 iPad 作为 Mac 的随航（Sidecar）主屏幕。支持两类场景：

- **iPad 一键登录并连接随航**：Mac 停在登录窗口或已在桌面时，在 iPad「快捷指令」输入一次 Mac 密码，通过 SSH 自动完成桌面登录、创建虚拟兜底屏并将 iPad 设为主屏，全程无需令牌或手动打开 VNC。
- **Mac 自动切换**：登录后无物理显示器、中途拔掉全部外接显示器、或系统从睡眠唤醒时，自动连接附近的 iPad；接回物理显示器后自动释放虚拟屏。

随航本身只能由 Mac 端发起，且 macOS 不允许随航屏成为唯一在线显示器（否则会话会在 1 秒内以 `NSCocoaErrorDomain 3072` 断开）。无物理显示器时，守护进程会先通过 `CGVirtualDisplay` 创建软件虚拟屏，再将随航屏设为主屏并让虚拟屏镜像随航。

## 组成

| 部分 | 说明 |
| --- | --- |
| `sidecarctl` | Swift 命令行工具：随航连接控制、登录窗口自动登录、局域网发现 |
| `sidecarctl daemon` | 用户图形会话常驻进程（LaunchAgent）：显示器热插拔监听、虚拟屏持有、本机 `127.0.0.1` 转交接口 |
| `sidecarctl nethelper` | 可选系统级守护进程（LaunchDaemon）：登录窗口阶段即启用手机热点兜底、UDP 广播发现，并在手动登录瞬间唤醒 LaunchAgent |
| `scripts/install.sh` | 编译并安装 `~/.local/bin/sidecarctl`，注册 `~/Library/LaunchAgents/local.sidecar-auto.plist` |
| `scripts/install-nethelper.sh` | 用 `sudo` 安装 `/usr/local/libexec/sidecarctl` 与 `/Library/LaunchDaemons/local.sidecar-auto.nethelper.plist` |
| `scripts/uninstall.sh` | 卸载用户侧（加 `sudo` 连同系统侧卸载）；加 `--purge` 同时删除配置和日志 |

源码位于 `Sources/sidecarctl/`：

- `SidecarBridge.swift`：通过 Objective-C 运行时调用私有框架 `SidecarCore`（`SidecarDisplayManager`），并结合 `SidecarDevice.status`、`libproc` 与 `IOKit` 识别传输方式（USB / Wi-Fi 直连 / 局域网 Wi-Fi）
- `Displays.swift`：枚举在线显示器，识别随航屏（`aapl:iPad`）、系统无头占位屏（`unkn:virt`）和软件虚拟屏（`0x5343:0x4144`）
- `VirtualDisplay.swift`、`Bridging.h`：调用 `CGVirtualDisplay` 创建虚拟兜底屏并将随航屏切为主屏；查询活跃随航连接绑定的网卡及 Apple USB NCM 设备归属
- `RFBLogin.swift`、`BigUInt.swift`：通过本机 `127.0.0.1:5900` 屏幕共享协议（Apple 认证类型 30）向登录窗口输入密码登录
- `NetworkHelper.swift`：Wi-Fi / 手机热点看门狗、UDP/TCP `18766` 发现应答与客户端、控制台登录监测
- `Controller.swift`、`Daemon.swift`、`HTTPServer.swift`、`Client.swift`、`Support.swift`、`main.swift`：核心控制、常驻服务与 CLI 入口

## 已验证的环境

已在 Apple 芯片 Mac mini（`Mac16,10`，macOS 26.0）与 iPad Air（`iPad13,16`）上实测通过：

- `list`、`status`、`connect`、`disconnect`、`toggle` 正常；
- 已登录状态下拔掉外接显示器，自动创建虚拟屏、连接 iPad 并将 iPad 设为主屏；
- 无外接显示器停在登录窗口时，从 iPad 运行快捷指令执行 `sidecarctl up`，自动完成登录并将 iPad 切为主屏；
- 开启发现服务时，`sidecarctl discover` 通过 UDP `18766` 广播探测本机主机名、物理网卡 IPv4 和当前阶段正常。

已实现但待更多机型与系统版本验证的项：

- macOS 13～15 各版本下的随航显示器标识与主屏排列兼容性；
- 冷启动 FileVault 预启动 SSH 解锁；
- 断网自动切换手机热点，以及系统级 `nethelper` 在登录窗口阶段的表现；
- 系统睡眠唤醒后的自动重连时机。

## 前提条件

- Mac 与 iPad 登录同一 Apple 账户（开启双重认证），打开蓝牙、Wi-Fi 和「接力」（Handoff），或使用 USB 线连接；iPad 需解锁过。
- Mac 开启「系统设置 → 通用 → 共享」中的**远程登录**（端口 22）和**屏幕共享**（端口 5900）。
- 登录窗口自动输入密码按美式英文（ABC / US）键盘布局发送按键，且 Apple 屏幕共享认证要求账户名与密码均不超过 63 字节。
- macOS 13 以上（推荐 Apple 芯片），已安装 Xcode Command Line Tools。`SidecarCore` 与 `CGVirtualDisplay` 均为未公开系统接口（无法上架 Mac App Store），系统大版本升级后若异常，可先运行 `sidecarctl list` 与 `sidecarctl status` 排查。

## 安装

```zsh
cd sidecar-auto

# 1. 安装用户态命令与 LaunchAgent（默认仅监听 127.0.0.1:18765，不开启局域网端口与热点看门狗）
scripts/install.sh

# 多台 iPad 时可固定名称；传入 --ssid 后自动启用离线热点重连与 18766 局域网发现：
scripts/install.sh --device "My iPad" --ssid "iPhone"

# 仅开启 18766 局域网发现应答（不启用热点看门狗）：
scripts/install.sh --discovery

# 2. 可选：安装系统级守护（使登录窗口阶段也具备热点自动重连、UDP/TCP 发现和手动登录即刻唤醒）
sudo scripts/install-nethelper.sh --ssid "iPhone"
```

编译产物默认输出到项目内 `.build/sidecarctl`（可通过环境变量 `BUILD_DIR` 覆盖），也支持直接运行 `swift build` 编译。

## 命令

```zsh
sidecarctl up            # 一键：未登录桌面则先自动登录，随后连接 iPad 并设为主屏
sidecarctl login         # 仅在登录窗口执行自动登录（--auth-only 可在桌面自测认证）
sidecarctl connect       # 连接 iPad
sidecarctl disconnect    # 断开随航
sidecarctl toggle        # 已连接则断开，否则连接
sidecarctl auto          # 无物理显示器时才连接
sidecarctl status        # 查看随航连接、传输方式（USB / Wi-Fi）与显示器状态
sidecarctl list          # 列出附近可用的 iPad 及其可用链路（USB / Wi-Fi）
sidecarctl discover      # UDP 广播探测局域网内 Mac 的当前动态 IP 与阶段
sidecarctl version       # 查看当前版本号
```

完整参数见 `sidecarctl help`。

## iPad 快捷指令一键配置（无令牌）

iPad「快捷指令」按顺序放以下 2 个操作：

1. **要求输入**：类型选「文本」，提示填 `Mac 密码`（快捷指令输入框不遮挡字符；单人自用设备也可改用文本常量并关闭快捷指令共享）。
2. **通过 SSH 运行脚本**：
   - **主机**：填 **`<Mac本地主机名>.local`**（可在 Mac 上运行 `scutil --get LocalHostName` 查看，或看 `scripts/install.sh` 结束时的输出；不要写死 IP，家庭 Wi-Fi、手机热点、网线直连换 IP 后都能自动解析）
   - **端口**：`22`
   - **用户**：填你的 Mac 登录用户名
   - **认证**：选「密码」，填入第 1 步的「提供的输入」（登录窗口之后阶段也可用 SSH 密钥）
   - **输入**：展开操作选项，选第 1 步的「提供的输入」（密码经 SSH 标准输入直传，不会出现在远端 shell 进程参数中）
   - **脚本**：`~/.local/bin/sidecarctl up`

## 动态 IP 发现与特殊网络（手机热点 / 网线直连）

### 1. IP 变化时怎么找到 Mac

- **Bonjour（首选）**：iPad 快捷指令里主机填 `<Mac本地主机名>.local`。无论是家里路由器 DHCP、手机个人热点（`172.20.10.x`），还是 iPad 通过 USB-C 网卡与 Mac 网口直连（`169.254.x.x` 链路本地地址），mDNS 都会自动解析当前 IP。
- **UDP 广播与 TCP 探针（备用，专解手机热点组播隔离）**：传入 `--discovery`、`--ssid` 或安装了 `nethelper` 时，守护进程会在 `18766` 端口提供 UDP 广播应答（`SIDECAR_AUTO?`）和只读的 TCP HTTP 身份应答（`http://<IP>:18766/ping`，不含账户名与任何控制操作）。iOS 个人热点常拦截客户端之间的 `.local` 组播，但它的网段固定为 `172.20.10.2`～`172.20.10.14`；热点下快捷指令只需轮询 `172.20.10.2..8` 的 `:18766/ping`，拿到返回 `sidecar-auto` 的 IP 传给 SSH「主机」字段即可。

### 2. 连不上 Wi-Fi 时自动切手机热点

- 通过 `--ssid "<热点名称>"`（如 `--ssid "iPhone"`）或 `hotspot.json` 启用看门狗后，当检测到有线网口无连接且 Wi-Fi 连续无可用 IPv4 时：
  - 20 秒时触发 `CoreWLAN` 全信道扫描，唤醒 `airportd` 搜索候选热点；
  - 40 秒仍离线时自动重启一次 Wi-Fi 电源，促使 macOS 使用系统钥匙串凭据自动接入现场可用的已知 Wi-Fi 或手机热点。
- 若希望指定热点密码直接关联，可创建权限 `0600` 的 JSON 文件 `~/Library/Application Support/sidecar-auto/hotspot.json`（装了 `nethelper` 则放在 `/Library/Application Support/sidecar-auto/hotspot.json`）：
  ```json
  {"ssid": "iPhone", "password": "热点密码"}
  ```
- 使用手机热点时，手机需打开「设置 → 个人热点」（保持可被发现，必要时开启「最大兼容性」），且 iPad 也连入同一热点。
- **更稳的无路由器方案是网线直连**：iPad 接 USB-C 有线网卡直连 Mac 网口，双方自动分配 `169.254.x.x`，`<Mac本地主机名>.local` 直接可用，不受外部 Wi-Fi 影响。

## 开机 FileVault 解锁说明

保留 FileVault 时，冷启动分两步：

1. **FileVault 预启动阶段**：根据公开测试记录，macOS 26.0 预启动 SSH 需要有线网络连接（网线接路由器或直连），macOS 26.5 起才支持预启动 Wi-Fi。此阶段连 `<用户名>@<Mac本地主机名>.local`（或路由器固定 IP）按提示输入 Mac 密码解锁磁盘；注意预启动环境的 SSH 主机密钥可能与正式系统不同，客户端若提示主机密钥变化需确认或清理旧记录。
2. **进入登录窗口后**：运行上面的 iPad 快捷指令，一步完成桌面登录和随航主屏切换。

## 自动检测与性能机制

- **登录后即刻启动**：macOS 登录初期图形域默认处于约 60 秒的 `on-demand-only` 模式，普通 `RunAtLoad` 代理会被推迟。`sidecarctl up`（以及系统级 `nethelper`）会在登录后主动执行 `bootstrap` + `kickstart` 立即拉起守护进程。
- **实时热插拔**：通过 `CGDisplayRegisterReconfigurationCallback` 实时接收显示器插拔通知，拔掉外接屏约 2 秒内即可切到 iPad，无需等待 5 秒轮询。
- **手动断开保护**：外接屏数量未变时，手动断开随航不会被守护进程立刻重连；下次唤醒或重新无屏登录时恢复自动检测。

## 日志与排错

```zsh
tail -f ~/Library/Logs/sidecar-auto.log
tail -f ~/Library/Logs/sidecar-auto-login.log
launchctl print gui/$UID/local.sidecar-auto | head -30
```

登录失败时，最后一次尝试的登录窗口截图会保存在 `~/Library/Logs/sidecar-auto-login-4-after-*.png`；如需每一步都保留截图，可在命令前加 `SIDECARCTL_SNAPSHOTS=1`。

## 安全

- 默认 `--bind local` 仅监听 `127.0.0.1:18765`，凭 `0600` 令牌文件经 HTTP 请求头鉴权，默认不开放任何局域网端口；iPad 端全程走加密 SSH，密码通过 SSH 标准输入传入，不出现在进程参数和日志中。
- 显式传入 `--discovery`、`--ssid` 或安装 `nethelper` 时，`18766` 端口会开启只读局域网发现应答（UDP 广播与 `GET /ping`），仅返回主机名、物理网卡 IPv4 与登录阶段，不含账户名且不提供控制接口。
- `RFBLogin` 只连接本机 `127.0.0.1:5900`；守护日志、登录追踪日志及失败诊断截图均设为 `0600` 权限。
- 系统级 `nethelper` 将二进制独立安装在 `root:wheel` 只写的 `/usr/local/libexec/sidecarctl`，不以 root 执行用户目录下的文件。

## 卸载

```zsh
scripts/uninstall.sh                # 仅卸载用户侧
sudo scripts/uninstall.sh --purge   # 连同系统级 nethelper、配置与日志一并删除
```

## 许可证

基于 [MIT License](LICENSE) 开源。
