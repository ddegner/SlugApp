#!/bin/bash
set -euo pipefail

# Keep the XCTest runner, its working directory and its results out of Documents.
cd "$(dirname "$0")/../.."
runID="$(uuidgen)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/Slug-UI.XXXXXXXX")"
finderFolder=""
cleanup() {
    rm -rf "$stage"
    if [[ -n "$finderFolder" ]]; then rm -rf "$finderFolder"; fi
    # The runner and host have separate sandboxes. A killed process skips teardown.
    for bundle in com.degner.framereview.uitesthost com.degner.framereview.uitests.xctrunner; do
        rm -rf "$HOME/Library/Containers/$bundle/Data/tmp/Slug-UI-$runID"
    done
}
trap cleanup EXIT
export TMPDIR="$stage/"
export TEST_RUNNER_SLUG_UI_RUN="$runID"
result="${SLUG_UI_RESULT_BUNDLE:-$stage/Tests.xcresult}"
if [[ "$result" != /* ]]; then result="$PWD/$result"; fi

# The sandboxed UI runner can read a Finder drag source on the second volume but cannot create it.
if [[ -n "${TEST_RUNNER_FRAME_REVIEW_TEST_BACKUP_VOLUME:-}" ]]; then
    finderFolder="$(mktemp -d "$TEST_RUNNER_FRAME_REVIEW_TEST_BACKUP_VOLUME/Slug-Finder.XXXXXXXX")"
    export TEST_RUNNER_FRAME_REVIEW_UI_FINDER_FILE="$finderFolder/Assignment-$(uuidgen).txt"
    printf 'Finder file contents' > "$TEST_RUNNER_FRAME_REVIEW_UI_FINDER_FILE"
fi

rsync -a --exclude=xcuserdata Config Examples SlugApp.xcodeproj Package.swift \
    Sources Tests ThirdParty tools "$stage/Source/"
cd "$stage/Source"
tools/with-build-lock xcodebuild -project SlugApp.xcodeproj -scheme SlugAppUITests \
    -configuration "${CONFIGURATION:-Release}" -destination 'platform=macOS' \
    -derivedDataPath "$stage/DerivedData" -resultBundlePath "$result" \
    -parallel-testing-enabled NO "$@" test
