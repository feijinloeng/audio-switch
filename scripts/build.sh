#!/bin/sh
# 构建 Rust 实时核，可选出 Mac App。
#
#   ./scripts/build.sh [--app] [--release]
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUILD_APP=0
PROFILE=debug

while [ $# -gt 0 ]; do
    case "$1" in
        --app) BUILD_APP=1 ;;
        --release) PROFILE=release ;;
        *)
            echo "未知参数：$1" >&2
            exit 2
            ;;
    esac
    shift
done

if [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
fi

CC=$(xcrun -f clang 2>/dev/null || echo /usr/bin/clang)
NM=$(xcrun -f nm 2>/dev/null || echo /usr/bin/nm)
OUT="$ROOT/out"
mkdir -p "$OUT/probe"

SYSROOT=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)

if [ "$PROFILE" = "release" ]; then
    (cd "$ROOT/rust" && cargo build -p rt-ffi --release)
    CORE_LIB="$ROOT/rust/target/release/librt_ffi.a"
else
    (cd "$ROOT/rust" && cargo build -p rt-ffi)
    CORE_LIB="$ROOT/rust/target/debug/librt_ffi.a"
fi

if [ -n "$SYSROOT" ]; then
    set -- -isysroot "$SYSROOT"
else
    set --
fi
"$CC" -std=c17 -O2 "$@" -I"$ROOT/include" \
    "$ROOT/scripts/link-probe.c" -Wl,-force_load,"$CORE_LIB" \
    -framework CoreFoundation \
    -o "$OUT/probe/link-probe"

SYMBOLS=$("$NM" -g "$OUT/probe/link-probe" | grep -c '_ypq_' || true)
EXPECTED_SYMBOLS=107
if [ "$SYMBOLS" -ne "$EXPECTED_SYMBOLS" ]; then
    echo "断言失败：链接产物解析到 $SYMBOLS 个 ypq_ 符号（期望 $EXPECTED_SYMBOLS）" >&2
    exit 1
fi
echo "核心来源：rust（${SYMBOLS} 个 ypq_ 符号解析成功）"

if [ "$BUILD_APP" = "1" ]; then
    if ! command -v xcodegen >/dev/null 2>&1; then
        echo "缺少 xcodegen：brew install xcodegen" >&2
        exit 1
    fi
    (cd "$ROOT" && xcodegen generate >/dev/null)
    if [ "$PROFILE" = "release" ]; then
        CONFIG=Release
        ONLY_ACTIVE_ARCH=NO
    else
        CONFIG=Debug
        ONLY_ACTIVE_ARCH=YES
    fi
    xcodebuild -project "$ROOT/音频切换.xcodeproj" -scheme 音频切换 \
        -configuration "$CONFIG" -derivedDataPath "$OUT/DerivedData" \
        ARCHS=arm64 ONLY_ACTIVE_ARCH="$ONLY_ACTIVE_ARCH" \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
fi

echo "build.sh 完成"
