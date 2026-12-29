#!/bin/bash
# Fixed command for an operator-owned, private Slug installation.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
cd -P "$(dirname "$0")" || exit 64
[[ "$SSH_ORIGINAL_COMMAND" == slug-server ]] || exit 64
unset SLUG_CLIENT_ID
if (( $# )); then
  [[ $# == 2 && "$1" == --client && "$2" =~ ^[A-F0-9-]{36}$ ]] || exit 64
  export SLUG_CLIENT_ID="$2"
fi
[[ ! -e disabled ]] || exit 64
IFS= read -r root < photo-root || exit 64
IFS= read -r expected < photo-id || exit 64
IFS= read -r worker < worker.sha256 || exit 64
[[ "$root" == /* && -d "$root" && ! -L "$root" && "$(cd -P "$root" && pwd)" == "$root" ]] || exit 64
[[ -d receipts && ! -L receipts && "$(stat -f '%u:%Lp' receipts)" == "$(id -u):700" ]] || exit 64
[[ -f slug-server && ! -L slug-server && "$worker" =~ ^[a-f0-9]{64}$ ]] || exit 64
[[ "$(shasum -a 256 slug-server)" == "$worker  slug-server" ]] || exit 64
exec "$PWD/slug-server" "$root" "$expected" "$PWD/receipts"
