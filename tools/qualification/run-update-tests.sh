#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
stage="$(mktemp -d /private/tmp/Slug-Update-Tests.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
export TMPDIR="$stage/"
rsync -a --exclude=xcuserdata Config Examples SlugApp.xcodeproj Package.swift Sources Tests ThirdParty tools "$stage/Source/"
cd "$stage/Source"
python3 -IB tools/qualification/test-publish-release.py

build_product() {
    tools/with-build-lock xcodebuild -project SlugApp.xcodeproj -scheme "$1" -configuration "$2" -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$stage/DerivedData" build > "$stage/$1.log" 2>&1 || {
        tail -80 "$stage/$1.log" >&2
        exit 1
    }
}

build_product SlugApp Release
test ! -e Build/Sparkle
build_product SlugGitHub GitHub
products="$stage/DerivedData/Build/Products"
tools/with-build-lock python3 -IB tools/qualification/check-updates.py "$products/Release/Slug:.app" "$products/GitHub/Slug:.app"
