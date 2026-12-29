#!/bin/bash
# Fixed command for an operator-owned, private Slug installation.
set -euo pipefail
umask 077
cd -P "$(dirname "$0")"
[[ $# == 0 && "$SSH_ORIGINAL_COMMAND" == slug-server ]] || exit 64
IFS= read -r root < photo-root
IFS= read -r expected < photo-id
IFS= read -r worker < worker.sha256
[[ "$root" == /* && -d "$root" && ! -L "$root" && "$(cd -P "$root" && pwd)" == "$root" ]]
[[ "$expected" == "$(stat -f '%d:%i' "$root")" ]]
[[ -d receipts && ! -L receipts && "$(stat -f '%u:%Lp' receipts)" == "$(id -u):700" ]]
[[ -f slug-server && ! -L slug-server && "$worker" =~ ^[a-f0-9]{64}$ ]]
[[ "$(shasum -a 256 slug-server)" == "$worker  slug-server" ]]
exec "$PWD/slug-server" "$root" "$expected" "$PWD/receipts"
