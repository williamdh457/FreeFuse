#!/bin/zsh
# Build (and optionally launch) the FreeFuse macOS app.
#   scripts/build_app.sh          build Debug
#   scripts/build_app.sh run      build, then (re)launch the app
# Signs with the stable Apple Development identity so Keychain items keep working
# across rebuilds (ad-hoc signing makes macOS ask for Keychain access every time).
set -e
ROOT=${0:A:h:h}
DD="$ROOT/.build/app-dd"
APP="$DD/Build/Products/Debug/FreeFuse.app"
cd "$ROOT/App"
command -v xcodegen >/dev/null && xcodegen generate >/dev/null
xcodebuild -project FreeFuse.xcodeproj -scheme FreeFuse -configuration Debug -derivedDataPath "$DD" \
  CODE_SIGN_IDENTITY=84FDDD77629240F247A78D89EAB9F255F23A75C5 CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=JXKX74D5LT \
  build > "$ROOT/.build/app-build.log" 2>&1 || { grep -E "error:" "$ROOT/.build/app-build.log" | sort -u | head -40; echo "编译失败，完整日志：$ROOT/.build/app-build.log"; exit 1; }
echo "编译成功：$APP"
if [[ "$1" == "run" ]]; then
  PAT="FreeFuse.app/Contents/MacOS/FreeFuse"
  pkill -f "$PAT" 2>/dev/null || true
  # Wait for the old instance to fully exit; opening while it is still terminating fails with LSOpen -600.
  for i in {1..50}; do pgrep -f "$PAT" >/dev/null || break; sleep 0.1; done
  pkill -9 -f "$PAT" 2>/dev/null || true
  for i in {1..3}; do open "$APP" && break; sleep 1; done
fi
