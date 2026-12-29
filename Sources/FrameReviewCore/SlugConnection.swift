import Foundation
import CryptoKit
@_exported import SlugWire

/// Credentials belong to this Mac's sandbox. Pin the administrator-supplied host key before first use.
public struct SlugProfile: Codable, Sendable, Hashable, Identifiable {
    // The original pairing stays in place. Additional pairings get independent
    // client keys and known_hosts files, even for two accounts on one host.
    public private(set) var profileID: UUID?
    public var id: String { profileID?.uuidString ?? "primary" }
    public var displayName: String { host.prefix(1).uppercased() + host.dropFirst() }
    var base: URL { Self.base(for: profileID) }
    public static var pairedHost: String? { try? load().host }
    public let host: String
    public let user: String
    public let hostKey: String
    public var namespace: String {
        SHA256.hash(data: Data("\(user)@\(host)/\(hostKey)".utf8)).map { String(format: "%02x", $0) }.joined()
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

    public func publicKey() throws -> String {
        try String(contentsOf: base.appending(path: "identity.pub"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validate(_ host: String, _ user: String, _ key: String) throws {
        guard [host,user].allSatisfy({ text in
            !text.isEmpty && !text.hasPrefix("-") && text.utf8.count < 256 &&
            text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        }), let bytes = Data(base64Encoded: key), bytes.count == 51,
              bytes.starts(with: [0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32]),
              bytes.base64EncodedString() == key else { throw RemoteError("Invalid server profile.") }
    }

    static func load(id: UUID? = nil, in root: URL = directory) throws -> Self {
        let directory = base(for: id, in: root)
        let url = directory.appendingPathComponent("profile.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RemoteError("No server is paired with this Mac. Pair it with a trusted server before connecting.")
        }
        var profile = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        profile.profileID = id
        try validate(profile.host, profile.user, profile.hostKey)
        let known = try String(contentsOf: directory.appendingPathComponent("known_hosts"), encoding: .utf8)
        guard known == "\(profile.host) ssh-ed25519 \(profile.hostKey)\n" else { throw RemoteError("Changed host key.") }
        return profile
    }

    public static func prepare(host: String, user: String, hostKey: String) async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            let parts = hostKey.split(whereSeparator: \.isWhitespace)
            let key = parts.count >= 2 && parts[0] == "ssh-ed25519" ? String(parts[1]) : hostKey
            try validate(host, user, key)
            if let account = accounts().first(where: { $0.host == host && $0.user == user && $0.hostKey == key }) {
                return account
            }
            return try create(host, user, key, id: UUID(), in: directory)
        }.value
    }

    static func create(_ host: String, _ user: String, _ key: String, id: UUID?, in root: URL) throws -> Self {
        try validate(host, user, key)
        let directory = base(for: id, in: root)
        let manager = FileManager.default
        if manager.fileExists(atPath: directory.appending(path: "profile.json").path) {
            let current = try load(id: id, in: root)
            guard current.host == host, current.user == user, current.hostKey == key else {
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
        try Data("\(host) ssh-ed25519 \(key)\n".utf8).write(to: directory.appending(path: "known_hosts"), options: .withoutOverwriting)
        let profile = Self(profileID: id, host: host, user: user, hostKey: key)
        try JSONEncoder().encode(profile).write(to: directory.appending(path: "profile.json"), options: .withoutOverwriting)
        return try load(id: id, in: root)
    }

    /// Setup runs inside the signed app, under the same sandbox as the Contact Sheet.
    static func greeting(from transport: any SlugConnection) throws -> RemoteHello {
        let mismatch = RemoteError("Install Slug Server build \(SlugWire.build) to match this Mac. Update both together.")
        do {
            guard case .hello(let hello) = try transport.request(.hello(version: SlugWire.version)),
                  hello.version == SlugWire.version, hello.build == SlugWire.build else { throw mismatch }
            return hello
        } catch is SlugRefusal { throw mismatch }
    }

    public static func handleSetup(_ arguments: [String]) {
        guard let flag = arguments.dropFirst().first, ["--slug-pair", "--slug-check"].contains(flag) else { return }
        do {
            if flag == "--slug-pair", arguments.count == 5 {
                let account = try create(arguments[2], arguments[3], arguments[4], id: nil, in: directory)
                print(try account.publicKey())
            } else if flag == "--slug-check", arguments.count == 2 {
                let transport = try SlugTransport(profile: load())
                defer { transport.close() }
                let hello = try greeting(from: transport)
                guard case .folder(let root) = try transport.request(.list(path: [], known: nil))
                else { throw RemoteError("Incompatible server.") }
                print("Slug Server connected. \(hello.name) \(hello.root), writable \(hello.writable), \(root.photos.count) photographs.")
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
        let base = profile.base
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-T", "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HostKeyAlgorithms=ssh-ed25519",
            "-o", "UserKnownHostsFile=\"\(base.appendingPathComponent("known_hosts").path)\"",
            "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
            "-o", "ClearAllForwardings=yes", "-i", base.appendingPathComponent("identity").path,
            "-l", profile.user, profile.host, "slug-server"
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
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
