#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
file="${1:?Pass a new tar.gz destination}"
test ! -e "$file"
export COPYFILE_DISABLE=1
tar -czf "$file" --exclude=.DS_Store --exclude='._*' Package.swift ThirdParty/AdobeXMPCore \
  Sources/{FrameReviewMetadata,SlugWire,SlugWorker,SlugServer,CSlugPlatform,CVips} \
  Tests/SlugWorkerTests tools/slug-server tools/qualification/slug-camera-fixtures.py \
  tools/compatibility/fixture-sources.json
shasum -a 256 "$file"
