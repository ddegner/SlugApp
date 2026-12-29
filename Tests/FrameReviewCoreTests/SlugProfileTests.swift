import Foundation
import Testing
@testable import FrameReviewCore

struct SlugProfileTests {
    @Test func pairingsRetainIndependentClientKeysAndRejectPinChanges() throws {
        let root = testTemporaryDirectory.appending(path: "Accounts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Data([0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32] + [UInt8](repeating: 17, count: 32))
            .base64EncodedString()
        let primary = try SlugProfile.create(.init(host: "archive-1", user: "user", hostKey: key), id: nil, in: root)
        let other = try SlugProfile.create(.init(host: "studio.local", user: "pictures", hostKey: key), id: UUID(), in: root)
        #expect(SlugProfile.accounts(in: root) == [primary, other])
        let first = SlugProfile.base(for: nil, in: root)
        let second = SlugProfile.base(for: other.profileID, in: root)
        let original = try Data(contentsOf: first.appending(path: "identity.pub"))
        #expect(try Data(contentsOf: second.appending(path: "identity.pub")) != original)
        #expect(throws: RemoteError.self) { try SlugProfile.create(.init(host: "other", user: "user", hostKey: key), id: nil, in: root) }
        #expect(try Data(contentsOf: first.appending(path: "identity.pub")) == original)
        try Data("mismatched".utf8).write(to: second.appending(path: "known_hosts"))
        #expect(throws: RemoteError.self) { try SlugProfile.load(id: other.profileID, in: root) }
        #expect(try SlugProfile.load(in: root) == primary)
        #expect(throws: RemoteError.self) { try ServerInvitation(host: "-bad", user: "user", hostKey: key) }
        #expect(throws: RemoteError.self) { try ServerInvitation(host: "server", user: "user", hostKey: "not-a-host-key") }
    }

    @Test func invitationsPinIPv6PortsAndSeparateSharesAndForgetOnlyOneKey() throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Data([0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32] + [UInt8](repeating: 7, count: 32))
            .base64EncodedString()
        let share = UUID().uuidString + ":42"
        let pasted = try ServerInvitation(pasting: "slug-server-v1 2001:db8::42 2222 editor ssh-ed25519 \(key) \(share)\n")
        #expect(pasted.host == "2001:db8::42" && pasted.port == 2222 && pasted.root == share)
        #expect(try ServerInvitation(host: "[2001:db8::42]", user: "editor", hostKey: key, port: 2222, root: share) == pasted)
        let primary = try SlugProfile.create(.init(host: pasted.host, user: pasted.user, hostKey: key), id: nil, in: root)
        let second = try SlugProfile.create(pasted, id: UUID(), in: root)
        let other = try ServerInvitation(host: pasted.host, user: pasted.user, hostKey: key, port: 2222, root: UUID().uuidString + ":42")
        let third = try SlugProfile.create(other, id: UUID(), in: root)
        let base = SlugProfile.base(for: second.profileID, in: root)
        #expect(try String(contentsOf: base.appending(path: "known_hosts"), encoding: .utf8) == "[2001:db8::42]:2222 ssh-ed25519 \(key)\n")
        #expect(try SlugProfile.load(in: root).port == 22)
        #expect(Set([primary.namespace, second.namespace, third.namespace]).count == 3)
        let accounts = [primary, second, third]
        #expect(second.label(among: accounts).contains(share))
        #expect(second.label(among: accounts) != third.label(among: accounts))
        #expect(!second.label(among: [second]).contains(share))
        #expect(SlugProfile.fingerprint("ssh-ed25519 \(key) slug-server-client") == SlugProfile.fingerprint(key))
        let args = SlugTransport.arguments(for: second)
        #expect(args.suffix(6) == ["-p", "2222", "-l", "editor", pasted.host, "slug-server"])
        for bad in ["2001:::1", "-oBad", "host:port", "a\nb", "::1\u{0}x", "[::1]:2222"] {
            #expect(throws: RemoteError.self) { try ServerInvitation(host: bad, user: "user", hostKey: key) }
        }
        for port in [0, -1, 65536] {
            #expect(throws: RemoteError.self) { try ServerInvitation(host: "host", user: "user", hostKey: key, port: port) }
        }
        #expect(throws: RemoteError.self) { try ServerInvitation(pasting: "slug-server-v1 host 22 user ssh-ed25519 \(key) - extra") }
        try primary.forgetCredentials(in: root)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "identity").path))
        #expect(try SlugProfile.load(id: second.profileID, in: root) == second)
        let unrelated = base.appending(path: "unrelated")
        try Data([1]).write(to: unrelated)
        try second.forgetCredentials(in: root)
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == ["unrelated"])
        #expect(SlugProfile.accounts(in: root) == [third])
    }
}
