#!/bin/bash
# Build the package only on the release Mac. No share, login or daemon is created.
set -euo pipefail
umask 077
[[ $# == 2 && -d "$1" && "$2" == /*.pkg && ! -e "$2" ]] || {
  echo "Pass the signed host release directory and a new absolute .pkg path." >&2; exit 64
}
: "${INSTALLER_IDENTITY:?Specify a Developer ID Installer certificate for team Q26G342EEL}"
: "${NOTARY_PROFILE:?Specify the notarytool keychain profile}"
release="$(cd -P "$1" && pwd)"
output="$2"
stage="$(mktemp -d "${TMPDIR:-/tmp}/slug-package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -m 755 "$stage/payload"
cd "$(dirname "$0")/../.."
python3 -IB - "$release" <<'PY'
import runpy, sys
from pathlib import Path
runpy.run_path("tools/publish-release.py")["verify_mac_server"](Path(sys.argv[1]))
PY
for program in slug-server slug-server-worker launch-macos.sh; do
  install -m 755 "$release/$program" "$stage/payload/$program"
done
for data in SHA256SUMS SHA256SUMS.sig source-id; do
  install -m 644 "$release/$data" "$stage/payload/$data"
done
pkgbuild --root "$stage/payload" --ownership recommended --install-location /usr/local/lib/slug-server \
  --identifier com.degner.slug-server.pkg --version "$(python3 -IB tools/slug-server/release.py)" \
  --sign "$INSTALLER_IDENTITY" --timestamp "$stage/Slug-Server.pkg"
pkgutil --check-signature "$stage/Slug-Server.pkg" | grep -E 'Developer ID Installer: .+ \(Q26G342EEL\)' >/dev/null
xcrun notarytool submit "$stage/Slug-Server.pkg" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$stage/Slug-Server.pkg"
xcrun stapler validate "$stage/Slug-Server.pkg"
spctl --assess --type install --verbose "$stage/Slug-Server.pkg"
cp "$stage/Slug-Server.pkg" "$output"
