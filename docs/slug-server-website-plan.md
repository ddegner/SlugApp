# Slug: Server website plan

**Proposal for review.** All customer-facing text below is draft copy. The [shared setup command](slug-server-release-plan.md#2-build-one-command-line-interface-for-both-hosts) is available from source for installation, pairing and updates. The signed Mac installer, Mac window and prebuilt Linux image are planned. Publish each instruction only after it works with the released software.

## Proposed description

> **Slug: Server**
>
> Open your studio archive from your laptop. Slug: Server sends previews as you browse and saves your ratings and captions with the photographs. Download just the files you need for editing or delivery.

## Keep the existing site simple

Use the existing [Slug: website](https://ddegner.github.io/slug/) and its separate [GitHub Pages repository](https://github.com/ddegner/slug). Add **Slug: Server** beside Support and Privacy Policy on the home page. Keep the main Slug: download prominent. Match the typography, colors, spacing, button and narrow text column already in use.

Create three static HTML pages. Keep connection instructions in one place and link both setup guides back to them. Use relative links so every path works under `/slug/`.

| Page in `ddegner/slug` | Visitor’s question | Main action |
| --- | --- | --- |
| `server/index.html` | Do I need to install anything? | Connect to a server or choose the computer that holds the archive. |
| `server/mac/index.html` | How do I share a folder on my Mac? | **Download Slug: Server for Mac** |
| `server/linux/index.html` | How do I set up a Linux archive? | **Get the Linux setup files** |

## 1. Slug: Server

**Proposed path**  `/slug/server/`

Start with the description above. Put this choice directly underneath it.

> **Someone already shared a folder with you?** You only need Slug: on your Mac. [Connect to a server](#connect).
>
> **Setting up your own archive?** Install Slug: Server on the computer that holds the photographs.
>
> **Set up on a Mac** · **Set up on Linux**

> Mac and Linux offer the same command-line setup. On a Mac, you can also use the Slug: Server window. You can close it when you’re done.

Show one real Contact Sheet screenshot with **Remote** expanded, a folder selected and a photograph’s caption visible. Use approved sample photographs and fictional folder names. Remove account details, addresses, location data and identifying paths. Make the screenshot readable at laptop width. Give it descriptive alt text.

### Connect

Give this section the stable HTML ID `connect`. Point the app’s **How to set up Slug: Server** help link to the overview. Point **Connect to a server** links on the website to `/slug/server/#connect`.

> 1. Click **+** beside **Remote** in Slug: or choose **File → Add Server Folder…**.
> 2. Choose your server. If it’s already paired, skip to step 4.
> 3. For a new server, choose **New Slug Server…**, paste the connection details and verify the host key with the owner. Click **Create Client Key**, then **Copy Client Public Key**. Give that public key to the owner to approve this Mac.
> 4. Click **Browse**, choose a folder and click **Add Folder**.

End with three short answers. Explain that browsing requires a live connection, one Mac at a time can edit a share, and viewing at 100%, printing or exporting can transfer originals. Link to the [photographer’s guide](https://github.com/ddegner/SlugApp/blob/main/docs/slug-server.md) for the full workflow once it matches the release.

### Which version do I need?

> Match the first two numbers. Slug: 0.2.7 works with Slug: Server 0.2.0. If you move to Slug: 0.3, update the server and the other Macs that use it to 0.3 as well.

Use the released versions in this example. Beside each Mac and Linux download, show a short line such as **Works with Slug: 0.2.x** and a link to earlier releases. Publish that claim only after the patch compatibility checks pass.

## 2. Set up Slug: Server on a Mac

**Proposed path**  `/slug/server/mac/`

> **Install this on the Mac that holds your photographs.** If someone has already shared a folder with you, follow the connection instructions instead.
>
> **Download Slug: Server for Mac**
>
> Apple silicon · macOS 27 or later · APFS storage for editing

Put the verified installer version and links to release notes and checksum beneath the button. One package includes both interfaces. Lead with the window for photographers, then offer the Terminal instructions.

1. Open **Slug-Server.pkg** and install **Slug: Server**.
2. Open **Slug: Server**, click **Share Folder…** and choose a folder with a few test copies. The account serving the folder needs to own the files it edits.
3. Follow the [Remote Login instructions](https://support.apple.com/guide/mac-help/allow-a-remote-computer-to-access-your-mac-mchlp1066/mac) for the chosen account. Click **Pair a Mac…**. Give the photographer the connection details, check their public key and approve that Mac.
4. Follow **Connect to a server** on the other Mac. Open a preview, caption a test copy, reconnect and Undo. Once verified, share the intended folder and check its access. You can close the setup app.

> **Prefer Terminal?** After installing the package, run `slug-server setup`. You can switch between Terminal and the window at any time. Both show the same shared folders and paired Macs.

End with short sections for **Update**, **Remove a Mac** and **If a drive is missing**. Link to [Which version do I need?](#which-version-do-i-need) and explain that patch updates can be installed separately. Show where to check for server updates, finish active work and check an interrupted save. Removing a sidebar shortcut leaves server access in place. Include one screenshot of the setup window only if it clarifies a step.

## 3. Set up Slug: Server on Linux

**Proposed path**  `/slug/server/linux/`

> **For the person who manages the archive.** You’ll need Docker, SSH, a regular user account and a folder on a supported Btrfs or ext4 volume.
>
> **Get the Linux setup files**

List only architectures tested for the release. Link to [Which version do I need?](#which-version-do-i-need), the versioned setup bundle, its checksum and the published image digest. Link both platform pages to one tested command reference for the release. Keep platform prerequisites on their own pages.

1. Verify the download and install the command-line tool on the archive computer.
2. Run `slug-server setup`. Follow the prompts to check Docker and SSH, prepare the worker and share a folder of test copies.
3. Approve the photographer’s public key. Follow **Connect to a server** on their Mac to test a preview, caption, reconnect and Undo.
4. Configure the real share. Link to the administrator guide for shared ownership, updates, rollback and removal.

## Publish in order

1. **Review the copy and build a local preview.** Keep the existing main-app link working. Connect the three new pages, home page, [Support](https://ddegner.github.io/slug/support/) and [Privacy Policy](https://ddegner.github.io/slug/privacy/) with ordinary links. Add a short Support section for connection, permission and update problems. Ask for app and server versions and the error text. Remind people to remove private paths, keys and client information.
2. **Explain where the files go.** Update Privacy to describe the chosen host, cached previews and temporary originals on the client, edits and recovery records on the host, and any update requests the released manager actually makes. Make clear who controls access. Verify these statements against the shipping builds.
3. **Check the release before adding a download button.** Use explicit, published release URLs and instructions pinned to that release. Verify anonymous downloads, checksums, installer signature and notarization, and the Linux image digest. For a new minor release, verify both server downloads and their version labels before the app reaches users. Keep the website useful without JavaScript, sign-in or tracking.
4. **Test with two people.** One manages the archive. The other only needs to connect. Follow the terminal steps on Mac and Linux. On the Mac, repeat setup in the window and check that the same share appears in Terminal. Check keyboard focus, zoom, phone width, contrast, alt text, relative links and the in-app help link. Confirm the connecting photographer never downloads the server by mistake.
5. **After approval to publish**, repeat the checks on the public Pages URLs in a fresh session, including the original Slug: download. Keep the previous working links available for rollback. For later releases, update only the affected host page and its tested release details.
