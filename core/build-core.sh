#!/usr/bin/env bash
# Builds the slicing core of Bambu Studio as static libraries.
#
#   core/build-core.sh ios          for the app
#   core/build-core.sh host         for the tests on this machine
#   core/build-core.sh host asan    the same with address checks
#
# Result: $SHALLOT_BUILD/core-<target>/src
set -euo pipefail
source "$(dirname "$0")/../scripts/env.sh"
TARGET="${1:?ios or host}"; KIND="${2:-}"
PREFIX="$SHALLOT_BUILD/deps/$TARGET/prefix"; BUILD="$SHALLOT_BUILD/core-$TARGET${KIND:+-$KIND}"
[ -d "$UPSTREAM/src/libslic3r" ] || { echo "Run core/fetch-upstream.sh first." >&2; exit 1; }
[ -d "$PREFIX/include/boost" ] || { echo "Run core/build-deps.sh $TARGET first." >&2; exit 1; }
OPTIONS=()
if [ "$TARGET" = ios ]; then
  need_sdk
  OPTIONS+=(-DCMAKE_TOOLCHAIN_FILE="$ROOT/core/cmake/toolchain-ios.cmake")
else
  export CC=clang CXX=clang++
  FLAGS="-Wno-everything"; [ "$KIND" = asan ] && FLAGS+=" -fsanitize=address -fno-omit-frame-pointer -g1"
  OPTIONS+=(-DCMAKE_CXX_FLAGS="-stdlib=libc++ $FLAGS" -DCMAKE_C_FLAGS="$FLAGS" -DCMAKE_EXE_LINKER_FLAGS="-stdlib=libc++ -fuse-ld=lld")
fi
cmake -G Ninja -S "$UPSTREAM" -B "$BUILD" "${OPTIONS[@]}" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_PREFIX_PATH="$PREFIX" -DTBB_DIR="$PREFIX/lib/cmake/TBB" -Dcereal_DIR="$PREFIX/lib/cmake/cereal" -DLIBNOISE_INCLUDE_DIR="$PREFIX/include/libnoise" \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
  -DBAMBU_IOS_CORE=ON -DSLIC3R_GUI=OFF -DSLIC3R_STATIC=ON -DSLIC3R_PCH=ON -DSLIC3R_BUILD_TESTS=OFF -DSLIC3R_ENC_CHECK=OFF \
  -DSLIC3R_ENABLE_OPENMESHCRAFT_BOOLEAN=OFF -DSLIC3R_ALLOW_MCUT_BOOLEAN=ON
cmake --build "$BUILD" -j"$JOBS" --target libslic3r libslic3r_cgal
echo "done: $BUILD"
