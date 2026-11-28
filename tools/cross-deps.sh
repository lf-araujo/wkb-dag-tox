#!/bin/sh
# Static libsodium and c-toxcore for one target, built with zig, so wkbnode
# links them in and needs nothing on the machine it runs on:
#   tools/cross-deps.sh windows-x86_64 | macos-x86_64 | macos-arm64 | linux-x86_64
# Into ~/.cache/wkb-build/<target> (lib/, include/, lib/pkgconfig/toxcore.pc).
# Sources, downloaded once into ~/.cache/wkb-build/dl:
#   libsodium-1.0.20-stable.tar.gz  https://download.libsodium.org/libsodium/releases/
#   c-toxcore-0.2.19.tar.gz          https://github.com/TokTok/c-toxcore/releases/tag/v0.2.19
set -e
T=$1
B=${WKB_BUILD:-$HOME/.cache/wkb-build}
case "$T" in
  windows-x86_64) Z=x86_64-windows-gnu;  HOST=x86_64-w64-mingw32;  SYS=Windows ;;
  macos-x86_64)   Z=x86_64-macos.11.0;   HOST=x86_64-apple-darwin; SYS=Darwin ;;
  macos-arm64)    Z=aarch64-macos.11.0;  HOST=aarch64-apple-darwin; SYS=Darwin ;;
  linux-x86_64)   Z=x86_64-linux-gnu.2.28; HOST=x86_64-linux-gnu;   SYS=Linux ;;
  *) echo "usage: $0 windows-x86_64|macos-x86_64|macos-arm64|linux-x86_64"; exit 2 ;;
esac
P=$B/$T
W=$B/work-$T
mkdir -p "$P" "$W"

# zig as a plain compiler (cmake and configure want one word per tool)
for tool in cc c++ ar ranlib; do
  case $tool in
    cc)  body="exec zig cc -target $Z \"\$@\"" ;;
    c++) body="exec zig c++ -target $Z \"\$@\"" ;;
    *)   body="exec zig $tool \"\$@\"" ;;
  esac
  printf '#!/bin/sh\n%s\n' "$body" > "$W/zig-$tool"
  chmod +x "$W/zig-$tool"
done

# libsodium
SODIUM=$(ls "$B"/libsodium-1.0.20-stable.tar.gz "$B"/dl/libsodium-1.0.20-stable.tar.gz 2>/dev/null | head -1)
if [ ! -f "$P/lib/libsodium.a" ]; then
  rm -rf "$W/sodium" && mkdir -p "$W/sodium"
  tar -xzf "$SODIUM" -C "$W/sodium" --strip-components=1
  (cd "$W/sodium" && CC="$W/zig-cc" AR="$W/zig-ar" RANLIB="$W/zig-ranlib" \
    ./configure --host=$HOST --disable-shared --enable-static --with-pic \
      --disable-dependency-tracking --prefix="$P" > configure.log 2>&1 &&
    make -j8 > make.log 2>&1 && make install > install.log 2>&1) ||
    { echo "libsodium failed: see $W/sodium/*.log"; exit 1; }
fi

# c-toxcore (no audio/video, no tools, no tests)
if [ ! -f "$P/lib/libtoxcore.a" ]; then
  rm -rf "$W/toxcore" && mkdir -p "$W/toxcore/build"
  tar -xzf "$B/dl/c-toxcore-0.2.19.tar.gz" -C "$W/toxcore" --strip-components=1
  (cd "$W/toxcore/build" && PKG_CONFIG_PATH="$P/lib/pkgconfig" PKG_CONFIG_LIBDIR="$P/lib/pkgconfig" \
    cmake .. -G Ninja -DCMAKE_SYSTEM_NAME=$SYS -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_COMPILER="$W/zig-cc" -DCMAKE_CXX_COMPILER="$W/zig-c++" \
      -DCMAKE_AR="$W/zig-ar" -DCMAKE_RANLIB="$W/zig-ranlib" \
      -DCMAKE_INSTALL_PREFIX="$P" -DCMAKE_INSTALL_LIBDIR=lib \
      -DCMAKE_FIND_ROOT_PATH="$P" -DCMAKE_PREFIX_PATH="$P" \
      -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DBUILD_TOXAV=OFF -DMUST_BUILD_TOXAV=OFF \
      -DBOOTSTRAP_DAEMON=OFF -DDHT_BOOTSTRAP=OFF -DAUTOTEST=OFF -DUNITTEST=OFF \
      -DBUILD_MISC_TESTS=OFF -DBUILD_FUN_UTILS=OFF -DUSE_IPV6=ON > cmake.log 2>&1 &&
    ninja > ninja.log 2>&1 && ninja install > install.log 2>&1) ||
    { echo "c-toxcore failed: see $W/toxcore/build/*.log"; exit 1; }
fi
# librt is Linux's: cmake's check finds clock_gettime and names it anyway
if [ "$SYS" != Linux ]; then
  sed -i 's/^Libs.private: -lrt$/Libs.private:/' "$P/lib/pkgconfig/toxcore.pc"
fi
echo "$T: $P (libsodium.a, libtoxcore.a, lib/pkgconfig)"
