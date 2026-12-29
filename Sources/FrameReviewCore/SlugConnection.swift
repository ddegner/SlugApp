import Foundation
import CryptoKit
@_exported import SlugWire

/// Credentials belong to this Mac's sandbox. Pin the administrator-supplied host key before first use.
public struct SlugProfile: Codable, Sendable, Hashable, Identifiable {
    // The original pairing stays in place. Additional pairings get independent
    // client keys and known_hosts files, even for two accounts on one host.
    public private(set) var profileID: UUID?
    public var id: String { profileID?.uuidString ?? "primary" }
    private var sshPort: Int?
    var approvedRoot: String?
    public var port: Int { sshPort ?? 22 }
    public var displayName: String { port == 22 ? host.prefix(1).uppercased() + host.dropFirst() : hostPattern }
    private var hostPattern: String { port == 22 ? host : "[\(host)]:\(port)" }
    private var knownHost: String { "\(hostPattern) ssh-ed25519 \(hostKey)\n" }
    var base: URL { Self.base(for: profileID) }
    public static var pairedHost: String? { try? load().host }
    public let host: String
    public let user: String
    public let hostKey: String
    public var namespace: String {
        SHA256.hash(data: Data("\(user)@\(hostPattern)/\(hostKey)\(approvedRoot.map { "/" + $0 } ?? "")".utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SlugServer", isDirectory: true)
    }

    static func base(for id: UUID?, in root: URL = directory) -> URL {
        guard let id else { return root }
        return root.appending(path: "Accounts").appending(path: id.uuidString)
    }

    public static func accounts() -> [Self] { accounts(in: directory) }

    static func accounts(in root: URL) -> [Self] {
        var result = [Self]()
        if let first = try? load(in: root) { result.append(first) }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Accounts").path)) ?? []
        for id in entries.sorted().compactMap(UUID.init(uuidString:)) {
            if let item = try? load(id: id, in: root) { result.append(item) }
        }
        return result
    }

    public func label(among accounts: [Self]) -> String {
        let title = "\(displayName)  ·  \(user)"
        let similar = accounts.filter { $0.id != id && $0.displayName == displayName && $0.user == user }
        guard !similar.isEmpty else { return title }
        // One SSH login can serve several separately pinned folders. Use the
        // same folder ID as setup when a host and account alone are ambiguous.
        let folder = approvedRoot ?? "Manual pairing"
        let sameFolder = similar.contains { $0.approvedRoot == approvedRoot }
        return title + "  ·  " + folder + (sameFolder ? "  ·  " + Self.fingerprint(hostKey).suffix(8) : "")
    }

    public static func fingerprint(_ key: String) -> String {
        guard let body = ServerInvitation.keyBody(key), let bytes = Data(base64Encoded: body) else { return "" }
        return "SHA256:" + Data(SHA256.hash(data: bytes)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    public func publicKey() throws -> String {
        try String(contentsOf: base.appending(path: "identity.pub"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(_ server: ServerInvitation) -> Bool {
        host == server.host && user == server.user && hostKey == server.hostKey &&
            port == server.port && approvedRoot == server.root
    }

    static func load(id: UUID? = nil, in root: URL = directory) throws -> Self {
        let directory = base(for: id, in: root)
        let url = directory.appendingPathComponent("profile.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RemoteError("No server is paired with this Mac. Pair it with a trusted server before connecting.")
        }
        var profile = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        profile.profileID = id
        let server = try ServerInvitation(host: profile.host, user: profile.user, hostKey: profile.hostKey,
                                          port: profile.port, root: profile.approvedRoot)
        guard profile.matches(server) else { throw RemoteError("Invalid server profile.") }
        let known = try String(contentsOf: directory.appendingPathComponent("known_hosts"), encoding: .utf8)
        guard known == profile.knownHost else { throw RemoteError("Changed host key.") }
        return profile
    }

    public static func prepare(_ invitation: ServerInvitation) async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            if let account = accounts().first(where: { $0.matches(invitation) }) { return account }
            return try create(invitation, id: UUID(), in: directory)
        }.value
    }

    static func create(_ server: ServerInvitation, id: UUID?, in root: URL) throws -> Self {
        let directory = base(for: id, in: root)
        let manager = FileManager.default
        if manager.fileExists(atPath: directory.appending(path: "profile.json").path) {
            let current = try load(id: id, in: root)
            guard current.matches(server) else {
                throw RemoteError("A different server is already configured.")
            }
            return current
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        p.arguments = ["-q", "-t", "ed25519", "-C", "slug-server-client", "-N", "", "-f",
                       directory.appending(path: "identity").path]
        p.standardInput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw RemoteError("Slug could not create a client key.") }
        let profile = Self(profileID: id, sshPort: server.port == 22 ? nil : server.port, approvedRoot: server.root,
                           host: server.host, user: server.user, hostKey: server.hostKey)
        try Data(profile.knownHost.utf8).write(to: directory.appending(path: "known_hosts"), options: .withoutOverwriting)
        try JSONEncoder().encode(profile).write(to: directory.appending(path: "profile.json"), options: .withoutOverwriting)
        return try load(id: id, in: root)
    }

    public func forgetCredentials() throws { try forgetCredentials(in: Self.directory) }

    func forgetCredentials(in root: URL) throws {
        // The original account shares its parent with Accounts. Never remove a directory tree.
        let folder = Self.base(for: profileID, in: root)
        guard folder.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path +
                (profileID.map { "/Accounts/" + $0.uuidString } ?? ""),
              try Self.load(id: profileID, in: root) == self else { throw RemoteError("The pairing changed. Reopen the server list.") }
        let fd = open(folder.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteError("Cannot open the private server account folder.") }
        defer { close(fd) }
        for name in ["identity", "identity.pub", "known_hosts", "profile.json"] {
            guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else {
                throw RemoteError("Cannot remove \(name) from this Mac. Check the account folder permissions.")
            }
        }
        if profileID != nil { _ = rmdir(folder.path) }
    }

    /// Setup runs inside the signed app, under the same sandbox as the Contact Sheet.
    static func greeting(from transport: any SlugConnection) throws -> RemoteHello {
        do {
            switch try transport.request(.hello(version: SlugWire.version)) {
            case .hello(let hello):
                try SlugWire.checkVersion(app: SlugWire.version, server: hello.version)
                return hello
            case .failure(let reason): throw RemoteError(reason)
            default: throw RemoteError("Expected a Slug Server greeting.")
            }
        } catch is DecodingError {
            throw RemoteError("Cannot read the Slug Server version. Check the server release.")
        }
    }

    public static func handleSetup(_ arguments: [String]) {
        guard let flag = arguments.dropFirst().first, ["--slug-pair", "--slug-check"].contains(flag) else { return }
        do {
            if flag == "--slug-pair", arguments.count == 5 {
                let server = try ServerInvitation(host: arguments[2], user: arguments[3], hostKey: arguments[4])
                let account = try create(server, id: nil, in: directory)
                print(try account.publicKey())
            } else if flag == "--slug-check", arguments.count == 2 {
                let transport = try SlugTransport(profile: load())
                defer { transport.close() }
                let hello = try greeting(from: transport)
                guard case .folder(let root) = try transport.request(.list(path: [], known: nil))
                else { throw RemoteError("Incompatible server.") }
                print("Slug Server \(hello.version) (\(hello.build)) connected. \(hello.name) \(hello.root), writable \(hello.writable), \(root.photos.count) photographs.")
                if let photo = root.photos.first {
                    guard case .previews(let images) = try transport.request(.previews(ids: [photo.id], size: 384)),
                          images[photo.id] != nil else { throw RemoteError("Preview unavailable.") }
                    print("First thumbnail received.")
                }
            } else { throw RemoteError("Expected host, account and verified ED25519 host key.") }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}

/// Each send reserves exactly one reply on the same ordered pipe.
protocol SlugConnection {
    func send(_ command: RemoteCommand) throws -> FileHandle
    func close()
}

extension SlugConnection {
    func request(_ command: RemoteCommand) throws -> RemoteReply {
        try SlugWire.read(RemoteReply.self, from: send(command))
    }
}

final class SlugTransport: SlugConnection {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private var closed = false

    init(profile: SlugProfile) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.arguments(for: profile)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
    static func arguments(for profile: SlugProfile) -> [String] {
        let base = profile.base
        return [
            "-T", "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HostKeyAlgorithms=ssh-ed25519",
            "-o", "UserKnownHostsFile=\"\(base.appendingPathComponent("known_hosts").path)\"",
            "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
            "-o", "ClearAllForwardings=yes", "-i", base.appendingPathComponent("identity").path,
            "-p", String(profile.port), "-l", profile.user, profile.host, "slug-server"
        ]
    }
    func send(_ command: RemoteCommand) throws -> FileHandle {
        guard !closed, process.isRunning else { throw RemoteError("Disconnected from Slug Server.") }
        try SlugWire.send(command, to: input.fileHandleForWriting)
        return output.fileHandleForReading
    }
    func close() {
        if closed { return }
        closed = true
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        if process.isRunning { process.terminate() }
    }
    deinit { close() }
}
