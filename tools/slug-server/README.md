# Install Slug Server

Starting with 0.2.0, match the first two version numbers. Slug 0.2.0 and Slug Server 0.2.7 work together. Update 0.1.x hosts and their Macs together for the transition. Check the downloaded archives against their published SHA-256 checksums. Extract the server archive into a new private directory. Run `shasum -a 256 -c SHA256SUMS` there (or `sha256sum -c SHA256SUMS` on Linux). Check the build, source fingerprint and qualified Linux image ID in `release.json`. The worker starts on demand over SSH. It needs no listening service.

## Prepare one share

Use a dedicated ordinary SSH account. Start with disposable photographs. Set `PHOTO_ROOT` to the canonical absolute path of the approved folder on the mounted volume. Set `INSTALL` to the full path of a **new** private folder outside the photographs. Its parent must exist. Use paths without symbolic links.

### Set up from a trusted source tree

Run the same command on the computer that holds the photos. Use the full checkout and Swift 6.4 on an Apple silicon Mac with APFS. On Linux with ext4 or Btrfs, use the checkout or extracted Linux source bundle, Python 3 and Docker with BuildKit. The Linux build produces a host command with the Swift runtime linked in and a local worker image. Keep that image available. The serving account must be able to run Docker. Both systems need OpenSSH and an Ed25519 host key.

Enable SSH separately for the intended account. On macOS, use Remote Login. Setup leaves system settings, file ownership and existing SSH access in place. Use a separate installation for each archive and a single installation for all Macs using that archive.

~~~sh
RELEASE="$HOME/slug-release-0.2.0"
tools/slug-server/build.sh "$RELEASE"
"$RELEASE/slug-server" setup
~~~

Choose a new release directory. Use only a trusted build. The included checksums detect damaged or mixed files. They cannot authenticate the source. This is a local build, separate from the signed worker archive described below.

Enter the photo folder and the private installation path. Setup records the folder identity, stages the verified programs and starts the installed worker once to confirm the folder, version and writer availability. It leaves the private receipts in place when repeated. A replaced or missing folder needs inspection. Setup will never silently accept its replacement.

Give the photographer the host, account and verified host public key. Use `--host` to display the address the Mac can reach and `--host-key /path/to/host.pub` if the host uses a different Ed25519 key. On the Mac, choose **File → Add Server Folder… → New Slug Server… → Create Client Key**. Verify the host fingerprint independently. Paste only the Mac’s public key into setup, confirm its fingerprint with the photographer and approve the named folder. Then choose **Browse** on the Mac. Press Return at the public key prompt to pair later.

### Manage the share

For unattended setup, use the same paths described above and a verified public key. Use `--no-pair` in place of the pairing options to install without granting access. To separate the steps, run `share --root "$PHOTO_ROOT" --install "$INSTALL"` followed by `install --install "$INSTALL"` from the release directory.

~~~sh
"$RELEASE/slug-server" setup --root "$PHOTO_ROOT" --install "$INSTALL" --name "Studio Mac" --key "$HOME/Studio.pub"
ADMIN="$INSTALL/bin/slug-server"
"$ADMIN" status --install "$INSTALL"
"$ADMIN" check --install "$INSTALL"
"$ADMIN" pair --install "$INSTALL" --name "Laptop"
~~~

- **Status** shows the approved folder, local permissions, CLI version, recovery record usage and managed clients. The connection time comes from each Mac’s last accepted greeting. **Check** also runs the actual launcher and worker locally. Verify the network and SSH login with Browse from the Mac.
- **Pair** adds a restricted command to the serving account’s `~/.ssh/authorized_keys`. Use `--authorized-keys` for a different account-owned file named `authorized_keys` in a private directory. The first pairing records its location. Use a separate client key per share. Repeating an identical pairing leaves the entry unchanged. Linux owners can opt in to `--shared-archive` per key after the ownership checks below.
- **Revoke** one Mac with `"$ADMIN" revoke --install "$INSTALL" --fingerprint "$FINGERPRINT"`. Copy the full SHA256 fingerprint from status. The worker finishes its current request and refuses the next one. Idle sessions expire after one minute. Other Macs keep their access.
- **Unshare** with `"$ADMIN" unshare --install "$INSTALL"` to disable the launcher and remove all managed entries for this installation, even with the photo disk disconnected. Photos and recovery records stay in place. Run `share` with the original paths to enable it again, then pair the Macs you want. Review any manual SSH entries separately.
- **Update** with `"$NEXT_RELEASE/slug-server" update --install "$INSTALL" --from "$NEXT_RELEASE"` after resolving unfinished jobs and closing sessions. Keep the prior release and Linux image. An active managed session, a writer or an interrupted save blocks replacement. If the new launcher fails its local check, the installer restores the previous software. Reconnect from a Mac and test Undo on a disposable edit.

### Manual alternative for the signed worker archive

If the host CLI is unavailable, create the same files manually. Run this step and the matching platform’s `stat` command only for a **new** share.

~~~sh
umask 077
mkdir -m 700 "$INSTALL"
mkdir -m 700 "$INSTALL/receipts"
printf '%s\n' "$PHOTO_ROOT" > "$INSTALL/photo-root"
case "$(uname -s)" in
    Darwin) stat -f '%d:%i' "$PHOTO_ROOT" > "$INSTALL/photo-id" ;;
    Linux)  stat -c '%d:%i' "$PHOTO_ROOT" > "$INSTALL/photo-id" ;;
esac
~~~

### macOS on Apple silicon

Use APFS. Check the Developer ID signature before copying the worker. Verify that the worker’s full version and build match its own release manifest. In the archive and private installation, `slug-server` is the signed worker built with `--product slug-server-worker`. Only the administration command in a source build goes in `bin/slug-server`.

~~~sh
umask 077
codesign --verify --strict --verbose slug-server
./slug-server --version
./slug-server --build
cp slug-server launch-macos.sh "$INSTALL/"
shasum -a 256 slug-server | awk '{print $1}' > "$INSTALL/worker.sha256"
~~~

### Linux with Docker

Use Btrfs or ext4. Set `SOURCE` to the absolute path of the extracted source tree. If needed, extract `linux-source.tar.gz` into an empty directory first. Compare the source fingerprint with the release. The Dockerfile pins the Swift base by digest. A local rebuild can produce a different image ID, including after package updates. Qualify that image on the target filesystem and pin **its own** ID. Never substitute the ID of a different build. Keep the previous image available for rollback.

~~~sh
umask 077
cp launch-linux.sh "$INSTALL/"
cd "$SOURCE"
python3 -IB tools/slug-server/source-id.py
docker build --target builder -f tools/slug-server/Dockerfile -t slug-worker-check .
docker build -f tools/slug-server/Dockerfile -t slug-worker .
docker image inspect --format '{{.Id}}' slug-worker > "$INSTALL/image-id"
docker run --rm --network=none "$(cat "$INSTALL/image-id")" --version
docker run --rm --network=none "$(cat "$INSTALL/image-id")" --build
~~~

Run the builder's /usr/local/bin/slug-tests as the service UID with a private writable disposable directory mounted for TMPDIR and SLUG_TEST_ROOT. Mount the four camera fixtures read-only. Set FRAME_REVIEW_TEST_SONY_ARW, FRAME_REVIEW_TEST_NIKON_NEF, FRAME_REVIEW_TEST_CANON_RAW_EOS_R and FRAME_REVIEW_TEST_DNG to their container paths. Check that the camera tests ran. Test shared ownership with tools/slug-server/check-shared-archive.py before choosing the Linux launcher's optional --shared-archive mode. The default keeps edits owner-only.

## Pair and verify a manual installation

Give the photographer the SSH host, account and independently verified Ed25519 host public key. In Slug choose File → Add Server Folder… → New Slug Server… and Create Client Key. Obtain only the client's public key. Append a separate restricted line for that key to the account's authorized_keys. Replace the example path, launcher and key. Use launch-macos.sh for a Mac. Do not give clients a shell or access to Docker.

~~~text
restrict,command="\"/absolute path/to/launch-linux.sh\"" ssh-ed25519 REPLACE_WITH_CLIENT_PUBLIC_KEY
~~~

Browse the test folder. Check previews and make a caption, disconnect, reconnect, Undo and check the saved bytes. Open a second connection and verify read-only access until the first writer exits. Check that different patches work together and that a different minor version is refused before browsing. After checking the actual photo volume, give the real share its own installation, root identity and private receipts. To withdraw access, remove only that client's authorized_keys line and close its existing session. Removing a sidebar shortcut leaves authorization in place.

## Update or roll back a manual installation

1. Let uploads, saves and Undo finish. Resolve interrupted operations using the matching worker. Close every session. Keep the old app, launcher, executable and checksum or Docker ID together. Keep a protected backup of the share and private records.
2. Stage and verify each new component first. A patch can update either side independently. With sessions closed, replace only the launcher and worker with checksum or local image ID. Preserve the root paths, directory identities, receipts, hidden recovery folders and restricted keys. For a new minor release, coordinate updates with all the client Macs. Recheck a disposable folder before reopening the share.
3. If qualification fails, close sessions and return to the previously verified app and server pair. Never roll back over unresolved changes. An older worker may be unable to interpret a .progress record. Retain the newer worker to resolve it. Do not overwrite newer files with an old copy of receipts or photos.

To check retained storage, run `python3 -IB storage-report.py "$PHOTO_ROOT" "$INSTALL/receipts"` when the share is quiet. It reports apparent file bytes under private receipts, unfinished jobs, parked Undo copies, folder staging and Trash. Hard links and snapshots can change physical usage. It skips symbolic links and other devices. It never reclaims space. Preserve unfinished records and recovery files with the corresponding photographs.
