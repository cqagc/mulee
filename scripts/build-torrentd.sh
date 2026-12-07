#!/bin/bash
# 静态构建 BT 辅助进程；也供 Xcode postBuildScripts 打包使用。
set -euo pipefail
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8
export MACOSX_DEPLOYMENT_TARGET=26.0

error() { echo "error: mulee-torrentd: $*" >&2; exit 1; }
SRCROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
CACHE="${MULEE_THIRDPARTY_CACHE:-$SRCROOT/build/thirdparty}"
SRCROOT="$(cd "$SRCROOT" && pwd -P)"
mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd -P)"
# -ffile-prefix-map 同时清理 __FILE__/assert 宏与 DWARF 源码路径。
PREFIX_FLAGS="-ffile-prefix-map=$HOME=home -ffile-prefix-map=$SRCROOT=. -ffile-prefix-map=$CACHE=build/thirdparty"
STANDALONE=0
if [ "${1:-}" = "--standalone" ] && [ "$#" = 1 ]; then
  STANDALONE=1
elif [ "$#" != 0 ]; then
  error "用法：$0 [--standalone]"
fi
for tool in cmake clang++ patch; do
  command -v "$tool" >/dev/null || error "缺少 ${tool}；请安装 Xcode 命令行工具并运行 brew install cmake boost"
done
BOOST=/opt/homebrew/opt/boost
[ -f "$BOOST/include/boost/json/src.hpp" ] || error "缺少 Boost；请运行 brew install cmake boost"
# 空子模块目录中的 git 会向上找到父仓库，因此先检查模块自身的 .git。
submodule_revision() {
  local module="$1" revision
  if [ -e "$SRCROOT/ThirdParty/$module/.git" ]; then
    git -C "$SRCROOT/ThirdParty/$module" rev-parse HEAD
  else
    revision="$(git -C "$SRCROOT" ls-files -s -- "ThirdParty/$module" | awk '$1 == "160000" && $3 == "0" { print $2 }')"
    [ -n "$revision" ] || error "找不到子模块 ThirdParty/$module 的 gitlink"
    printf '%s\n' "$revision"
  fi
}
OPENSSL_REV="$(submodule_revision openssl)"
LT_REV="$(submodule_revision libtorrent)"

mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd -P)"
JOBS="$(sysctl -n hw.logicalcpu)"
OPENSSL_FLAGS=(darwin64-arm64-cc no-shared no-tests no-docs no-apps
  --prefix=/mulee-openssl --libdir=lib --openssldir=/private/etc/ssl
  -mmacosx-version-min=26.0 $PREFIX_FLAGS)
LT_FLAGS=("-DCMAKE_C_FLAGS=$PREFIX_FLAGS" "-DCMAKE_CXX_FLAGS=$PREFIX_FLAGS"
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCMAKE_OSX_ARCHITECTURES=arm64
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DOPENSSL_USE_STATIC_LIBS=TRUE
  -Ddeprecated-functions=OFF -Dpython-bindings=OFF -Dbuild_tools=OFF
  "-DBoost_ROOT=$BOOST" -DCMAKE_CXX_STANDARD=17)
# CMake 的绝对路径只用于构建/安装；命中后直接链接头文件和静态库，键无需缓存路径。
KEY="$( {
  printf '%s\n' "$OPENSSL_REV" "$(shasum -a 256 < "$0")"
  printf '%s\n' "$LT_REV"
  for patch_file in "$SRCROOT"/Helpers/mulee-torrentd/patches/*.patch; do
    [ -f "$patch_file" ] || continue
    printf '%s\n' "$(basename "$patch_file")"
    cat "$patch_file"
  done
  printf '%s\n' "${OPENSSL_FLAGS[@]}" "${LT_FLAGS[@]}"
  clang++ --version
  # 显式选择 SDK，避免 Xcode 的 SDKROOT 与 standalone 返回不同的 SDK 路径别名。
  xcrun --sdk macosx --show-sdk-path
  cat "$BOOST/include/boost/version.hpp"
} | shasum -a 256 | awk '{print $1}')"
DEPS="$CACHE/$KEY"
SSL_DESTDIR="$DEPS/openssl"
SSL="$SSL_DESTDIR/mulee-openssl"
LT="$DEPS/libtorrent"
mkdir -p "$DEPS" "$CACHE/bin"
if [ ! -f "$DEPS/complete" ] || [ ! -f "$SSL/lib/libcrypto.a" ] || [ ! -f "$LT/lib/libtorrent-rasterbar.a" ]; then
  for sub in openssl libtorrent; do
    [ -f "$SRCROOT/ThirdParty/$sub/.git" ] && [ -d "$SRCROOT/ThirdParty/$sub/include" ] \
      || error "子模块 $sub 未初始化；请运行 git submodule update --init --recursive"
  done
  echo "mulee-torrentd: 首次构建静态依赖（约 8 分钟），日志：$DEPS"
  rm -rf "$DEPS/openssl-src" "$DEPS/libtorrent-src" "$DEPS/libtorrent-build" "$SSL_DESTDIR" "$LT"
  mkdir -p "$DEPS/openssl-src" "$DEPS/libtorrent-src"
  # 在源码副本中构建，绝不写子模块。
  rsync -a --exclude .git "$SRCROOT/ThirdParty/openssl/" "$DEPS/openssl-src/"
  (
    cd "$DEPS/openssl-src"
    # OpenSSL 会把编译参数写进版本信息；摘要不保留含绝对路径的映射参数。
    # 只修改缓存副本中的摘要生成规则，实际编译继续使用完整 FLAGS。
    sed -i '' 's/\$(LIB_CFLAGS)/$(filter-out -ffile-prefix-map=%,$(LIB_CFLAGS))/' crypto/build.info
    ./Configure "${OPENSSL_FLAGS[@]}"
    make -j"$JOBS"
    make install_sw "DESTDIR=$SSL_DESTDIR"
  ) > "$DEPS/openssl.log" 2>&1 || error "OpenSSL 构建失败，见 $DEPS/openssl.log"
  git -C "$SRCROOT/ThirdParty/libtorrent" archive "$LT_REV" | tar -x -C "$DEPS/libtorrent-src"
  # git archive does not expand nested submodules. Export the dependency at
  # the gitlink recorded by LT_REV, rather than using its possibly newer HEAD.
  TRY_SIGNAL_REV="$(git -C "$SRCROOT/ThirdParty/libtorrent" ls-tree "$LT_REV" -- deps/try_signal | awk '{print $3}')"
  [ -n "$TRY_SIGNAL_REV" ] || error "找不到 libtorrent 的 try_signal gitlink"
  mkdir -p "$DEPS/libtorrent-src/deps/try_signal"
  git -C "$SRCROOT/ThirdParty/libtorrent/deps/try_signal" archive "$TRY_SIGNAL_REV" \
    | tar -x -C "$DEPS/libtorrent-src/deps/try_signal"
  for patch_file in "$SRCROOT"/Helpers/mulee-torrentd/patches/*.patch; do
    [ -f "$patch_file" ] || continue
    patch --batch -p1 -d "$DEPS/libtorrent-src" < "$patch_file" \
      || error "libtorrent 补丁应用失败：$(basename "$patch_file")"
  done
  cmake -S "$DEPS/libtorrent-src" -B "$DEPS/libtorrent-build" -G 'Unix Makefiles' \
    "${LT_FLAGS[@]}" "-DOPENSSL_ROOT_DIR=$SSL" "-DCMAKE_INSTALL_PREFIX=$LT" \
    > "$DEPS/libtorrent.log" 2>&1 \
    && cmake --build "$DEPS/libtorrent-build" -j"$JOBS" >> "$DEPS/libtorrent.log" 2>&1 \
    && cmake --install "$DEPS/libtorrent-build" >> "$DEPS/libtorrent.log" 2>&1 \
    || error "libtorrent 构建失败，见 $DEPS/libtorrent.log"
  mkdir -p "$DEPS/licenses/"{libtorrent,openssl,boost}
  cp -f "$SRCROOT/ThirdParty/libtorrent/COPYING" "$DEPS/licenses/libtorrent/"
  cp -f "$SRCROOT/ThirdParty/openssl/LICENSE.txt" "$DEPS/licenses/openssl/"
  # Homebrew Boost does not ship the top-level license. libtorrent's aggregate
  # LICENSE includes the unmodified BSL-1.0 text; extract that complete section.
  awk '/^Boost Software License - Version 1.0/ { copy=1 } copy && /^---/ { exit } copy { print }' \
    "$SRCROOT/ThirdParty/libtorrent/LICENSE" > "$DEPS/licenses/boost/LICENSE_1_0.txt"
  [ -s "$DEPS/licenses/boost/LICENSE_1_0.txt" ] || error "找不到 Boost 许可证文本"
  touch "$DEPS/complete"
else
  echo "mulee-torrentd: 静态依赖缓存命中 $KEY"
fi

BIN="$CACHE/bin/mulee-torrentd"
clang++ $PREFIX_FLAGS -std=c++17 -O2 -arch arm64 -mmacosx-version-min=26.0 -Wl,-dead_strip \
  -DBOOST_ASIO_ENABLE_CANCELIO -DBOOST_ASIO_NO_DEPRECATED -DTORRENT_NO_DEPRECATE \
  -DTORRENT_USE_OPENSSL -DTORRENT_USE_LIBCRYPTO -DTORRENT_SSL_PEERS \
  -DOPENSSL_NO_SSL2 -DOPENSSL_NO_SSL3 -DOPENSSL_NO_TLS1 -DOPENSSL_NO_TLS1_1 -DOPENSSL_NO_DTLS1 \
  -I"$LT/include" -I"$SSL/include" -I"$BOOST/include" \
  "$SRCROOT"/Helpers/mulee-torrentd/*.cpp \
  "$LT/lib/libtorrent-rasterbar.a" "$SSL/lib/libssl.a" "$SSL/lib/libcrypto.a" \
  -framework CoreFoundation -framework SystemConfiguration -o "$BIN.tmp"
while IFS= read -r ref; do
  case "$ref" in
    /usr/lib/*|/System/*) ;;
    *) error "辅助进程引用了非系统库：$ref" ;;
  esac
done < <(otool -L "$BIN.tmp" | tail -n +2 | awk '{print $1}')
mv -f "$BIN.tmp" "$BIN"
if [ "$STANDALONE" = 1 ]; then
  echo "mulee-torrentd: $BIN"
  exit 0
fi

: "${TARGET_BUILD_DIR:?需要在 Xcode 构建阶段中运行，或传 --standalone}"
: "${CONTENTS_FOLDER_PATH:?缺少 CONTENTS_FOLDER_PATH}"
CONTENTS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
DEST="$CONTENTS/Helpers/mulee-torrentd"
LICENSES="$CONTENTS/Resources/Licenses"
mkdir -p "$(dirname "$DEST")" "$LICENSES/libtorrent" "$LICENSES/openssl" "$LICENSES/boost"
cp -f "$BIN" "$DEST"
chmod u+w "$DEST"
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
[ -n "$IDENTITY" ] || IDENTITY=-
if [ "$IDENTITY" = - ]; then
  codesign --force --sign - --options runtime "$DEST"
else
  codesign --force --sign "$IDENTITY" --options runtime --timestamp "$DEST"
fi
cp -f "$DEPS/licenses/libtorrent/COPYING" "$LICENSES/libtorrent/"
cp -f "$DEPS/licenses/openssl/LICENSE.txt" "$LICENSES/openssl/"
cp -f "$DEPS/licenses/boost/LICENSE_1_0.txt" "$LICENSES/boost/"
cat >> "$LICENSES/README.txt" <<NOTICE
libtorrent-rasterbar 2.0.15 (BSD-3-Clause): libtorrent/COPYING
  Source: https://github.com/arvidn/libtorrent/tree/$LT_REV
OpenSSL 3.5.9 (Apache-2.0): openssl/LICENSE.txt
  Source: https://github.com/openssl/openssl/tree/$OPENSSL_REV
Boost (BSL-1.0): boost/LICENSE_1_0.txt
  Source: https://www.boost.org/
NOTICE

# 增量构建可能没有后续 Xcode CodeSign；沿用 aria2 的封印修复方式。
APP_BUNDLE="$TARGET_BUILD_DIR/${WRAPPER_NAME:-$(dirname "$CONTENTS_FOLDER_PATH")}"
if [ -d "$APP_BUNDLE" ] && codesign -dv "$APP_BUNDLE" 2>&1 | grep -q 'Sealed Resources' \
  && ! codesign --verify --strict "$APP_BUNDLE" >/dev/null 2>&1; then
  if [ "$IDENTITY" = - ]; then
    codesign --force --sign - --preserve-metadata=entitlements,flags "$APP_BUNDLE"
  else
    codesign --force --sign "$IDENTITY" --timestamp --preserve-metadata=entitlements,flags "$APP_BUNDLE"
  fi
fi
echo "mulee-torrentd: 已打包并签名 $DEST"
