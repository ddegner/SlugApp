import Foundation
import SlugServerAdmin
import SlugWire
#if os(Linux)
import CSlugBuild

// Only the local forced-command launcher constructs this argument vector.
if CommandLine.arguments.dropFirst().first == "--launch-podman" {
    exit(slug_launch_podman(CommandLine.unsafeArgv.advanced(by: 1)))
}
if CommandLine.arguments.dropFirst().first == "library" {
    let tool = Process()
    tool.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("slug-library")
    tool.arguments = Array(CommandLine.arguments.dropFirst(2))
    do {
        try tool.run()
        tool.waitUntilExit()
        exit(tool.terminationStatus)
    } catch {
        FileHandle.standardError.write(Data("Install the Linux library tool from the verified release.\n".utf8))
        exit(1)
    }
}
#endif

let help = """
Slug: Server \(ServerShare.version) (build \(ServerShare.build))

  slug-server setup [--root PATH] [--install PATH] [--from RELEASE] [pairing options]
  slug-server share --root PATH --install PATH
  slug-server install --install PATH [--root PATH] [--from RELEASE]
  slug-server pair --install PATH [pairing options]
  slug-server status --install PATH [--offline]
  slug-server check --install PATH
  slug-server revoke --install PATH (--name NAME | --fingerprint SHA256:...)
  slug-server unshare --install PATH
  slug-server update --install PATH --from RELEASE
  slug-server --version | --build | --help

Setup installs from the release beside this program and prompts for missing
paths. Pair now, or press Return to pair later. For unattended setup use
--no-pair or pass --key with an Ed25519 public key or its .pub file.
Pairing options include --name NAME, --host HOST, --port PORT, --host-key FILE.pub,
--authorized-keys PATH and, on Linux, --shared-archive for this client.
On Linux, use slug-server library --help to serve several drives as one
library. Unshare keeps photos, settings and recovery records.
"""

func prompt(_ message: String) -> String {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    return readLine() ?? ""
}

func publicKey(_ input: String) throws -> ClientKey {
    if input.hasSuffix(".pub"), !input.hasPrefix("ssh-ed25519 ") {
        return try ClientKey(String(contentsOfFile: input, encoding: .utf8))
    }
    return try ClientKey(input)
}

func show(_ check: ServerCheck) {
    print("Verified worker \(check.version) (build \(check.build))")
    print("Local worker check    \(check.writable ? "Writer available" : "Read only")")
}

func run(_ arguments: [String]) throws {
    guard let command = arguments.first, !["--help", "-h"].contains(command) else { print(help); return }
    if arguments == ["--version"] { print("Slug: Server \(ServerShare.version)"); return }
    if arguments == ["--build"] { print(ServerShare.build); return }

    let pairing = ["--key", "--name", "--authorized-keys", "--host", "--port", "--host-key", "--shared-archive"]
    let allowed: [String]
    switch command {
    case "setup": allowed = ["--root", "--from", "--no-pair"] + pairing
    case "share": allowed = ["--root"]
    case "install": allowed = ["--root", "--from"]
    case "update": allowed = ["--from"]
    case "pair": allowed = pairing
    case "status": allowed = ["--offline"]
    case "check", "unshare": allowed = []
    case "revoke": allowed = ["--fingerprint", "--name"]
    default: throw ShareError("Unknown command. Run slug-server --help.")
    }
    var options = [String: String]()
    var remaining = arguments.dropFirst().makeIterator()
    while let key = remaining.next() {
        guard key == "--install" || allowed.contains(key), options[key] == nil else {
            throw ShareError("Unexpected or repeated option \(key). Run slug-server --help.")
        }
        if ["--no-pair", "--shared-archive", "--offline"].contains(key) { options[key] = "yes"; continue }
        guard let value = remaining.next(), !value.hasPrefix("--"), !value.isEmpty else {
            throw ShareError("Supply a value for \(key).")
        }
        options[key] = value
    }
    if options["--no-pair"] != nil, pairing.contains(where: { options[$0] != nil }) {
        throw ShareError("Remove --no-pair to use pairing options.")
    }
    func required(_ flag: String, _ question: String) throws -> String {
        if let value = options[flag] { return value }
        if command == "setup" {
            let input = prompt(question)
            if !input.isEmpty { return input }
        }
        throw ShareError("Supply \(flag) for \(command).")
    }

    guard let port = Int(options["--port"] ?? "22"), (1...65535).contains(port) else {
        throw ShareError("Use a numeric SSH port from 1 to 65535.")
    }
    let photos = try command == "setup" || command == "share"
        ? required("--root", "Which photo folder should this account share? Enter its full path.") : options["--root"]
    let path = try required("--install", "Where should the private installation go? Enter a separate folder path.")
    if command == "revoke" || command == "unshare" {
        let access = try ServerPairing(installation: path)
        let count: Int
        if command == "unshare" { count = try access.unshare() }
        else if let name = options["--name"], options["--fingerprint"] == nil { count = try access.revoke(name: name) }
        else if let hash = options["--fingerprint"], options["--name"] == nil { count = try access.revoke(fingerprint: hash) }
        else { throw ShareError("Choose one Mac by --name or --fingerprint.") }
        print("Removed \(count) managed authorization(s). Photographs and recovery records were preserved.")
        if command == "unshare" { print("Share disabled.") }
        return
    }

    let share = try photos.map { try ServerShare.setup(photos: $0, installation: path) }
        ?? ServerShare.status(installation: path)
    print("Photo folder          \(share.photos)")
    print("Folder ID             \(share.identity)")
    print("Private installation  \(share.installation)")
    print("Folder access         \(share.canWriteFolder ? "Read and write" : "Read only") for this account")
    if command == "share" {
        try share.enable()
        print("Share settings verified. Use install for a new share, then pair each Mac.")
        return
    }
    let access = try ServerPairing(installation: path, authorizedKeys: options["--authorized-keys"])
    if command == "status" {
        print("Host CLI              \(ServerShare.version) (build \(ServerShare.build))")
        print("Launcher              \(access.disabled ? "Disabled" : share.installed ? "Installed" : "Missing")")
        if options["--offline"] == nil { print("Updates               \(ServerShare.updateStatus())") }
        let storage = try share.recoveryStorage()
        print("Recovery              \(storage.records) records, \(storage.bytes) bytes, \(storage.unfinished) in progress")
    }
    if ["check", "status"].contains(command) {
        if command == "check" {
            for warning in try access.accountWarnings() { print("Check access          \(warning)") }
            show(try share.check())
        }
        let clients = try access.clients()
        print("Paired Macs           \(clients.count) managed, \(clients.filter(\.connected).count) connected")
        for client in clients {
            let last = client.lastConnection.map { "Last connection \($0.ISO8601Format())" } ?? "No SSH greeting yet"
            let mode = client.sharedArchive ? "Shared archive" : "Owner only"
            print("  \(client.name)  \(client.key.fingerprint)  \(mode)  \(client.connected ? "Connected" : last)")
        }
        return
    }
    guard !access.disabled else { throw ShareError("This share is disabled. Use share to enable it first.") }
    let verified: ServerCheck
    if command == "pair" || (command == "setup" && share.installed && options["--from"] == nil) {
        verified = try share.check()
    } else {
        let adjacent = Bundle.main.executableURL?.deletingLastPathComponent().path
        guard let folder = options["--from"] ?? (command == "update" ? nil : adjacent) else {
            throw ShareError("Supply --from with the verified release directory.")
        }
        verified = try share.install(from: folder, updating: command == "update")
        print("Installed command     \(share.installation)/bin/slug-server")
    }
    show(verified)
    guard command == "pair" || (command == "setup" && options["--no-pair"] == nil) else { return }

    let address = options["--host"] ?? ProcessInfo.processInfo.hostName
    print("SSH host              \(address)")
    print("SSH port              \(port)")
    print("SSH account           \(NSUserName())")
    let hostFile = options["--host-key"] ?? "/etc/ssh/ssh_host_ed25519_key.pub"
    if options["--host-key"] != nil || FileManager.default.isReadableFile(atPath: hostFile) {
        let host = try publicKey(hostFile)
        print("Host public key       \(host.publicKey)")
        print("Host fingerprint      \(host.fingerprint)")
        let invite = try ServerInvitation(host: address, user: NSUserName(), hostKey: host.publicKey, port: port, root: share.identity)
        print("Copy this whole line into Add Server Folder on the Mac:")
        print(invite.line)
    } else {
        print("Obtain the host’s verified Ed25519 public key from its administrator.")
    }
    let raw = options["--key"] ?? prompt("In Slug, create a client key. Paste only the Mac’s public key here, or press Return to pair later.")
    guard !raw.isEmpty else {
        if command == "pair" { throw ShareError("No public key supplied. No access was granted.") }
        print("No client added. Run pair when the Mac is ready.")
        return
    }
    let key = try publicKey(raw)
    print("Mac fingerprint       \(key.fingerprint)")
    let name = options["--name"] ?? "Mac " + String(key.fingerprint.suffix(8))
    if options["--key"] == nil {
        guard prompt("Verify this fingerprint with the photographer. Allow \(name) to access \(share.photos)? Type yes to pair.").lowercased() == "yes"
        else { throw ShareError("No access was granted.") }
    }
    let added = try access.pair(key, name: name, verified: verified, sharedArchive: options["--shared-archive"] != nil)
    print(added ? "Paired \(name). Use Browse in Slug to verify the SSH connection." : "\(name) is already paired.")
}

signal(SIGPIPE, SIG_IGN)
do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
