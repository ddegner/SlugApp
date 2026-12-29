# Install Slug Server

Use the Slug app and worker from the same release. Check the downloaded archives against their published SHA-256 checksums. Extract the server archive into a new private directory. Run `shasum -a 256 -c SHA256SUMS` there (or `sha256sum -c SHA256SUMS` on Linux). Check the build, source fingerprint and qualified Linux image ID in `release.json`. The worker starts on demand over SSH. It needs no listening service.

## Prepare one share

Choose a dedicated ordinary SSH account, a private installation directory outside the photographs and a separate directory of disposable test photographs for the first check. Set PHOTO_ROOT to the canonical absolute path of the approved folder on the mounted volume. Set INSTALL to the canonical path of a **new** private directory for this share. From the extracted server archive run the following commands.

~~~sh
umask 077
mkdir -m 700 "$INSTALL"
mkdir -m 700 "$INSTALL/receipts"
printf '%s\n' "$PHOTO_ROOT" > "$INSTALL/photo-root"
~~~

### macOS on Apple silicon

Use APFS. Check the Developer ID signature before copying the worker. Verify that the build printed below matches the release.

~~~sh
codesign --verify --strict --verbose slug-server
./slug-server --build
cp slug-server launch-macos.sh "$INSTALL/"
stat -f '%d:%i' "$PHOTO_ROOT" > "$INSTALL/photo-id"
shasum -a 256 slug-server | awk '{print $1}' > "$INSTALL/worker.sha256"
~~~

### Linux with Docker

Use Btrfs or ext4. Extract the sources into an empty directory. Compare the source fingerprint with the release. The Dockerfile pins the Swift base by digest. A local rebuild can produce a different image ID, including after package updates. Qualify that image on the target filesystem and pin **its own** ID. Never substitute the ID of a different build. Keep the previous image available for rollback.

~~~sh
mkdir source
tar -xzf linux-source.tar.gz -C source
cp launch-linux.sh "$INSTALL/"
stat -c '%d:%i' "$PHOTO_ROOT" > "$INSTALL/photo-id"
cd source
python3 -IB tools/slug-server/source-id.py
docker build --target builder -f tools/slug-server/Dockerfile -t slug-worker-check .
docker build -f tools/slug-server/Dockerfile -t slug-worker .
docker image inspect --format '{{.Id}}' slug-worker > "$INSTALL/image-id"
docker run --rm --network=none "$(cat "$INSTALL/image-id")" --build
~~~

Run the builder's /usr/local/bin/slug-tests as the service UID with a private writable disposable directory mounted for TMPDIR and SLUG_TEST_ROOT. Mount the four camera fixtures read-only. Set FRAME_REVIEW_TEST_SONY_ARW, FRAME_REVIEW_TEST_NIKON_NEF, FRAME_REVIEW_TEST_CANON_RAW_EOS_R and FRAME_REVIEW_TEST_DNG to their container paths. Check that the camera tests ran. Test shared ownership with tools/slug-server/check-shared-archive.py before choosing the Linux launcher's optional --shared-archive mode. The default keeps edits owner-only.

## Pair and verify

Give the photographer the SSH host, account and independently verified Ed25519 host public key. In Slug choose File → Add Server Folder… → New Slug Server… and Create Client Key. Obtain only the client's public key. Append a separate restricted line for that key to the account's authorized_keys. Replace the example path, launcher and key. Use launch-macos.sh for a Mac. Do not give clients a shell or access to Docker.

~~~text
restrict,command="\"/absolute path/to/launch-linux.sh\"" ssh-ed25519 REPLACE_WITH_CLIENT_PUBLIC_KEY
~~~

Browse the test folder. Check previews and make a caption, disconnect, reconnect, Undo and check the saved bytes. Open a second connection and verify read-only access until the first writer exits. Verify that a wrong build is refused. After checking the actual photo volume, give the real share its own installation, root identity and private receipts. To withdraw access, remove only that client's authorized_keys line and close its existing session. Removing a sidebar shortcut leaves authorization in place.

## Update or roll back

1. Let uploads, saves and Undo finish. Resolve interrupted operations using the matching worker. Close every session. Keep the old app, launcher, executable and checksum or Docker ID together. Keep a protected backup of the share and private records.
2. Stage and verify both new components first. With sessions closed, replace only the launcher and worker with checksum or local image ID. Preserve the root paths, directory identities, receipts, hidden recovery folders and restricted keys. Update the client Macs together. Recheck a disposable folder before reopening the share.
3. If qualification fails, close sessions and return both components to the previous matched build. Never roll back over unresolved changes. An older worker may be unable to interpret a .progress record. Retain the newer worker to resolve it. Do not overwrite newer files with an old copy of receipts or photos.

To check retained storage, run `python3 -IB storage-report.py "$PHOTO_ROOT" "$INSTALL/receipts"` when the share is quiet. It reports apparent file bytes under private receipts, unfinished jobs, parked Undo copies, folder staging and Trash. Hard links and snapshots can change physical usage. It skips symbolic links and other devices. It never reclaims space. Preserve unfinished records and recovery files with the corresponding photographs.
