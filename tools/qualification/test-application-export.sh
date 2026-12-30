#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
stage="$(mktemp -d "${TMPDIR:-/tmp}/FrameReview-App-Export.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/FR Test Receiver.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleName</key><string>FR Test Receiver</string>
    <key>CFBundleIdentifier</key><string>org.framereview.qa.receiver</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleExecutable</key><string>Receiver</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleDocumentTypes</key><array><dict>
        <key>CFBundleTypeName</key><string>JPEG Image</string>
        <key>CFBundleTypeRole</key><string>Viewer</string>
        <key>LSHandlerRank</key><string>None</string>
        <key>LSItemContentTypes</key><array><string>public.jpeg</string></array>
    </dict></array>
</dict></plist>
PLIST
tools/with-build-lock swiftc -swift-version 6 tools/qualification/ExportTestReceiver.swift -o "$app/Contents/MacOS/Receiver"
codesign --force --sign - "$app"
export FRAME_REVIEW_QA_RECEIVER="$app"
tools/qualification/run-tests.sh --filter 'ExportV2Tests/localApplicationKeyHandoff'
