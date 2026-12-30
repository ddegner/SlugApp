#!/bin/bash
# Prepare one native host release in a new directory. Never put a publishing
# key in the source tree, image, build context or distribution.
set -euo pipefail
umask 077
[[ $# == 1 && "$1" == /* && ! -e "$1" ]] || { echo "Pass a new absolute release directory." >&2; exit 64; }
out="$1"
cd "$(dirname "$0")/../.."
stage="$(mktemp -d "${TMPDIR:-/tmp}/slug-build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/release"
source_id="$(python3 -IB tools/slug-server/source-id.py | cut -d' ' -f1)"
case "$(uname -s)" in
  Darwin)
    : "${SIGNING_IDENTITY:?Set SIGNING_IDENTITY to the Developer ID Application certificate fingerprint}"
    for product in slug-server slug-server-worker; do
      tools/with-build-lock swift build --manifest-cache none -c release --product "$product" --scratch-path "$stage/build"
      cp "$stage/build/release/$product" "$stage/release/"
    done
    cp tools/slug-server/launch-macos.sh "$stage/release/"
    cd "$stage/release"
    stamp=--timestamp
    if [[ "${SLUG_TIMESTAMP:-}" == none ]]; then stamp=--timestamp=none; fi
    sign_release_file() { codesign --force --sign "$SIGNING_IDENTITY" "$stamp" "$@"; }
    sign_release_file --options runtime --identifier com.degner.slug-server.admin slug-server
    sign_release_file --options runtime --identifier com.degner.slug-server slug-server-worker
    printf '%s\n' "$source_id" > source-id
    shasum -a 256 slug-server slug-server-worker launch-macos.sh source-id > SHA256SUMS
    sign_release_file --detached SHA256SUMS.sig --identifier com.degner.slug-server.manifest SHA256SUMS
    ;;
  Linux)
    [[ "$EUID" != 0 && "$(podman --remote=false info --format '{{.Host.Security.Rootless}}')" == true ]] ||
      { echo "Build with rootless Podman as an ordinary account." >&2; exit 1; }
    tools/slug-server/bundle.sh "$stage/source.tar.gz"
    mkdir "$stage/source"
    tar -xzf "$stage/source.tar.gz" -C "$stage/source"
    cd "$stage/source"
    podman --remote=false build --layers --target host-cli --output "type=local,dest=$stage/release" -f tools/slug-server/Dockerfile .
    podman --remote=false build --layers --iidfile "$stage/id" -f tools/slug-server/Dockerfile .
    pin="$(cat "$stage/id")"
    pin="${pin#sha256:}"
    [[ "$pin" =~ ^[0-9a-f]{64}$ ]]
    podman --remote=false save --format oci-archive --output "$stage/release/worker.oci" "$pin"
    cp tools/slug-server/launch-linux.sh tools/slug-server/slug-library "$stage/release/"
    cd "$stage/release"
    printf 'sha256:%s\n' "$pin" > image-id
    printf '%s\n' "$source_id" > source-id
    sha256sum slug-server worker.oci image-id launch-linux.sh slug-library source-id > SHA256SUMS
    if [[ -n "${SLUG_SIGNING_KEY:-}" ]]; then
      ssh-keygen -Y sign -f "$SLUG_SIGNING_KEY" -n slug-server-release SHA256SUMS
    else
      echo "Unsigned build. Sign SHA256SUMS on the release host before installation." >&2
    fi
    ;;
  *) echo "Use a Mac or Linux host." >&2; exit 1 ;;
esac
./slug-server --version
./slug-server --build
mkdir -m 700 "$out"
cp ./* "$out/"
if [[ -f SHA256SUMS.sig ]]; then echo "Run \"$out/slug-server\" setup"; fi
