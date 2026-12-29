#!/bin/bash
# Produce a self-contained local release for the current host.
set -euo pipefail
umask 077
[[ $# == 1 && "$1" == /* && ! -e "$1" ]] || { echo "Pass a new absolute release directory." >&2; exit 64; }
out="$1"
cd "$(dirname "$0")/../.."
stage="$(mktemp -d "${TMPDIR:-/tmp}/slug-build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/release"
case "$(uname -s)" in
  Darwin)
    for product in slug-server slug-server-worker; do
      swift build --manifest-cache none -c release --product "$product" --scratch-path "$stage/build"
      cp "$stage/build/release/$product" "$stage/release/"
    done
    cp tools/slug-server/launch-macos.sh "$stage/release/"
    (cd "$stage/release"; shasum -a 256 slug-server slug-server-worker launch-macos.sh > SHA256SUMS)
    ;;
  Linux)
    # Send only the allowlisted source tree to Docker.
    tools/slug-server/bundle.sh "$stage/source.tar.gz"
    mkdir "$stage/source"
    tar -xzf "$stage/source.tar.gz" -C "$stage/source"
    cd "$stage/source"
    docker build --target host-cli --output "type=local,dest=$stage/release" -f tools/slug-server/Dockerfile .
    docker build --iidfile "$stage/release/image-id" -f tools/slug-server/Dockerfile .
    pin="$(cat "$stage/release/image-id")"
    printf '%s\n' "$pin" > "$stage/release/image-id"
    cp tools/slug-server/launch-linux.sh "$stage/release/"
    (cd "$stage/release"; sha256sum slug-server image-id launch-linux.sh > SHA256SUMS)
    ;;
  *) echo "Use a Mac or Linux host." >&2; exit 1 ;;
esac
"$stage/release/slug-server" --version
mkdir -m 700 "$out"
cp "$stage/release/"* "$out/"
echo "Run \"$out/slug-server\" setup"
