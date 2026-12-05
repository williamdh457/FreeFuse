#!/bin/zsh
# Build a self-contained Release FreeFuse.app and package it into a drag-and-drop DMG.
# Usage:
#   scripts/package_release.sh [version]
# Example:
#   scripts/package_release.sh 0.1.0
set -euo pipefail

ROOT=${0:A:h:h}
VERSION="${1:-0.1.0}"
DD="$ROOT/.build/release-dd"
DIST_DIR="$ROOT/.build/release-dist"
BUILT_APP="$DD/Build/Products/Release/FreeFuse.app"
DIST_APP="$DIST_DIR/FreeFuse.app"
STAGE_DIR="$DIST_DIR/dmg-stage"
DMG_NAME="FreeFuse-${VERSION}-arm64.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
BUILD_LOG="$ROOT/.build/release-build.log"

if [[ ! -f "$ROOT/.build/dovi/libfreefuse_dovi.a" ]]; then
  echo "缺少 $ROOT/.build/dovi/libfreefuse_dovi.a，请先运行 scripts/bootstrap_dovi.sh（或 --download）。" >&2
  exit 1
fi

mkdir -p "$ROOT/.build" "$DIST_DIR"

echo "==> [1/5] 生成 Xcode 工程并编译 Release (v$VERSION)..."
cd "$ROOT/App"
command -v xcodegen >/dev/null || { echo "缺少 xcodegen，请先安装：brew install xcodegen" >&2; exit 1; }
xcodegen generate >/dev/null

# Override signing to clean ad-hoc so no personal Apple Development team/cert leaks into the release binary.
if ! xcodebuild -project FreeFuse.xcodeproj -scheme FreeFuse -configuration Release \
  -derivedDataPath "$DD" \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
  ENABLE_HARDENED_RUNTIME=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$VERSION" \
  build > "$BUILD_LOG" 2>&1; then
  grep -E "error:" "$BUILD_LOG" | sort -u | head -40 || true
  echo "Release 编译失败，完整日志：$BUILD_LOG" >&2
  exit 1
fi

[[ -d "$BUILT_APP" ]] || { echo "未找到构建产物：$BUILT_APP" >&2; exit 1; }

echo "==> [2/5] 复制 App 并收拢所有第三方动态库到 Contents/Frameworks..."
rm -rf "$DIST_APP"
ditto "$BUILT_APP" "$DIST_APP"
python3 "$ROOT/scripts/bundle_dylibs.py" "$DIST_APP"

echo "==> [3/5] 清除扩展属性并由内而外执行 Ad-hoc 签名..."
xattr -cr "$DIST_APP"
for lib in "$DIST_APP"/Contents/Frameworks/*.dylib(N); do
  codesign --force --sign - --timestamp=none "$lib"
done
if [[ -f "$DIST_APP/Contents/MacOS/FreeFusePluginHost" ]]; then
  codesign --force --sign - --timestamp=none "$DIST_APP/Contents/MacOS/FreeFusePluginHost"
fi
codesign --force --sign - --timestamp=none "$DIST_APP"

echo "==> [4/5] 严格校验签名完整性..."
codesign --verify --deep --strict --verbose=2 "$DIST_APP"

echo "==> [5/5] 生成拖拽安装 DMG 与 SHA-256..."
rm -rf "$STAGE_DIR" "$DMG_PATH" "${DMG_PATH}.sha256"
mkdir -p "$STAGE_DIR"
ditto "$DIST_APP" "$STAGE_DIR/FreeFuse.app"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create -volname "FreeFuse" -srcfolder "$STAGE_DIR" -ov -format UDZO -imagekey zlib-level=9 "$DMG_PATH" >/dev/null
rm -rf "$STAGE_DIR"

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")

DMG_SIZE=$(du -h "$DMG_PATH" | awk '{print $1}')
echo "打包完成："
echo "  App : $DIST_APP"
echo "  DMG : $DMG_PATH ($DMG_SIZE)"
echo "  SHA : $(cat "${DMG_PATH}.sha256")"
