#!/bin/bash
set -euo pipefail

# Keep the XCTest runner, its working directory and its results out of Documents.
cd "$(dirname "$0")/../.."
stage="$(mktemp -d "${TMPDIR:-/tmp}/Slug-UI.XXXXXXXX")"
finderFolder=""
cleanup() {
    rm -rf "$stage/Source" "$stage/DerivedData"
    if [[ -n "$finderFolder" ]]; then rm -rf "$finderFolder"; fi
}
trap cleanup EXIT
echo "UI test results will be saved in $stage/Tests.xcresult"

# The sandboxed UI runner can read a Finder drag source on the second volume but cannot create it.
if [[ -n "${TEST_RUNNER_FRAME_REVIEW_TEST_BACKUP_VOLUME:-}" ]]; then
    finderFolder="$(mktemp -d "$TEST_RUNNER_FRAME_REVIEW_TEST_BACKUP_VOLUME/Slug-Finder.XXXXXXXX")"
    export TEST_RUNNER_FRAME_REVIEW_UI_FINDER_FILE="$finderFolder/Assignment-$(uuidgen).txt"
    printf 'Finder file contents' > "$TEST_RUNNER_FRAME_REVIEW_UI_FINDER_FILE"
fi

rsync -a --exclude=xcuserdata Config Examples SlugApp.xcodeproj Package.swift \
    Sources Tests ThirdParty tools "$stage/Source/"
cd "$stage/Source"
xcodebuild -project SlugApp.xcodeproj -scheme SlugAppUITests \
    -configuration "${CONFIGURATION:-Release}" -destination 'platform=macOS' \
    -derivedDataPath "$stage/DerivedData" -resultBundlePath "$stage/Tests.xcresult" \
    -parallel-testing-enabled NO "$@" test
