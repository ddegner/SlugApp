# SFTP for Slug:

1. Select photos in Slug: and press **⌘E**. Choose **… → Open Plugins Folder…**. Install the **SFTP** folder with `extension.json` and `export` together inside it.
2. Choose **… → Reload Plugins**, select **SFTP** and press Return for setup. To add another destination, choose **+ → SFTP**. Enter the server hostname and optional port, SSH username, and the **SSH host key (SHA256)** fingerprint supplied by the server administrator.
3. Set **Remote folder** to an existing folder or use `.` for the login folder. **Subfolder** can create one child folder and accepts patterns such as `{folder}`.
4. Leave **SSH key path** blank for a password login, or enter a private key path such as `~/.ssh/id_ed25519`. The first export asks for the password or key passphrase and can remember it in Keychain.

Use **Window → Log** and open the export's **Photo Results** to see what was confirmed and which files need attention. **Copy Full Log** copies the report. The uploader checks for duplicate filenames, sends each file under a temporary name, then verifies its final size. **Stop** interrupts the current transfer and attempts to remove its temporary file. Check the remote destination before exporting anything the log reports as unconfirmed.

To connect ahead of the first export or update a saved credential, run the installed helper in Terminal. Use the same server, username and fingerprint as the preset. For key login, add the private key path as the last argument.

```sh
"$HOME/Library/Application Scripts/com.degner.framereview/Frame Review Exporters/SFTP/export" \
  --connect sftp.example.org editor SHA256:FINGERPRINT
```

After sign-in succeeds, enter `y` to remember the credential in Keychain.

## Build from source

On an Apple silicon Mac with macOS Command Line Tools, install the Homebrew `libssh2` and `openssl@3` formulae. From the repository root, run `Examples/ExportExtensions/SFTP/build.sh Build/SFTP`. The built package includes its transport libraries and licenses. Set `SFTP_SIGN_IDENTITY` to a stable code-signing identity for Keychain access across distributed updates.
