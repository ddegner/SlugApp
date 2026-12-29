import Foundation
import Testing
@testable import FrameReviewMetadata

struct MetadataRulesTests {
    @Test func changedBytesRoundTripWithoutRetainingAnUnchangedImageTail() throws {
        let tail = Data(repeating: 0x7a, count: 64 * 1024)
        for count in [0, 1, 4095, 4096, 4097, 8200] {
            let original = Data(repeating: 0xaa, count: count) + tail
            let updated = Data(repeating: 0xbb, count: count + 3) + tail
            for (before, after) in [(original, updated), (updated, original), (updated, updated)] {
                var ranges = [(Int, Range<Int>, Range<Int>)]()
                let suffix = MetadataDelta.differences(from: before, to: after) { ranges.append(($0, $1, $2)) }
                if before == after { #expect(ranges.isEmpty) }
                else { #expect(suffix == tail.count) }
                var result = before
                for (offset, source, output) in ranges.reversed() {
                    try MetadataDelta.replace(in: &result, at: offset, count: source.count,
                                              with: after.subdata(in: output), expecting: before.subdata(in: source))
                }
                #expect(result == after)
            }
        }
        var bytes = Data([1, 2])
        #expect(throws: XMPStoreError.self) {
            try MetadataDelta.replace(in: &bytes, at: 1, count: 1, with: Data(), expecting: Data([3]))
        }
        #expect(bytes == Data([1, 2]))
    }

    @Test func damagedMarksBlockOnlyTheirOwnFallback() {
        var marks = ReviewMarks()
        marks.inherit(ReviewMarks(classLabel: "Purple", blocksRatingFallback: true))
        marks.inherit(ReviewMarks(rating: .whole(5), label: "Red", tagged: true))
        #expect(marks.result.unreadable == [.rating])
        #expect(marks.result.rating == nil)
        #expect(marks.result.label == "Red")
        #expect(marks.result.tagged == true)
        var fallback = ReviewMarks()
        fallback.inherit(ReviewMarks(classLabel: "Purple"))
        var literal = XMPMetadata()
        fallback.apply(to: &literal)
        #expect(fallback.result.label == "Purple")
        #expect(literal.label == nil)
    }

    @Test func fileRoleNamesDoNotChangeTheArchiveProtocol() {
        #expect(MetadataReadOrder.default.title == "Sidecar → Developed → RAW (Default)")
        #expect(MetadataReadOrder.default.wire == ["XMP Sidecar", "Developed Image", "RAW"])
        #expect(MetadataWritePolicy.sidecarRAWAndJPEG.title == "RAW + Developed + Sidecar")
        for (source, kind) in [(MetadataReadOrder.Source.raw, MediaFileKind.raw), (.developedImage, .raster), (.sidecar, .xmp)] {
            let recognized = MediaFileKind.extensions.filter { MediaFileKind.from(extension: $0) == kind }
            #expect(source.fileExtensions.sorted() == recognized.map { $0.uppercased() })
        }
        #expect(MetadataReadOrder.Source.sidecar.fileExtensions == ["XMP"])
        #expect(MetadataReadOrder.Source.developedImage.fileExtensions.contains("HIF"))
        #expect(MetadataReadOrder.Source.raw.fileExtensions.contains("ARW"))
    }

    @Test(arguments: MetadataReadOrder.allCases)
    func warningAccountsForMissingMembers(_ order: MetadataReadOrder) {
        for policy in MetadataWritePolicy.allCases {
            let sets: [[MetadataReadOrder.Source]] = [[.raw, .sidecar], [.developedImage, .sidecar], order.sources]
            let risky = sets.contains { group in
                let present = order.sources.filter(group.contains)
                return present.contains(where: policy.includes) && !policy.includes(present[0])
            }
            #expect((order.possibleConflict(savingTo: policy) != nil) == risky)
            let fixed = order.readingDestinationsFirst(policy)
            #expect(fixed.possibleConflict(savingTo: policy) == nil)
            #expect(fixed.sources.filter(policy.includes) == order.sources.filter(policy.includes))
        }
    }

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
