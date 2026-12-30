# Set up Slug Server safely

Use the same first two version numbers on both computers. For an existing 0.2 share, read [Changing from device numbers](../../docs/slug-server-operations.md#changing-from-device-numbers) before upgrading.

## Prepare one share

1. **Back up the archive** and try restoring a file. Include hidden folders and the private receipts in future backups. Begin with a folder of copies.
2. **Use a private network or VPN.** Leave the router’s public SSH port closed. Allow key-only SSH for a separate ordinary account where possible. Check that your own administrative login still works before changing login settings. Each Mac gets its own restricted key.
3. **Protect the Mac with FileVault.** Slug keeps its client key without a passphrase in the app’s private storage. Anyone who can read it can use that Mac’s grant.

## Install on the computer with the photos

Choose the matching version from [Slug releases](https://github.com/ddegner/SlugApp/releases). If the signed package for your computer is missing, wait for the packaged release.

**Mac** (Apple silicon, APFS) — [Check the package signature and notarization](../../docs/slug-server-operations.md#verify-a-mac-download), then open `Slug-Server.pkg`. Enable Remote Login for the serving account. Run `/usr/local/lib/slug-server/slug-server setup --name "Studio Mac"` as that account.

**Linux** (ext4 or Btrfs) — Use rootless Podman with crun, subordinate user and group IDs, OpenSSH, and a working user session. Keep the account out of the Docker group. Extract the signed release for `amd64` or `arm64` in a new private folder. [Verify the signing key and files](../../docs/slug-server-operations.md#verify-a-linux-download) **before running the program**. Run `./slug-server setup --name "Studio Mac"` from that folder. Setup loads the included image locally.

Enter the full photo folder path, then a new private installation folder outside it. Use one installation per share. Add `--host ADDRESS --port 2222` if the Mac needs a different address or SSH port. IPv6 works. Setup leaves SSH and firewall settings alone.

## Share multiple Linux drives

Use a verified Linux release that includes `slug-library`, Python 3.9 or later, curl and a systemd user session. One pairing grants access to every ordinary folder on the registered drives. Use a new private path outside the archive. From the verified release directory, run

~~~sh
LIB="$HOME/SlugLibrary"
./slug-server library setup --install "$LIB" --from "$PWD" \
  --drive "Originals=/srv/originals" --drive "Recent work=/srv/recent"
ADMIN="$LIB/server/bin/slug-server"
"$ADMIN" library check --install "$LIB"
"$ADMIN" pair --install "$LIB/server" --name "Studio Mac"
"$ADMIN" library automatic --install "$LIB" on
~~~

Pair once per Mac. Add `/` to the sidebar for all drives. Add a later drive while disconnected with `"$ADMIN" library add-drive --install "$LIB" --drive "Older work=/srv/older"`. Already paired Macs get access to it. Mount each registered drive at its original path. The worker verifies the volume and folder identity before use. A missing or replaced drive reports offline when opened. Other drives remain available.

The last command opts into [automatic patch updates](../../docs/slug-server-operations.md#linux-libraries). Use `off` to disable them. Keep the systemd user manager running between logins if this server must update unattended.

## Pair a Mac

1. Copy the whole `slug-server-v1` line. On the Mac choose **File → Add Server Folder… → New Slug Server… → Paste Server Details**. Compare the host fingerprint with the owner over a trusted channel.
2. Click **Create Client Key**, then **Copy Client Public Key**. Paste that line back into setup. Confirm the Mac’s fingerprint and folder. Keep the private key on the Mac.
3. Click **Browse**, add the folder and open a preview. Save a caption on a copy and undo it. A local check can pass even if SSH cannot read an external drive. On a Mac check Remote Login’s **Allow full disk access for remote users** setting and limit who can log in.

## Manage the share

Use `bin/slug-server` inside the private installation. Run `status --install PATH` for paired Macs and updates or `check --install PATH` to test the local worker and review SSH warnings. For a lost Mac, immediately run `revoke --install PATH --name "Studio Mac"`. **Forget Server** in Add Server Folder clears local access and caches. Only revocation withdraws access on the host.

See [updates, recovery and removal](../../docs/slug-server-operations.md) and the [photographer’s guide](../../docs/slug-server.md).
