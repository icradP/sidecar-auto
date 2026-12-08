#!/bin/zsh
# 卸载 LaunchAgent 和 sidecarctl；若以 sudo 运行也会一并卸载系统级 nethelper。加 --purge 同时删除令牌和日志。
set -euo pipefail

LABEL=local.sidecar-auto
NET_LABEL=local.sidecar-auto.nethelper

TARGET_UID="${SUDO_UID:-$UID}"
TARGET_HOME="$(dscl . -read "/Users/$(id -un "$TARGET_UID")" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[[ -z "$TARGET_HOME" ]] && TARGET_HOME="$HOME"

launchctl bootout "gui/$TARGET_UID/$LABEL" 2>/dev/null || true
rm -f "$TARGET_HOME/Library/LaunchAgents/$LABEL.plist" "$TARGET_HOME/.local/bin/sidecarctl"

if [[ $EUID -eq 0 ]]; then
  launchctl bootout "system/$NET_LABEL" 2>/dev/null || true
  rm -f "/Library/LaunchDaemons/$NET_LABEL.plist" "/usr/local/libexec/sidecarctl"
  if [[ "${1:-}" == "--purge" ]]; then
    rm -rf "/Library/Application Support/sidecar-auto"
    rm -f /var/log/sidecar-auto-nethelper.log
  fi
elif [[ -f "/Library/LaunchDaemons/$NET_LABEL.plist" ]]; then
  echo "提示：检测到系统级 $NET_LABEL，如需一并卸载请执行 sudo $0 $*"
fi

if [[ "${1:-}" == "--purge" ]]; then
  rm -rf "$TARGET_HOME/Library/Application Support/sidecar-auto"
  rm -f "$TARGET_HOME/Library/Logs/sidecar-auto.log" "$TARGET_HOME/Library/Logs/sidecar-auto-login.log"
  rm -f "$TARGET_HOME"/Library/Logs/sidecar-auto-login-*.png(N)
fi
echo "已卸载 $LABEL"
