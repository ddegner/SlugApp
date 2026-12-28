#!/bin/bash
# Forced command. Provision this file and the identity file in a private installation directory.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
[[ "$SSH_ORIGINAL_COMMAND" == slug-server ]] || exit 64
# Only the operator's fixed launch command can opt a share in.
shared=0
if (( $# )); then
  [[ $# == 1 && "$1" == --shared-archive ]] || exit 64
  shared=1
fi
IFS= read -r root < photo-root
IFS= read -r expected < photo-id
IFS= read -r image < image-id
[[ "$root" == /* && -d "$root" && ! -L "$root" && "$(realpath "$root")" == "$root" ]]
[[ "$expected" == "$(stat -c '%d:%i' "$root")" && "$image" =~ ^sha256:[a-f0-9]{64}$ ]]
[[ -d receipts && ! -L receipts && "$(stat -c '%u:%a' receipts)" == "$(id -u):700" ]]
exec /usr/bin/docker run --rm -i --pull=never --network=none --read-only \
  --env "SLUG_SHARED_ARCHIVE=$shared" \
  --cap-drop ALL --security-opt no-new-privileges --user "$(id -u):$(id -g)" \
  --memory 3g --pids-limit 64 --cpus 4 --tmpfs /tmp:rw,nosuid,nodev,noexec,size=128m \
  --mount "type=bind,source=$root,target=/Photos,bind-recursive=disabled" \
  --mount "type=bind,source=$PWD/receipts,target=/receipts,bind-recursive=disabled" \
  "$image" /Photos "$expected" /receipts
