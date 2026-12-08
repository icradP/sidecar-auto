#!/bin/zsh
# 安装 sidecarctl 并注册登录自启的 LaunchAgent。
# 用法：scripts/install.sh [--device <iPad 名称>] [--port 18765] [--bind local|all|<IP>]
#                          [--ssid <热点名称>]... [--discovery|--no-discovery] [--ignore-display <vendor:model>]...
set -euo pipefail

ROOT="${0:A:h:h}"
LABEL=local.sidecar-auto
DEVICE=""
PORT=18765
BIND=local
IGNORE=()
SSIDS=()
EXTRA=()

while (( $# )); do
  case "$1" in
    --device) DEVICE="$2"; shift 2 ;;
    --port)   PORT="$2"; shift 2 ;;
    --bind)   BIND="$2"; shift 2 ;;
    --ssid)   SSIDS+=(--ssid "$2"); shift 2 ;;
    --discovery|--no-discovery) EXTRA+=("$1"); shift ;;
    --ignore-display) IGNORE+=(--ignore-display "$2"); shift 2 ;;
    -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

BIN_DIR="$HOME/.local/bin"
BIN="$BIN_DIR/sidecarctl"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/sidecar-auto.log"

echo "==> 编译"
BUILT="$("$ROOT/scripts/build.sh" | tail -n 1)"

echo "==> 安装到 $BIN"
mkdir -p "$BIN_DIR" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
install -m 755 "$BUILT" "$BIN"
touch "$LOG"
chmod 600 "$LOG"

TOKEN="$("$BIN" token)"

xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"
  print -r -- "$s"
}

ARGS=("$BIN" daemon --port "$PORT" --bind "$BIND")
[[ -n "$DEVICE" ]] && ARGS+=(--device "$DEVICE")
ARGS+=("${SSIDS[@]}")
ARGS+=("${EXTRA[@]}")
ARGS+=("${IGNORE[@]}")
ARGS_XML=""
for a in "${ARGS[@]}"; do ARGS_XML+="    <string>$(xml_escape "$a")</string>"$'\n'; done

echo "==> 写入 $PLIST"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
$ARGS_XML  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG")</string>
</dict>
</plist>
EOF
plutil -lint "$PLIST" >/dev/null

echo "==> 加载 LaunchAgent"
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
for _ in {1..20}; do
  launchctl print "gui/$UID/$LABEL" >/dev/null 2>&1 || break
  sleep 0.5
done
launchctl bootstrap "gui/$UID" "$PLIST"
launchctl enable "gui/$UID/$LABEL"

HOST="$(scutil --get LocalHostName 2>/dev/null || hostname -s).local"
cat <<EOF

安装完成。
  程序：$BIN
  日志：$LOG

iPad 快捷指令（SSH 一键登录并连接随航，无需令牌）：
  1. 要求输入（文本）：提示填「Mac 密码」
  2. 通过 SSH 运行脚本：
     主机    $HOST
     用户    $USER
     输入    选第 1 步的「提供的输入」
     脚本    $BIN up

可选：若需在登录窗口阶段就启用手机热点自动兜底、UDP 广播应答和手动登录即刻唤醒，执行一次：
  sudo "$ROOT/scripts/install-nethelper.sh" --ssid "<手机热点名称>"
EOF

if [[ "$BIND" != "local" ]]; then
  cat <<EOF

局域网 HTTP 已开启：
  URL     http://$HOST:$PORT/connect
  头部    Authorization: Bearer $TOKEN
EOF
fi

if [[ "$BIND" != "local" ]] && /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -qi enabled; then
  cat <<EOF

注意：macOS 防火墙已开启。为避免无显示器时弹出“允许传入连接”对话框，请预先放行：
  sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "$BIN"
  sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp "$BIN"
EOF
fi
