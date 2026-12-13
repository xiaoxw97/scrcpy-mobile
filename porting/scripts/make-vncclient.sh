#!/bin/bash

set -e;
set -x;

porting_root=$(pwd);
output_dir=$(cd "$output_dir" && pwd);
vncclient_source=$(cd "../external/" && pwd)/libvncserver;

[[ -d "$vncclient_source" ]] || {
  echo "❌ ERROR: Cannot find libvncserver source at $vncclient_source";
  echo "- Please make sure you have executed 'git submodule update --init --recursive' before running this script.";
  exit 1;
}

# Extract target and platform
# shellcheck disable=SC2154
target_name=$(echo "$target" | cut -d: -f1);
platform=$(echo "$target" | cut -d: -f2);

echo "Compiling target $target_name for vncclinet ..";
target_dir="$output_dir/$target_name";
[[ ! -d "$target_dir" ]] && mkdir -pv "$target_dir";
target_dir=$(cd "$target_dir" && pwd);

cd "$vncclient_source" || exit;

[[ -d build ]] && rm -rfv build;
mkdir -pv build;
cd build || exit;

cp -av "$porting_root/cmake/CMakeLists.vncserver.txt" "$vncclient_source/CMakeLists.txt";
# OpenSSL-for-iPhone builds 1.1.1w, whose dh.h pulls in ossl_typ.h (the BIGNUM
# typedef) but not bn.h; upstream crypto_openssl.c calls BN_* for the DH
# handshake without including <openssl/bn.h> and only compiles against OpenSSL
# 3.x, where bn.h comes in transitively. Add the missing include so the file
# builds against 1.1.1w (BSD sed needs a backslash-newline to embed one).
crypto_src="$vncclient_source/common/crypto_openssl.c";
grep -q 'openssl/bn.h' "$crypto_src" || \
  sed -i '' 's|#include <openssl/dh.h>|#include <openssl/dh.h>\
#include <openssl/bn.h>|' "$crypto_src"
# Every optional dependency that CMake discovers from the HOST (Homebrew) is
# unusable for iOS: the found dylibs/headers end up compiled into
# libvncclient.a and the app link fails with undefined _gcry_*/_jpeg_*/
# _lzo1x_* symbols (the Xcode project only links -lssl/-lcrypto alongside it).
# Disable all optional deps: lzo falls back to the bundled minilzo and crypto
# falls back to the OpenSSL backend below.
# Point the OpenSSL discovery at the iOS static libs built by the
# `openssl` porting target (porting/libs/<target>/libssl.a, headers in
# porting/libs/include) so TLS keeps working and matches the libs the
# VNCClient framework target actually links.
cmake -DCMAKE_BUILD_TYPE=Debug .. -DCMAKE_TOOLCHAIN_FILE="$porting_root/../ios-cmake/ios.toolchain.cmake" \
  -DPLATFORM="$platform" -DWITH_OPENSSL=ON -DWITH_GNUTLS=OFF \
  -DWITH_GCRYPT=OFF -DWITH_JPEG=OFF -DWITH_LZO=OFF -DWITH_PNG=OFF \
  -DWITH_SDL=OFF -DWITH_GTK=OFF -DWITH_LIBSSH2=OFF -DWITH_SYSTEMD=OFF \
  -DWITH_FFMPEG=OFF -DWITH_SASL=OFF -DWITH_EXAMPLES=OFF -DWITH_TESTS=OFF \
  -DOPENSSL_INCLUDE_DIR="$porting_root/libs/include" \
  -DOPENSSL_SSL_LIBRARY="$target_dir/libssl.a" \
  -DOPENSSL_CRYPTO_LIBRARY="$target_dir/libcrypto.a";

cmake --build . --target vncclient;

cp -av rfb "$output_dir/include/";
cp -av "$vncclient_source/rfb" "$output_dir/include/";
cp -av libvncclient.a "$target_dir/";

echo "✅ Done.";