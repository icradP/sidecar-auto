#!/bin/zsh
# 安装系统级守护进程 local.sidecar-auto.nethelper（登录前提供手机热点兜底、UDP 18766 广播发现、控制台登录即刻唤醒）。
# 用法：sudo scripts/install-nethelper.sh [--ssid <热点名称>]... [--no-discovery]
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo $0 $*" >&2
  exit 2
fi

ROOT="${0:A:h:h}"
LABEL=local.sidecar-auto.nethelper
BIN_DIR=/usr/local/libexec
BIN="$BIN_DIR/sidecarctl"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
LOG=/var/log/sidecar-auto-nethelper.log
SSIDS=()
EXTRA=()

while (( $# )); do
  case "$1" in
    --ssid) SSIDS+=(--ssid "$2"); shift 2 ;;
    --no-discovery) EXTRA+=("$1"); shift ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

RUN_USER="${SUDO_USER:-$(stat -f '%Su' "$ROOT")}"
echo "==> 以 $RUN_USER 身份编译"
BUILT="$(sudo -u "$RUN_USER" -- "$ROOT/scripts/build.sh" | tail -n 1)"

echo "==> 安装 root 只写二进制到 $BIN"
mkdir -p "$BIN_DIR"
install -o root -g wheel -m 755 "$BUILT" "$BIN"
touch "$LOG"
chown root:wheel "$LOG"
chmod 600 "$LOG"

xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"
  print -r -- "$s"
}

ARGS=("$BIN" nethelper "${SSIDS[@]}" "${EXTRA[@]}")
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
  <key>StandardOutPath</key>
  <string>$LOG</string>
  <key>StandardErrorPath</key>
  <string>$LOG</string>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"
chmod 644 "$PLIST"
plutil -lint "$PLIST" >/dev/null

echo "==> 加载 LaunchDaemon"
launchctl bootout "system/$LABEL" 2>/dev/null || true
for _ in {1..20}; do
  launchctl print "system/$LABEL" >/dev/null 2>&1 || break
  sleep 0.5
done
launchctl bootstrap system "$PLIST"
launchctl enable "system/$LABEL"

echo "已安装并启动 $LABEL（日志：$LOG）"
