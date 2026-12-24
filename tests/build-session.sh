#!/usr/bin/env bash
# Builds the engine of the app plus its command line test for this machine.
#
#   tests/build-session.sh          -> $SHALLOT_BUILD/session-test
#   tests/build-session.sh asan     the same with address checks
#
# Needs core/build-deps.sh host and core/build-core.sh host once before.
set -euo pipefail
source "$(dirname "$0")/../scripts/env.sh"
KIND="${1:-}"; CORE="$SHALLOT_BUILD/core-host${KIND:+-$KIND}"; PREFIX="$SHALLOT_BUILD/deps/host/prefix"
OUT="$CORE/session"; UP="$UPSTREAM/src"; ENGINE="$ROOT/app/Sources/SliceEngine"; RESULT="$SHALLOT_BUILD/session-test${KIND:+-$KIND}"
mkdir -p "$OUT"
FLAGS=(-std=c++17 -stdlib=libc++ -O2 -DNDEBUG -w -fPIC
  -DBAMBU_HAVE_LIBSLIC3R=1 -DBAMBU_IOS_CORE=1 -DUSE_TBB -DTBB_USE_CAPTURED_EXCEPTION=0 -DUNICODE -D_UNICODE
  -I"$ENGINE/include" -I"$ENGINE"
  -I"$UP" -I"$UP/libslic3r" -I"$UP/eigen" -I"$UP/clipper2/Clipper2Lib/include" -I"$UP/miniz" -I"$UP/admesh"
  -I"$UP/libnest2d/include" -I"$UP/nlohmann" -I"$UP/libigl" -I"$UP/mcut/include" -I"$CORE/src/libslic3r" -I"$CORE/src/platform" -I"$CORE/src" -I"$PREFIX/include")
[ "$KIND" = asan ] && FLAGS+=(-fsanitize=address -fno-omit-frame-pointer -g1)
pids=()
for f in session_library session_model session_slice SettingsRules ColorStubs nanosvg_impl; do
  src="$ENGINE/$f.cpp"; obj="$OUT/$f.o"
  if [ ! -e "$obj" ] || [ -n "$(find "$ENGINE" -newer "$obj" \( -name "$f.cpp" -o -name '*.h' -o -name '*.hpp' \) | head -1)" ]; then
    clang++ "${FLAGS[@]}" -c "$src" -o "$obj" & pids+=($!)
  fi
done
clang++ "${FLAGS[@]}" -c "$ROOT/tests/session_test.cpp" -o "$OUT/session_test.o" & pids+=($!)
for p in "${pids[@]}"; do wait "$p"; done
LIBS=$(find "$CORE/src" -name '*.a')
clang++ -stdlib=libc++ -fuse-ld=lld $([ "$KIND" = asan ] && echo -fsanitize=address) -o "$RESULT" "$OUT"/*.o \
  -Wl,--start-group $LIBS "$PREFIX"/lib/*.a -Wl,--end-group -lpthread -ldl -lcrypto
echo "built: $RESULT"
