#!/bin/sh
# 构建 Release 版 App，签名并打包为 DMG 安装包（含 SHA-256 校验文件）。
#
# 默认（ad-hoc 签名，未公证）：
#   ./scripts/package-dmg.sh
#
# Developer ID 签名并提交 Apple 公证与装订票据：
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE="audio-switch-notary" \
#   ./scripts/package-dmg.sh
#
# 仅使用 Developer ID 签名（暂不公证）：
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   ./scripts/package-dmg.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
fi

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
SIGN_IDENTITY=${SIGN_IDENTITY:--}
NOTARY_PROFILE=${NOTARY_PROFILE:-}
SKIP_BUILD=${SKIP_BUILD:-0}

if [ -n "$NOTARY_PROFILE" ] && [ "$SIGN_IDENTITY" = "-" ]; then
    echo "错误：启用 Apple 公证（NOTARY_PROFILE）时必须指定 Developer ID 证书（SIGN_IDENTITY）" >&2
    exit 2
fi

mkdir -p "$OUTPUT_DIR"

if [ "$SKIP_BUILD" != "1" ]; then
    echo "==> 构建 Rust 实时核与 Release App"
    "$ROOT/scripts/build.sh" --app --release
else
    echo "==> 跳过编译，复用现有 Release App"
fi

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

echo "==> 拷贝应用包并准备 DMG 内容"
ditto "$BUILT_APP" "$APP_DEST"
ln -s /Applications "$DMG_ROOT/Applications"

ENTITLEMENTS="$ROOT/Configuration/音频切换.entitlements"
if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "==> 执行 ad-hoc 代码签名并验证（含 entitlements 与 Hardened Runtime）"
    codesign --force --deep --options runtime \
        --entitlements "$ENTITLEMENTS" \
        --sign - \
        "$APP_DEST"
else
    echo "==> 使用 Developer ID 签名应用包（含 Hardened Runtime 与安全时间戳）"
    codesign --force --deep --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS" \
        --sign "$SIGN_IDENTITY" \
        "$APP_DEST"
fi
codesign --verify --deep --strict --verbose=2 "$APP_DEST"

echo "==> 生成压缩 DMG：$DMG_PATH"
rm -f "$DMG_PATH" "$SHA_PATH"
hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$DMG_ROOT" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

if [ "$SIGN_IDENTITY" != "-" ]; then
    echo "==> 对 DMG 进行签名"
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
    codesign --verify --strict --verbose=2 "$DMG_PATH"
fi

if [ -n "$NOTARY_PROFILE" ]; then
    echo "==> 提交 Apple 公证并等待结果（profile: $NOTARY_PROFILE）"
    xcrun notarytool submit "$DMG_PATH" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait

    echo "==> 装订公证票据（Staple）并验证"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"

    echo "==> 执行 Gatekeeper 验收"
    spctl -a -vvv -t open --context context:primary-signature "$DMG_PATH"
fi

echo "==> 生成 SHA-256 校验文件"
(cd "$OUTPUT_DIR" && shasum -a 256 "$DMG_NAME" > "$(basename "$SHA_PATH")")

echo "打包完成："
ls -lh "$DMG_PATH" "$SHA_PATH"
cat "$SHA_PATH"
