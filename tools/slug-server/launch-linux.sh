#!/bin/bash
# Forced command. Provision this file and the identity file in a private installation directory.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
cd -P "$(dirname "$0")" || exit 64
[[ "$SSH_ORIGINAL_COMMAND" == slug-server ]] || exit 64
# Only the operator's fixed launch command can opt a share in.
shared=0
if (( $# )); then
  if [[ "$1" == --shared-archive ]]; then shared=1; shift; fi
fi
client=()
if (( $# )); then
  [[ $# == 2 && "$1" == --client && "$2" =~ ^[A-F0-9-]{36}$ ]] || exit 64
  client=(--env "SLUG_CLIENT_ID=$2")
fi
[[ ! -e disabled ]] || exit 64
IFS= read -r root < photo-root || exit 64
IFS= read -r expected < photo-id || exit 64
IFS= read -r image < image-id || exit 64
[[ "$root" == /* && -d "$root" && ! -L "$root" && "$(realpath "$root")" == "$root" ]] || exit 64
[[ "$image" =~ ^sha256:[a-f0-9]{64}$ ]] || exit 64
[[ -d receipts && ! -L receipts && "$(stat -c '%u:%a' receipts)" == "$(id -u):700" ]] || exit 64
# A client key can never select a daemon, image, mount or UID.
[[ "$EUID" != 0 && "$(/usr/bin/podman --remote=false info --format '{{.Host.Security.Rootless}}')" == true ]] || exit 64
# The installed CLI passes one private descriptor to this worker. Manual
# worker-only installations retain the in-container permission checks.
launcher=(/usr/bin/podman)
access=()
if [[ -x ./bin/slug-server ]]; then
  launcher=(./bin/slug-server --launch-podman)
  access=(--preserve-fds=1 --env SLUG_HOST_ACL=1)
fi
exec "${launcher[@]}" --remote=false run "${access[@]}" --rm -i --log-driver=none --pull=never --network=none --read-only \
  --userns=keep-id --group-add keep-groups \
  --env "SLUG_SHARED_ARCHIVE=$shared" "${client[@]}" \
  --cap-drop ALL --security-opt no-new-privileges --user "$(id -u):$(id -g)" \
  --memory 3g --pids-limit 64 --cpus 4 --tmpfs /tmp:rw,nosuid,nodev,noexec,size=128m \
  --mount "type=bind,source=$root,target=/Photos,bind-nonrecursive" \
  --mount "type=bind,source=$PWD/receipts,target=/receipts,bind-nonrecursive" \
  "${image#sha256:}" /Photos "$expected" /receipts
