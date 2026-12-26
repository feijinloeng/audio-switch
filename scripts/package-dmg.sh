#!/bin/sh
# 构建 Release 版 App，进行 ad-hoc 签名并打包为 DMG 安装包（含 SHA-256 校验文件）。
#
# 用法：
#   ./scripts/package-dmg.sh
#   VERSION=1.0.0 OUTPUT_DIR=./dist ./scripts/package-dmg.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VERSION=${VERSION:-$(awk -F'"' '/MARKETING_VERSION:/ {print $2; exit}' "$ROOT/project.yml")}
if [ -z "$VERSION" ]; then
    VERSION="1.0.0"
fi
ARCH="arm64"
APP_DISPLAY_NAME="音频切换"
VOLUME_NAME="音频切换 ${VERSION}"
OUTPUT_DIR=${OUTPUT_DIR:-"$ROOT/dist"}
DMG_NAME="AudioSwitch-v${VERSION}-${ARCH}.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
SHA_PATH="${DMG_PATH}.sha256"

mkdir -p "$OUTPUT_DIR"

echo "==> 1/5 构建 Rust 实时核与 Release App"
"$ROOT/scripts/build.sh" --app --release

BUILT_APP="$ROOT/out/DerivedData/Build/Products/Release/YinPinQieHuan.app"
if [ ! -d "$BUILT_APP" ]; then
    echo "错误：未找到构建产物 $BUILT_APP" >&2
    exit 1
fi

STAGE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/audio-switch-dmg.XXXXXX")
cleanup() {
    rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

DMG_ROOT="$STAGE_DIR/dmg-root"
mkdir -p "$DMG_ROOT"
APP_DEST="$DMG_ROOT/${APP_DISPLAY_NAME}.app"

echo "==> 2/5 拷贝应用包并准备 DMG 内容"
ditto "$BUILT_APP" "$APP_DEST"
ln -s /Applications "$DMG_ROOT/Applications"

echo "==> 3/5 执行 ad-hoc 代码签名并验证（含 entitlements 与 Hardened Runtime）"
ENTITLEMENTS="$ROOT/Configuration/音频切换.entitlements"
codesign --force --deep --options runtime \
    --entitlements "$ENTITLEMENTS" \
    --sign - \
    "$APP_DEST"
codesign --verify --deep --strict --verbose=2 "$APP_DEST"

echo "==> 4/5 生成压缩 DMG：$DMG_PATH"
rm -f "$DMG_PATH" "$SHA_PATH"
hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$DMG_ROOT" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

echo "==> 5/5 生成 SHA-256 校验文件"
(cd "$OUTPUT_DIR" && shasum -a 256 "$DMG_NAME" > "$(basename "$SHA_PATH")")

echo "打包完成："
ls -lh "$DMG_PATH" "$SHA_PATH"
cat "$SHA_PATH"
