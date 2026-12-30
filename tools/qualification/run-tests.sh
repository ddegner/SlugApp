#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
stage="$(mktemp -d "/private/tmp/Slug-Tests.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
# Keep compiler scratch files, test workspaces and the SwiftPM build together.
export TMPDIR="$stage/"
export SLUG_TEST_ROOT="$stage"
tools/with-build-lock swift test --scratch-path "$stage/Build" --no-parallel "$@"
