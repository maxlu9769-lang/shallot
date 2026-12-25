#!/usr/bin/env bash
# Builds the app with xtool, on Linux.
#
#   scripts/build-app.sh                for an iPad
#   scripts/build-app.sh --simulator    for the simulator
#
# Needs core/build-deps.sh ios and core/build-core.sh ios once before.
# Result: $SHALLOT_BUILD/app/device|simulator/Shallot.app, not signed.
set -euo pipefail
source "$(dirname "$0")/env.sh"
need_sdk
SLICE=device; TRIPLE=arm64-apple-ios26.0; EXTRA=()
for arg in "$@"; do
  case "$arg" in --simulator) SLICE=simulator; TRIPLE+=-simulator ;; *) EXTRA+=("$arg") ;; esac
done
[ -f "$SHALLOT_BUILD/core-ios/src/libslic3r/liblibslic3r.a" ] || { echo "Run core/build-core.sh ios first." >&2; exit 1; }
RESOURCES="$SHALLOT_BUILD/resources"
# Again when a language was added or the script changed.
WANTED="$(ls "$ROOT/app/Languages"; md5sum <"$ROOT/scripts/build-resources.py")"
if [ "$(cat "$RESOURCES/.made-for" 2>/dev/null)" != "$WANTED" ]; then
  python3 "$ROOT/scripts/build-resources.py" "$UPSTREAM" "$RESOURCES"
  echo "$WANTED" >"$RESOURCES/.made-for"
fi
python3 "$ROOT/scripts/check-languages.py"

# xtool builds inside the package, so it works on a copy: the repository stays small.
PACKAGE="$SHALLOT_BUILD/swift"
mkdir -p "$PACKAGE"
rsync -a --delete --exclude /.build --exclude /xtool "$ROOT/app/" "$PACKAGE/"

# A private copy of xtool and Swift in .tools wins over the installed one.
BUNDLE="$(cd "$IOS_SDK_ROOT/../.." && pwd)"
if [ -x "$SHALLOT_TOOLS/xtool-app/squashfs-root/AppRun" ]; then
  export XDG_CONFIG_HOME="$SHALLOT_TOOLS/xdg" XDG_CACHE_HOME="$SHALLOT_TOOLS/cache" HOME="$SHALLOT_TOOLS/home" TMPDIR="$SHALLOT_TOOLS/tmp"
  export CLANG_MODULE_CACHE_PATH="$SHALLOT_TOOLS/cache/clang-modules" DEVELOPER_DIR="$BUNDLE" XCODE_EXTRA_PLATFORM_FOLDERS="$IOS_SDK_ROOT"
  export PATH="$BUNDLE/toolset/bin:$SHALLOT_TOOLS/usr/bin:$SHALLOT_TOOLS/xtool-app/squashfs-root:$PATH"
  export LD_LIBRARY_PATH="$SHALLOT_TOOLS/swift-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export APPDIR="$SHALLOT_TOOLS/xtool-app/squashfs-root"
  mkdir -p "$TMPDIR"
  XTOOL="$APPDIR/AppRun"
else
  XTOOL="$(command -v xtool)" || { echo "xtool is not installed, see README.md." >&2; exit 1; }
fi
(cd "$PACKAGE" && "$XTOOL" dev build --configuration "${CONFIGURATION:-release}" --triple "$TRIPLE" "${EXTRA[@]}")

# xtool writes both kinds to the same place.
APP="$SHALLOT_BUILD/app/$SLICE/Shallot.app"
rm -rf "${APP:?}"; mkdir -p "$(dirname "$APP")"
cp -R "$PACKAGE/xtool/Shallot.app" "$APP"
cp -R "$ROOT"/app/Languages/*.lproj "$APP/"
python3 "$ROOT/scripts/check-languages.py" --source "$APP/zh-Hans.lproj/Localizable.strings"
cp "$ROOT/tests/fixtures/shallot.stl" "$APP/Example.stl"
BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)" python3 "$ROOT/scripts/patch-plist.py" "$APP/Info.plist"
cp "$ROOT"/app/Icon/{AppIcon,Icon-,Preview-}*.png "$APP/"
cp "$ROOT/LICENSE" "$APP/LICENSE.txt"
cp -R "$RESOURCES" "$APP/StudioResources"
# A function newer than the oldest supported system would stop the app from starting there.
if llvm-nm -u "$APP/Shallot" | grep -q __hash_memory; then
  echo "error: built with the C++ headers of this computer instead of the SDK's" >&2; exit 1
fi
echo "built: $APP"
