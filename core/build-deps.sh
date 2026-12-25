#!/usr/bin/env bash
# Builds the libraries the slicing core needs, from pinned sources.
#
#   core/build-deps.sh ios             for the app
#   core/build-deps.sh host            for the tests on this machine
#   core/build-deps.sh ios boost tbb   only these
#
# Result: $SHALLOT_BUILD/deps/<target>/prefix
set -euo pipefail
source "$(dirname "$0")/../scripts/env.sh"
TARGET="${1:?ios or host}"; shift
SRC="$SHALLOT_BUILD/deps/src"; WORK="$SHALLOT_BUILD/deps/$TARGET"; PREFIX="$WORK/prefix"; BUILDS="$WORK/build"; BIN="$WORK/bin"
mkdir -p "$SRC" "$PREFIX" "$BUILDS" "$BIN"

COMMON=(-G Ninja -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_PREFIX_PATH="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release
        -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5)
case "$TARGET" in
  ios)
    need_sdk
    COMMON+=(-DCMAKE_TOOLCHAIN_FILE="$ROOT/core/cmake/toolchain-ios.cmake")
    CONFIGURE_HOST=(--host=aarch64-apple-darwin)
    # configure scripts want the compiler as one word. OpenSSL adds "-arch arm64",
    # which clang on Linux does not know; -target says the same.
    # The C++ headers must be those of the SDK, see toolchain-ios.cmake.
    for pair in cc:clang cxx:clang++; do
      headers=""; [ "$pair" = cxx:clang++ ] && headers="-nostdinc++ -isystem \"$IOS_SDK_ROOT/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk/usr/include/c++/v1\""
      cat > "$BIN/${pair%%:*}" <<W
#!/usr/bin/env bash
args=(); skip=0
for a in "\$@"; do
  [ \$skip = 1 ] && { skip=0; continue; }
  case "\$a" in -arch) skip=1 ;; *) args+=("\$a") ;; esac
done
exec ${pair##*:} -target arm64-apple-ios18.0-simulator -isysroot "$IOS_SDK_ROOT/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk" $headers -fuse-ld=lld "\${args[@]}"
W
      chmod +x "$BIN/${pair%%:*}"
    done
    export CC="$BIN/cc" CXX="$BIN/cxx" AR=llvm-ar NM=llvm-nm RANLIB=llvm-ranlib ;;
  host)
    export CC=clang CXX=clang++
    COMMON+=(-DCMAKE_CXX_FLAGS="-stdlib=libc++ -Wno-everything" -DCMAKE_C_FLAGS="-Wno-everything" -DCMAKE_EXE_LINKER_FLAGS="-stdlib=libc++ -fuse-ld=lld")
    CONFIGURE_HOST=() ;;
  *) echo "target must be ios or host" >&2; exit 2 ;;
esac

fetch() { # url folder: downloads and unpacks into $SRC/folder
  local archive="$SRC/$2.${1##*.}"
  [ -d "$SRC/$2" ] && return
  [ -f "$archive" ] || { echo "  downloading $1"; curl -fL --retry 3 --silent --show-error -o "$archive.part" "$1"; mv "$archive.part" "$archive"; }
  rm -rf "$SRC/$2.tmp"; mkdir "$SRC/$2.tmp"
  case "$archive" in
    *.zip) unzip -q "$archive" -d "$SRC/$2.tmp"; mv "$SRC/$2.tmp"/* "$SRC/$2"; rmdir "$SRC/$2.tmp" ;;
    *) tar -xf "$archive" -C "$SRC/$2.tmp" --strip-components=1; mv "$SRC/$2.tmp" "$SRC/$2" ;;
  esac
}
cm() { # name source-folder options...
  local name="$1" source="$SRC/$2"; shift 2
  rm -rf "${BUILDS:?}/$name"
  # The iOS compiler comes from the toolchain file, not from the wrappers.
  env -u CC -u CXX $( [ "$TARGET" = host ] && echo "CC=clang CXX=clang++" ) cmake -S "$source" -B "$BUILDS/$name" "${COMMON[@]}" "$@"
  cmake --build "$BUILDS/$name" -j"$JOBS"
  cmake --install "$BUILDS/$name" > /dev/null
}
autotools() { # name source-folder options...
  local name="$1" source="$SRC/$2"; shift 2
  rm -rf "${BUILDS:?}/$name"; mkdir -p "$BUILDS/$name"
  (cd "$BUILDS/$name" && "$source/configure" "${CONFIGURE_HOST[@]}" --prefix="$PREFIX" --disable-shared --enable-static --with-pic "$@" && make -j"$JOBS" && make install) > "$BUILDS/$name.log" 2>&1 \
    || { tail -30 "$BUILDS/$name.log"; exit 1; }
}

dep_zlib()     { fetch https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz zlib-1.3.1
                 cm zlib zlib-1.3.1 -DZLIB_BUILD_EXAMPLES=OFF; rm -f "$PREFIX"/lib/libz*.dylib "$PREFIX"/lib/libz.so*; }
dep_expat()    { fetch https://github.com/libexpat/libexpat/releases/download/R_2_6_2/expat-2.6.2.tar.gz expat-2.6.2
                 cm expat expat-2.6.2 -DEXPAT_BUILD_TOOLS=OFF -DEXPAT_BUILD_EXAMPLES=OFF -DEXPAT_BUILD_TESTS=OFF -DEXPAT_BUILD_DOCS=OFF -DEXPAT_SHARED_LIBS=OFF; }
dep_png()      { fetch https://github.com/pnggroup/libpng/archive/refs/tags/v1.6.43.tar.gz libpng-1.6.43
                 cm png libpng-1.6.43 -DPNG_SHARED=OFF -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_FRAMEWORK=OFF -DPNG_ARM_NEON=off -DZLIB_ROOT="$PREFIX"; }
dep_tbb()      { fetch https://github.com/oneapi-src/oneTBB/archive/refs/tags/v2021.5.0.zip oneTBB-2021.5.0
                 cm tbb oneTBB-2021.5.0 -DTBB_TEST=OFF -DTBB_STRICT=OFF; }
dep_boost()    { fetch https://github.com/boostorg/boost/releases/download/boost-1.84.0/boost-1.84.0.tar.gz boost-1.84.0
                 # CMake 4 rejects these lines; they only group files in an IDE.
                 sed -i -E '/^source_group\((TREE .*boost\/locale|"headers" FILES "include\/boost\/locale\.hpp")/d' "$SRC/boost-1.84.0/libs/locale/CMakeLists.txt"
                 cm boost boost-1.84.0 -DBOOST_INCLUDE_LIBRARIES="system;filesystem;thread;log;locale;regex;chrono;atomic;date_time;iostreams;serialization;nowide" \
                    -DBUILD_TESTING=OFF -DBOOST_LOCALE_ENABLE_ICU=OFF -DBOOST_IOSTREAMS_ENABLE_ZSTD=OFF -DBOOST_IOSTREAMS_ENABLE_LZMA=OFF -DBOOST_IOSTREAMS_ENABLE_BZIP2=OFF
                 # Header-only libraries outside that list. All must be of this version, or
                 # the compiler takes the ones of the system.
                 cp -rn "$SRC"/boost-1.84.0/libs/*/include/boost "$PREFIX/include/"
                 cp -rn "$SRC"/boost-1.84.0/libs/numeric/*/include/boost "$PREFIX/include/"; }
dep_gmp()      { fetch https://ftp.gnu.org/gnu/gmp/gmp-6.3.0.tar.xz gmp-6.3.0
                 if [ "$TARGET" = ios ]; then autotools gmp gmp-6.3.0 --enable-cxx --disable-assembly CFLAGS="-O2 -fno-common"
                 else autotools gmp gmp-6.3.0 --enable-cxx CC="clang -std=gnu17" CXX="clang++ -stdlib=libc++" CFLAGS="-O2 -Wno-everything"; fi; }
dep_mpfr()     { fetch https://ftp.gnu.org/gnu/mpfr/mpfr-4.2.1.tar.xz mpfr-4.2.1
                 if [ "$TARGET" = ios ]; then autotools mpfr mpfr-4.2.1 --with-gmp="$PREFIX" CFLAGS=-O2
                 else autotools mpfr mpfr-4.2.1 --with-gmp="$PREFIX" --disable-float128 ac_cv_type__Float128=yes mpfr_cv_c_float128=no CFLAGS="-O2 -Wno-everything"; fi; }
dep_cgal()     { fetch https://github.com/CGAL/cgal/archive/refs/tags/v5.4.zip cgal-5.4
                 cm cgal cgal-5.4 -DCGAL_HEADER_ONLY=ON -DCGAL_Boost_USE_STATIC_LIBS=ON
                 # CGAL 5.4 uses a member that newer versions of Boost no longer have.
                 sed -i 's/this->base() == nullptr/g == nullptr/g' "$PREFIX/include/CGAL/boost/graph/iterator.h"; }
dep_nlopt()    { fetch https://github.com/stevengj/nlopt/archive/refs/tags/v2.5.0.tar.gz nlopt-2.5.0
                 cm nlopt nlopt-2.5.0 -DNLOPT_PYTHON=OFF -DNLOPT_OCTAVE=OFF -DNLOPT_MATLAB=OFF -DNLOPT_GUILE=OFF -DNLOPT_SWIG=OFF -DNLOPT_TESTS=OFF; }
dep_freetype() { fetch https://github.com/freetype/freetype/archive/refs/tags/VER-2-12-1.tar.gz freetype-2.12.1
                 cm freetype freetype-2.12.1 -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON -DZLIB_ROOT="$PREFIX"; }
dep_libnoise() { fetch https://github.com/bambulab/libnoise/archive/refs/tags/v1.0.0.zip libnoise-1.0.0
                 cm libnoise libnoise-1.0.0; }
dep_cereal()   { fetch https://github.com/USCiLab/cereal/archive/refs/tags/v1.3.0.tar.gz cereal-1.3.0
                 cp -r "$SRC/cereal-1.3.0/include/cereal" "$PREFIX/include/"
                 # Headers only; the core asks for a CMake package, so here is a small one.
                 mkdir -p "$PREFIX/lib/cmake/cereal"; cat > "$PREFIX/lib/cmake/cereal/cerealConfig.cmake" <<'C'
get_filename_component(CEREAL_INCLUDE_DIR "${CMAKE_CURRENT_LIST_DIR}/../../../include" ABSOLUTE)
set(cereal_FOUND TRUE)
foreach(name cereal cereal::cereal)
  if(NOT TARGET ${name})
    add_library(${name} INTERFACE IMPORTED)
    set_target_properties(${name} PROPERTIES INTERFACE_INCLUDE_DIRECTORIES "${CEREAL_INCLUDE_DIR}")
  endif()
endforeach()
C
               }
dep_openssl()  { fetch https://github.com/openssl/openssl/releases/download/openssl-3.3.2/openssl-3.3.2.tar.gz openssl-3.3.2
                 [ "$TARGET" = host ] && return # the tests use the one of the system
                 rm -rf "${BUILDS:?}/openssl"; mkdir -p "$BUILDS/openssl"
                 (cd "$BUILDS/openssl" && "$SRC/openssl-3.3.2/Configure" darwin64-arm64-cc no-shared no-asm no-tests no-apps no-docs --prefix="$PREFIX" --openssldir="$PREFIX/ssl" \
                   && make -j"$JOBS" && make install_sw) > "$BUILDS/openssl.log" 2>&1 || { tail -30 "$BUILDS/openssl.log"; exit 1; }; }

WANT=("$@"); [ ${#WANT[@]} -gt 0 ] || WANT=(zlib expat png tbb boost gmp mpfr cgal nlopt freetype libnoise cereal openssl)
for name in "${WANT[@]}"; do echo "== $name ($TARGET)"; "dep_$name"; done
echo "done: $PREFIX"
