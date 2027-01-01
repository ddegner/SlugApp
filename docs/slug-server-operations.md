# Operating Slug Server

Start with the [one-page setup guide](../tools/slug-server/README.md). All administration happens on the host. SSH starts workers on demand. Each worker can access its approved folder and private state.

## Verify a Mac download

In the folder with `Slug-Server.pkg`, use the system tools before opening the installer.

~~~sh
pkgutil --check-signature Slug-Server.pkg
spctl --assess --type install --verbose Slug-Server.pkg
~~~

Look for a trusted Developer ID Installer certificate with team ID `Q26G342EEL` and an accepted, notarized package. Stop if verification fails or the team differs. Keep Gatekeeper enabled. See [Apple’s distribution guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution).

## Verify a Linux download

Use the native architecture archive from the release. The command needs glibc, libstdc++, libexpat, OpenSSH and rootless Podman with crun. Use a system with filesystem UUID support and cgroup v2 resource limits. Test `podman info --format '{{.Host.Security.Rootless}}'` as the serving account. It must say `true`.

Get the publisher’s Ed25519 **release** public key from the maintainer over an independent trusted channel. Confirm its fingerprint. This is separate from the SSH host key and the Mac’s client key. If the release key cannot be verified, stop. In `~/.config/slug-server/allowed_signers` put one line beginning `slug-server ssh-ed25519 ` followed by the verified key body. Own the file and make it mode 600. Keep it outside the download. Never accept a replacement signer from an update.

Extract the archive into a new owner-only directory. From that directory run both checks before the first execution.

~~~sh
ssh-keygen -Y verify -f "$HOME/.config/slug-server/allowed_signers" \
  -I slug-server -n slug-server-release -s SHA256SUMS.sig < SHA256SUMS &&
sha256sum --check --strict SHA256SUMS
~~~

Expect a good signature for `slug-server` and an OK for each file including `slug-server`, `launch-linux.sh`, `worker.oci` and `image-id`. Setup verifies the signed manifest again, loads the image and checks its platform and full ID. The worker never contacts a registry. See [OpenSSH signature verification](https://man.openbsd.org/ssh-keygen) and [Podman’s user namespace and bind options](https://docs.podman.io/en/latest/markdown/podman-run.1.html). Rootless mode avoids giving the serving account [root-level Docker access](https://docs.docker.com/engine/install/linux-postinstall/).

## Linux libraries

Use [multi-drive setup](../tools/slug-server/README.md#share-multiple-linux-drives) to give a Mac one verified root and one key for several volumes. Name only the intended drives. The host never adds a newly attached disk on its own. Registering a whole drive exposes all its ordinary folders, including non-photo folders. Hidden Slug data, symbolic links and nested mounts keep the usual worker protections. Each drive keeps its own volume identifier, writer lock, Trash and receipts under the same installation. Back up the complete library directory as well as the photos.

Use `$LIB/server` as the installation path for pair, revoke, status and unshare. Use `$LIB` for library commands. To migrate existing shares, finish pending work, save recovery state and disconnect every client. Retire the old launch commands before allowing access to the same folders through the library. Preserve the former roots and journals together for recovery. Confirm the new library identity and update saved shortcuts. Never copy old receipts into a new root.

With automatic updates enabled, the user timer checks the stable GitHub release daily and retries a busy library about every 15 minutes. An open connection, a writer or an unfinished save defers installation. The advisory supplies a version hint. The host verifies the signed manifest, the exact files, the build and the native worker image. Only increasing builds on the same major and minor line can install automatically. A larger upgrade requires coordinating the Mac apps first. Use `systemctl --user list-timers 'slug-library-*'` and `journalctl --user -u 'slug-library-*'` to check the timer and its last decision.

For a manual check and compatible update, run `"$ADMIN" library update --install "$LIB"`. For a larger upgrade, coordinate the Mac apps first. Finish jobs, check backups and recovery, disconnect clients and pause the timer if enabled. Run the following commands on Linux as the serving account. Set `TOOL` to the trusted `slug-library` tool from the verified release. A bootstrap installation may have a CLI that predates `library`.

Set `CURRENT` and `TARGET` to the approved version and build joined by a hyphen, such as `0.5.0-87`. Use the absolute path to the unpacked release for `RELEASE`. Obtain `SOURCE_ID` independently from the qualified checkout with `python3 -IB tools/slug-server/source-id.py | cut -d' ' -f1`. Save the current release's source ID as `PREVIOUS_SOURCE_ID` for rollback.

~~~sh
upgrade=("$TOOL" update --install "$LIB" --from "$RELEASE"
         --current "$CURRENT" --target "$TARGET" --source-id "$SOURCE_ID")
"${upgrade[@]}" --check-only
~~~

Review the current and target builds and retained rollback path. Proceed only after a successful preflight. Activation repeats these checks under the library lock.

~~~sh
"${upgrade[@]}"
"$TOOL" check --install "$LIB"
~~~

Verify a paired Mac can reconnect, browse each drive and open a preview. Re-enable the timer only when the coordinated versions work together. If verification fails during activation, the tool tries to restore the previous software and checks each drive. If recovery cannot be verified, leave the timer off and inspect the reported recovery paths before trying again.

To reverse a completed upgrade after disconnecting the Macs, use the retained signed release and its original source ID. Keep the same shell variables from the upgrade. Add `--check-only` for a preflight.

~~~sh
"$TOOL" update --install "$LIB" --from "$LIB/releases/$CURRENT" --rollback \
  --current "$TARGET" --target "$CURRENT" --source-id "$PREVIOUS_SOURCE_ID"
~~~

The release switch preserves volume registrations, grants, photographs and receipts. It cannot reverse edits made with the newer software. Check recovery compatibility before rolling back across release series.

## Manual installation

For separate approval and installation steps, use the CLI in the verified release. Set `RELEASE` to its absolute directory, `PHOTO_ROOT` to the chosen folder of copies and `INSTALL` to a new private path outside the photos. On a Mac use `RELEASE=/usr/local/lib/slug-server` after installing the package. On Linux verify the extracted release first. Run each step as the ordinary serving account.

~~~sh
"$RELEASE/slug-server" share --root "$PHOTO_ROOT" --install "$INSTALL"
"$RELEASE/slug-server" install --install "$INSTALL" --from "$RELEASE"
"$INSTALL/bin/slug-server" check --install "$INSTALL"
"$INSTALL/bin/slug-server" pair --install "$INSTALL" --name "Field Mac"
~~~

Confirm the reported folder ID and worker version. Follow [Pair a Mac](../tools/slug-server/README.md#pair-a-mac) and test a disposable edit over SSH. Let the host command create the identity and restricted authorization. Handwritten device numbers and key lines cannot provide the same checks or managed revocation.

## Manage a share

Set `INSTALL` to the private installation path and `ADMIN="$INSTALL/bin/slug-server"`. On Mac the package places a verified copy of the release in `/usr/local/lib/slug-server`. It creates no shares or login accounts. Save the prior installer before replacing it.

~~~sh
"$ADMIN" status --install "$INSTALL"
"$ADMIN" check --install "$INSTALL"
"$ADMIN" pair --install "$INSTALL" --host photos.example.org --port 2222 --name "Field Mac"
"$ADMIN" revoke --install "$INSTALL" --name "Field Mac"
~~~

Run only the command you need. **Status** checks the public GitHub release advisory over HTTPS. Use `--offline` to skip the request. An unavailable advisory leaves the update state unknown. **Check** reports a local greeting, separate from the photographer’s network test. Inspect any reported shell keys and other login methods with the administrator. A clean report cannot rule out passwords, alternate key files or account policies. Keep an independent administrative way back in.

**Pair** prompts for a client key. For unattended setup, use `--root`, `--install` and `--no-pair` or a verified `--key FILE.pub` and `--name`. Use `--host-key FILE.pub` for a different host public key. `--authorized-keys PATH` selects an owner-controlled file named `authorized_keys` in a private directory. The first pairing records that path. Give independent shares separate keys. **Revoke** accepts one unique exact name or `--fingerprint SHA256:…` from status. A current request can finish. The grant blocks subsequent requests. Check for any other access the person or computer has.

**Unshare** with `"$ADMIN" unshare --install "$INSTALL"` to disable the share and withdraw all managed grants, even with the disk disconnected. Keep the installation, photos and recovery records. Use `share --root PATH --install "$INSTALL"` to enable the same folder again and pair the desired Macs. For older manual installations review the exact authorized key lines and close their sessions separately.

## Changing from device numbers

Before moving from 0.2 or earlier to 0.3, settle outstanding saves with the original app and worker, restore anything needed from Server Trash, and close all connections. Back up the complete installation and photos together. Verify the mounted disk independently. Disable the earlier share and keep its original installation for recovery. Install 0.3 in a new private directory and pair the updated Macs. Remove obsolete shortcuts and grants only after verifying the new connection.

An old device number and inode cannot prove the volume UUID. Slug refuses to reinterpret those records or repin a replacement at the same path. Old Undo and Trash records stay with the old installation. If the old disk already has a different number or recovery is unresolved, preserve the originals and receipts and resolve the mismatch before enabling another writer. Never run two installations against the same photos at once.

On 0.3, reconnect the same volume at the same path. Its device number can change. A different volume, a different Btrfs subvolume or a replaced folder requires investigation. Keep clones with duplicated volume UUIDs separate.

## Security updates

The [Linux worker](../tools/slug-server/Dockerfile) builds a checksum-pinned libheif. Enable its FFmpeg decoder for verified Sony HIF images and retain libde265 and AOM. Check that the runtime loads the pinned library and its matching libavcodec dependency. The worker uses the library directly and needs no FFmpeg executable. Recheck the official release digest, native tests and Sony HIF color and rotation when updating it. Worker stdout carries private photo replies. Disable Podman log capture for that container while keeping its SSH pipes available.

The [Linux workflow](../.github/workflows/slug-server-linux.yml) schedules both architectures for a rebuild every Monday. The maintainer can also start a rebuild immediately for a security fix. Review Swift base image digests, Ubuntu advisories, libvips, LibRaw, HEIF and other decoder updates weekly and whenever an advisory affects the image. Refresh both pinned bases as needed. Rebuild from fresh package indexes, qualify on both architectures, increment the patch and build for a compatible fix, sign, and publish the affected versions and remediation in the release notes. A CI artifact is unsigned until the maintainer signs it. Release instructions are in [development](development.md#publish-a-github-release).

For a single-folder installation, check `status` regularly and after an advisory. Updates are explicit. Back up receipts and photos, keep the previous signed package or Linux archive and image, resolve unfinished jobs and disconnect every Mac. Verify the new download as above. For compatible patches run the installed command with the unpacked release path.

~~~sh
"$ADMIN" update --install "$INSTALL" --from "$NEXT_RELEASE"
"$ADMIN" check --install "$INSTALL"
~~~

Check the new version, open a preview over SSH and undo a disposable caption. An activation failure attempts to restore the previous programs. If recovery files are reported, keep them and inspect the installation before continuing. To roll back a compatible patch use the same update command with the previous verified release. Keep the Mac app and worker on the same major and minor release. Changing either number can require a separate migration.

## Trash and recovery

Use **Server Trash** in Slug to restore the intended batch. The host retains original files in hidden `.slug-trash-<job>` folders and keeps matching `.trash` records. Include them in backups together with receipts, parked Undo copies and unfinished jobs. When the share is quiet, `python3 -IB tools/slug-server/storage-report.py "$PHOTO_ROOT" "$INSTALL/receipts"` in the source bundle reports apparent usage without modifying anything. A receipt can describe a partial or interrupted move. Age and a hidden filename cannot establish that every photo can be discarded. Slug does not automatically empty Trash or expose permanent deletion to a paired client.
