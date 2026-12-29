#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
exec python3 -IB tools/slug-server/bundle.py "${1:?Pass a new tar.gz destination}"
