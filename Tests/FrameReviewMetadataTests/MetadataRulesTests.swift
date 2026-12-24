import Foundation
import Testing
@testable import FrameReviewMetadata

struct MetadataRulesTests {
    @Test func groupingKeepsOrderAndRejectsAmbiguity() throws {
        struct Member: CaptureMember {
            let name: String
            let kind: MediaFileKind
        }
        let raw = Member(name: "Été.ARW", kind: try #require(MediaFileKind.from(extension: "aRw")))
        let photo = Member(name: "Été.JpG", kind: try #require(MediaFileKind.from(extension: "JpG")))
        let sidecar = Member(name: "Été.xmp", kind: .xmp)
        let group = try #require(CaptureGroup.photos(in: [raw, sidecar, photo]).first)
        #expect(group.images.map(\.name) == [raw.name, photo.name])
        #expect(!group.ambiguous)
        #expect(CaptureGroup.photos(in: [photo]).first?.ambiguous == false)
        #expect(CaptureGroup.photos(in: [raw, photo, photo]).first?.ambiguous == true)
        #expect(CaptureGroup.photos(in: [raw, sidecar, sidecar]).first?.ambiguous == true)
        #expect(CaptureGroup.photos(in: [sidecar]).isEmpty)
    }

    @Test func cancelledReadAndIneffectiveWriteAreRejected() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try MetadataBuffer(bytes: Data([1])).read(0..<1)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let recipe = MetadataProjectionRecipe(patch: .init(rating: .set(4)), creatorSequence: nil, readerVersion: .current)
        #expect(throws: XMPStoreError.ineffectiveEmbeddedMetadata) {
            try MetadataRules.verifyEffectiveEmbedding(recipe, embedded: .init(rating: 4), effective: .init(rating: 2))
        }
    }

    @Test func packetRetainsNamespaceAndExplicitBlankAfterReparse() throws {
        let packet = try XMPPacket(nil)
        var patch = XMPPatch(rating: .set(4))
        patch.iptc[.supplementalCategories] = .set(.list(["First", " ", "Third"]))
        _ = try packet.apply(patch, to: .init(), fractionalRating: nil)
        packet.preserveSupplementalCategorySpaces()
        #expect(try packet.metadata().rating == 4)
        let saved = try XMPPacket(packet.preservedData).metadata()
        #expect(saved.rating == 4)
        #expect(saved.iptc[.supplementalCategories] == .list(["First", " ", "Third"]))
    }
}
