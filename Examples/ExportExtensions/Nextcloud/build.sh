#!/bin/sh
# Build outside the source tree. Use a separate loopback-only binary for the test service.
set -eu
cd_path=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
dst=$1
mkdir -p "$dst"
dst=$(CDPATH='' cd -- "$dst" && pwd)
cd "$cd_path"
tmp=$(/usr/bin/mktemp -d)
trap '/bin/rm -f "$tmp/HTTP.o"; /bin/rmdir "$tmp"' EXIT
xcrun clang -O2 -Wall -Werror -c HTTP.c -o "$tmp/HTTP.o"
case "${2:-release}" in
    local-test) set -- -D LOCAL_TEST ;;
    release) set -- -O ;;
    *) exit 2 ;;
esac
xcrun swiftc -swift-version 6 "$@" -import-objc-header HTTP.h "$tmp/HTTP.o" -lcurl \
    Connection.swift WebDAV.swift main.swift -o "$dst/export"
cp extension.json "$dst/extension.json"
