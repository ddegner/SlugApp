#!/bin/sh
set -eu

source=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
destination=$1
case "${2:-release}" in
    release) set -- -O ;;
    local-test) set -- -D LOCAL_TEST ;;
    *) exit 2 ;;
esac

if [ -z "${SFTP_LIBSSH2_PREFIX:-}" ]; then
    SFTP_LIBSSH2_PREFIX=$(brew --prefix libssh2)
fi
if [ -z "${SFTP_OPENSSL_PREFIX:-}" ]; then
    SFTP_OPENSSL_PREFIX=$(brew --prefix openssl@3)
fi
ssh_archive="$SFTP_LIBSSH2_PREFIX/lib/libssh2.a"
crypto_archive="$SFTP_OPENSSL_PREFIX/lib/libcrypto.a"
if [ ! -f "$ssh_archive" ] || [ ! -f "$crypto_archive" ]; then
    echo "Install the libssh2 and openssl@3 build dependencies before building SFTP." >&2
    exit 1
fi

mkdir -p "$destination"
destination=$(CDPATH='' cd -- "$destination" && pwd)
cd "$source"
# Link the transport and crypto libraries into the helper. The recipient's Mac
# needs neither Homebrew nor a separately installed SSH client.
xcrun swiftc -target "$(uname -m)-apple-macosx27.0" -swift-version 6 "$@" -import-objc-header SSH.h \
    -Xcc "-I$SFTP_LIBSSH2_PREFIX/include" Credentials.swift SFTP.swift main.swift \
    "$ssh_archive" "$crypto_archive" -lz -o "$destination/export"
/usr/bin/codesign --force --sign "${SFTP_SIGN_IDENTITY:--}" --identifier org.framereview.sftp "$destination/export"
cp extension.json README.md "$destination/"
mkdir -p "$destination/Licenses"
cp "$SFTP_LIBSSH2_PREFIX/COPYING" "$destination/Licenses/libssh2.txt"
cp "$SFTP_OPENSSL_PREFIX/LICENSE.txt" "$destination/Licenses/OpenSSL.txt"
