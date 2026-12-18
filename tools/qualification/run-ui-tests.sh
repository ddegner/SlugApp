#!/bin/bash
set -euo pipefail

# Keep the XCTest runner, its working directory and its results out of Documents.
cd "$(dirname "$0")/../.."
stage="$(mktemp -d "${TMPDIR:-/tmp}/Slug-UI.XXXXXXXX")"
trap 'rm -rf "$stage/Source" "$stage/DerivedData"' EXIT
echo "UI test results will be saved in $stage/Tests.xcresult"

rsync -a --exclude=xcuserdata Config Examples SlugApp.xcodeproj Package.swift \
    Sources Tests ThirdParty tools "$stage/Source/"
cd "$stage/Source"
xcodebuild -project SlugApp.xcodeproj -scheme SlugAppUITests \
    -configuration "${CONFIGURATION:-Release}" -destination 'platform=macOS' \
    -derivedDataPath "$stage/DerivedData" -resultBundlePath "$stage/Tests.xcresult" \
    -parallel-testing-enabled NO "$@" test
