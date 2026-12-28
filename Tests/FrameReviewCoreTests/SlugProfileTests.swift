import Foundation
import Testing
@testable import FrameReviewCore

struct SlugProfileTests {
    @Test func pairingsRetainIndependentClientKeysAndRejectPinChanges() throws {
        let root = testTemporaryDirectory.appending(path: "Accounts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Data([0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32] + [UInt8](repeating: 17, count: 32))
            .base64EncodedString()
        let primary = try SlugProfile.create("archive-1", "user", key, id: nil, in: root)
        let other = try SlugProfile.create("studio.local", "pictures", key, id: UUID(), in: root)
        #expect(SlugProfile.accounts(in: root) == [primary, other])
        let first = SlugProfile.base(for: nil, in: root)
        let second = SlugProfile.base(for: other.profileID, in: root)
        let original = try Data(contentsOf: first.appending(path: "identity.pub"))
        #expect(try Data(contentsOf: second.appending(path: "identity.pub")) != original)
        #expect(throws: RemoteError.self) { try SlugProfile.create("other", "user", key, id: nil, in: root) }
        #expect(try Data(contentsOf: first.appending(path: "identity.pub")) == original)
        try Data("mismatched".utf8).write(to: second.appending(path: "known_hosts"))
        #expect(throws: RemoteError.self) { try SlugProfile.load(id: other.profileID, in: root) }
        #expect(try SlugProfile.load(in: root) == primary)
        #expect(throws: RemoteError.self) { try SlugProfile.validate("-bad", "user", key) }
        #expect(throws: RemoteError.self) { try SlugProfile.validate("server", "user", "not-a-host-key") }
    }
}
