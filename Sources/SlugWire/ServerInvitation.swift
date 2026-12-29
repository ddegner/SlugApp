import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// One public line exchanged out of band. It carries no SSH options or secrets.
public struct ServerInvitation: Sendable, Equatable {
    public let host, user, hostKey: String
    public let port: Int
    public let root: String?

    public init(host: String, user: String, hostKey: String, port: Int = 22, root: String? = nil) throws {
        func simple(_ value: String) -> Bool {
            !value.isEmpty && !value.hasPrefix("-") && value.utf8.count < 256 &&
            value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        }
        var address = host
        if host.contains(":") {
            if host.hasPrefix("["), host.hasSuffix("]") { address = String(host.dropFirst().dropLast()) }
            var bytes = in6_addr()
            guard !address.utf8.contains(0), inet_pton(AF_INET6, address, &bytes) == 1 else {
                throw RemoteError("Enter an IPv6 address with the SSH port in its own field.")
            }
        } else if !simple(host) { throw RemoteError("Check the server address.") }
        guard simple(user), (1...65535).contains(port) else { throw RemoteError("Check the account and SSH port (1–65535).") }
        guard let body = Self.keyBody(hostKey) else {
            throw RemoteError("Enter a verified Ed25519 host public key.")
        }
        if let root {
            guard !root.isEmpty, root.utf8.count <= 128,
                  root.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || [45, 46, 58].contains($0) }) else {
                throw RemoteError("Check the shared folder identifier.")
            }
        }
        self.host = address
        self.user = user
        self.hostKey = body
        self.port = port
        self.root = root
    }

    /// A profile stores the canonical body. Pairing accepts a public key
    /// with a comment, but never an extra line or authorized_keys options.
    package static func keyBody(_ text: String, requirePrefix: Bool = false) -> String? {
        guard !text.contains(where: \.isNewline) else { return nil }
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let prefixed = words.count >= 2 && words[0] == "ssh-ed25519"
        guard prefixed || !requirePrefix else { return nil }
        let body = prefixed ? String(words[1]) : text
        guard let bytes = Data(base64Encoded: body), bytes.count == 51,
              bytes.starts(with: [0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32]),
              bytes.base64EncodedString() == body else { return nil }
        return body
    }

    public init(pasting text: String) throws {
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard fields.count == 7, fields[0] == "slug-server-v1", let port = Int(fields[2]),
              fields[4] == "ssh-ed25519" else { throw RemoteError("Paste the complete slug-server-v1 line from setup.") }
        try self.init(host: String(fields[1]), user: String(fields[3]), hostKey: String(fields[5]),
                      port: port, root: fields[6] == "-" ? nil : String(fields[6]))
    }

    package var line: String { "slug-server-v1 \(host) \(port) \(user) ssh-ed25519 \(hostKey) \(root ?? "-")" }
}
