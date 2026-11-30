#!/bin/sh
set -eu

archive="$1"
build="$2"
root="$build/LibRaw-0.22.3"

expected=789f3c33466210a1a0907f747a97c715d21bbf4af712f257fcbbd90111b227e4
actual=$(/usr/bin/shasum -a 256 "$archive" | /usr/bin/cut -d ' ' -f 1)
if [ "$actual" != "$expected" ]; then
    printf '%s\n' 'error: The bundled LibRaw source archive does not match the pinned SHA-256.' >&2
    exit 1
fi

/bin/mkdir -p "$build"
/bin/rm -rf "$root"
/usr/bin/tar -xzf "$archive" -C "$build"
cd "$root"
/bin/mkdir -p object lib

/usr/bin/make -f Makefile.dist -j 4 lib/libraw.a \
    CC="$(/usr/bin/xcrun --find clang)" CXX="$(/usr/bin/xcrun --find clang++)" \
    CFLAGS="-O2 -std=c++17 -I. -w -arch $ARCHS -isysroot $SDKROOT -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -DUSE_ZLIB -DUSE_X3FTOOLS -DLIBRAW_X3F_ALLOC_LIMIT_MB=64 -DLIBRAW_MAX_THUMBNAIL_MB=16"
