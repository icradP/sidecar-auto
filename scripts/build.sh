#!/bin/zsh
# 编译 sidecarctl，产物默认输出到项目内 .build/sidecarctl（可通过环境变量 BUILD_DIR 覆盖）。
set -euo pipefail

ROOT="${0:A:h:h}"
BUILD_DIR="${BUILD_DIR:-$ROOT/.build}"
ARCH="${ARCH:-$(uname -m)}"
mkdir -p "$BUILD_DIR/tmp" "$BUILD_DIR/module-cache"
export TMPDIR="$BUILD_DIR/tmp"

xcrun swiftc -O \
  -target "${ARCH}-apple-macos13.0" \
  -module-cache-path "$BUILD_DIR/module-cache" \
  -import-objc-header "$ROOT/Sources/sidecarctl/Bridging.h" \
  "$ROOT"/Sources/sidecarctl/*.swift \
  -o "$BUILD_DIR/sidecarctl"

codesign --force --sign - --identifier local.sidecar-auto "$BUILD_DIR/sidecarctl" >/dev/null 2>&1
echo "$BUILD_DIR/sidecarctl"
