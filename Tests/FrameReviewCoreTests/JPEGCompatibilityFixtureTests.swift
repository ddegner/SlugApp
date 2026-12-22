import CryptoKit
import Foundation
import XCTest
@testable import FrameReviewCore
@testable import FrameReviewMetadata

/// Optional qualification runs use locally acquired reference files and write only to disposable copies.
@MainActor
final class JPEGCompatibilityFixtureTests: XCTestCase {
    private static let mpIndexTIFFBytes = 82
    private let standardPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""/></rdf:RDF></x:xmpmeta>
        """.utf8)

    func testNetZeroMetadataResizingRequiresMPFQualification() throws {
        for indexBetweenMetadata in [false, true] {
            let (fixture, preview) = try indexedFixture(indexBetweenMetadata: indexBetweenMetadata)
            let edit: [UInt8: JPEGIPTC.FieldEdit] = [120: .values(["new text!"])]
            let defaultLayout = try JPEGXMPLayout(fixture, qualifiedWrites: [])
            XCTAssertThrowsError(try defaultLayout.replacingMetadata(standardPacket, legacyFields: edit, in: fixture)) {
                XCTAssertEqual($0 as? XMPStoreError, .unqualifiedJPEGLayout("resizing an MPF thumbnail index"))
            }

            let qualified = try JPEGXMPLayout(fixture, qualifiedWrites: [.relocatedMPF])
            let rewritten = try XCTUnwrap(qualified.replacingMetadata(standardPacket, legacyFields: edit, in: fixture))
            let (offset, size, previewOffset) = try mpfFields(in: fixture)
            let (newOffset, newSize, newPreviewOffset) = try mpfFields(in: rewritten)
            XCTAssertEqual(rewritten.count, fixture.count)
            XCTAssertEqual(newOffset, offset - (indexBetweenMetadata ? 8 : 0))
            XCTAssertEqual(newPreviewOffset, previewOffset + (indexBetweenMetadata ? 8 : 0))
            XCTAssertEqual(newSize, size)
            XCTAssertEqual(rewritten.suffix(preview.count), preview)
        }
    }

    func testFixedPositionOpaqueMPFPreservesStaleIndexWithEitherGateSetting() throws {
        let (fixture, preview) = try indexedFixture(indexBetweenMetadata: true, opaque: true)
        let replacement = Data(String(decoding: standardPacket, as: UTF8.self)
            .replacingOccurrences(of: "rdf:about=\"\"", with: "rdf:about=\"a\"").utf8)
        let profiles: [JPEGXMPLayout.QualifiedWrites] = [[], [.relocatedMPF]]
        for writes in profiles {
            let layout = try JPEGXMPLayout(fixture, qualifiedWrites: writes)
            let rewritten = try XCTUnwrap(layout.replacingMetadata(replacement, legacyFields: [:], in: fixture))
            let (offset, size, previewOffset) = try mpfFields(in: fixture)
            let (newOffset, newSize, newPreviewOffset) = try mpfFields(in: rewritten)
            XCTAssertLessThan(size, fixture.count - preview.count)
            XCTAssertEqual(newOffset, offset)
            XCTAssertEqual(newSize, size)
            XCTAssertEqual(newPreviewOffset, previewOffset)
            let indexRange = (offset - 8)..<(offset + Self.mpIndexTIFFBytes)
            XCTAssertEqual(rewritten[indexRange], fixture[indexRange])
            XCTAssertEqual(rewritten.suffix(preview.count), preview)
            XCTAssertEqual(rewritten.count, fixture.count)
            XCTAssertNotEqual(rewritten, fixture)
        }
    }

    func testUnclaimedMPFBytesRequireFixedPositionsExceptForZeroPadding() throws {
        let largerPacket = replacingSubject(of: standardPacket, with: String(repeating: "a", count: 64))
        let smallerPacket = replacingSubject(of: standardPacket, with: "a")
        for tail in [Data([0, 0]), Data([0, 0x2a])] {
            let (fixture, preview) = try indexedFixture(indexBetweenMetadata: true, indexTail: tail)
            let layout = try JPEGXMPLayout(fixture, qualifiedWrites: [.relocatedMPF])
            let (base, primarySize, previewOffset) = try mpfFields(in: fixture)
            if tail.last == 0 {
                let resized = try XCTUnwrap(layout.replacingMetadata(largerPacket, legacyFields: [:], in: fixture))
                XCTAssertGreaterThan(resized.count, fixture.count)
                XCTAssertEqual(resized.suffix(preview.count), preview)
                XCTAssertGreaterThan(try mpfFields(in: resized).primarySize, primarySize)
            } else {
                XCTAssertThrowsError(try layout.replacingMetadata(largerPacket, legacyFields: [:], in: fixture)) {
                    XCTAssertEqual($0 as? XMPStoreError, .multiPictureJPEGFixedOffsets)
                }
                let fixed = try XCTUnwrap(layout.replacingMetadata(smallerPacket, legacyFields: [:], in: fixture))
                let (fixedBase, fixedPrimarySize, fixedOffset) = try mpfFields(in: fixed)
                XCTAssertEqual(fixed.count, fixture.count)
                XCTAssertEqual(fixedBase, base)
                XCTAssertEqual(fixedPrimarySize, primarySize)
                XCTAssertEqual(fixedOffset, previewOffset)
                let indexRange = (base - 8)..<(base + Self.mpIndexTIFFBytes + tail.count)
                XCTAssertEqual(fixed[indexRange], fixture[indexRange])
                XCTAssertEqual(fixed.suffix(preview.count), preview)
            }
        }
    }

    func testHDRIndexRefusesUnclaimedDataAndKeepsZeroPaddingEligible() throws {
        let padding = Data([0, 0])
        let opaque = Data([0, 0x2a])
        for tail in [padding, opaque] {
            var (fixture, _) = try indexedFixture(indexBetweenMetadata: true, indexTail: tail)
            let (base, primarySize, _) = try mpfFields(in: fixture)
            let auxiliaryType = (base + 66)..<(base + 70)
            fixture.replaceSubrange(auxiliaryType, with: TIFFByteOrder.big.bytes(UInt32(0x00050000)))
            let payload = (base - 4)..<(base + Self.mpIndexTIFFBytes + tail.count)
            let parse = { (bytes: UnsafeRawBufferPointer) in
                try JPEGMPFIndex(bytes, payload: payload, primaryEnd: primarySize, hasHDRGainMap: true)
            }
            if tail == padding {
                XCTAssertEqual(try fixture.withUnsafeBytes(parse).previews.count, 1)
            } else {
                XCTAssertThrowsError(try fixture.withUnsafeBytes(parse)) {
                    XCTAssertEqual($0 as? XMPStoreError, .multiPictureJPEG)
                }
            }
        }
    }

    func testUnregisteredAuxiliaryHDRIsDiagnosedOnlyForATrustedMPFRange() throws {
        let (indexed, preview) = try indexedFixture(indexBetweenMetadata: true)
        let (base, primarySize, _) = try mpfFields(in: indexed)
        let profiles: [JPEGXMPLayout.QualifiedWrites] = [[], [.extendedXMP, .relocatedMPF, .hdrGainMap]]
        let apple = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:apple="http://ns.apple.com/pixeldatainfo/1.0/"
                apple:AuxiliaryImageType="urn:com:apple:photo:2020:aux:hdrgainmap"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        let withGainMap = JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(apple)], in: preview)
        let iso = try JPEGTestFixture.segment(0xe2, payload: JPEGHDRMetadata.isoIdentifier + Data(repeating: 0, count: 4))
        let duplicateISO = JPEGTestFixture.inserting([iso, iso], in: preview)

        let variants: [(Data, Bool, XMPStoreError)] = [
            (withGainMap, true, .unsupportedHDRJPEG),
            (withGainMap, false, .multiPictureJPEG),
            (withGainMap + Data([0]), true, .multiPictureJPEG),
            (duplicateISO, true, .multiPictureJPEG),
            (preview, true, .multiPictureJPEG),
        ]
        for (auxiliary, accurateIndex, expected) in variants {
            var fixture = Data(indexed.prefix(primarySize)) + auxiliary
            fixture.replaceSubrange((base + 66)..<(base + 70), with: TIFFByteOrder.big.bytes(UInt32(0)))
            fixture.replaceSubrange((base + 70)..<(base + 74), with: TIFFByteOrder.big.bytes(UInt32(auxiliary.count)))
            if !accurateIndex {
                fixture.replaceSubrange((base + 54)..<(base + 58), with: TIFFByteOrder.big.bytes(UInt32(primarySize - 1)))
            }
            for writes in profiles {
                XCTAssertThrowsError(try JPEGXMPLayout(fixture, qualifiedWrites: writes)) {
                    XCTAssertEqual($0 as? XMPStoreError, expected)
                }
            }
        }
    }

    func testFollowingMPAttributeIFDRemainsOutsideBaselineJPEGWrites() throws {
        // An MP Attribute IFD containing the inline MPIndividualNum (LONG, count 1).
        let attributeIFD = Data([0, 1, 0xb1, 0x01, 0, 4, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0])
        var (fixture, _) = try indexedFixture(indexBetweenMetadata: true, indexTail: attributeIFD)
        let (base, _, _) = try mpfFields(in: fixture)
        fixture.replaceSubrange((base + 46)..<(base + 50),
                                with: TIFFByteOrder.big.bytes(UInt32(Self.mpIndexTIFFBytes)))
        XCTAssertThrowsError(try JPEGXMPLayout(fixture, qualifiedWrites: [.relocatedMPF])) {
            XCTAssertEqual($0 as? XMPStoreError, .multiPictureJPEG)
        }
    }

    func testNamedJPEGXMPSubjectGetsSpecificSidecarRefusal() async throws {
        let named = replacingSubject(of: standardPacket, with: "uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1")
        XCTAssertThrowsError(try XMPPacket(named)) {
            XCTAssertEqual($0 as? XMPStoreError, .invalidPacket)
        }
        let (_, bareJPEG) = try indexedFixture(indexBetweenMetadata: true)
        let original = JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(named)], in: bareJPEG)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let jpeg = scratch.appendingPathComponent("NamedSubject.jpg")
        let sidecar = jpeg.deletingPathExtension().appendingPathExtension("xmp")
        try original.write(to: jpeg, options: .atomic)
        let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
        let store = XMPStore()
        let patch = XMPPatch(rating: .set(4))
        let sidecarBefore = try await store.read(sidecar)
        let saved = try await store.apply(patch, to: sidecar, expected: sidecarBefore.version, sourceFiles: [photo])
        XCTAssertEqual(saved.metadata.rating, 4)

        let version = try await store.publishedImageVersion(for: photo)
        do {
            _ = try await store.embedJPEG(patch, in: photo, expected: version)
            XCTFail("Expected the named image subject to stay on the sidecar route")
        } catch let error as XMPStoreError {
            XCTAssertEqual(error, .unsupportedNamedJPEGXMPSubject)
            XCTAssertTrue(error.usesJPEGSidecarFallback)
            XCTAssertTrue(error.canCacheJPEGEmbeddingRejection)
        }
        XCTAssertEqual(try Data(contentsOf: jpeg), original)
        let readback = try await store.read(sidecar)
        XCTAssertEqual(readback.metadata.rating, 4)
    }

    func testQualifiedNamedJPEGSubjectValidatesUUIDAndKeepsItsSpelling() throws {
        let uuid = "8A412E0D-8812-4F58-B232-23048D4CD4B1"
        for subject in ["uuid:\(uuid)", "urn:uuid:\(uuid)"] {
            let input = replacingSubject(of: standardPacket, with: subject)
            let packet = try XMPPacket(input, jpegSubjectPolicy: .singleUUID)
            XCTAssertEqual(packet.namedImageSubject, subject)
            try packet.setTemplateLiteralAttribute(.rating, value: "4")
            let data = packet.document.xmlData(options: [.nodePreserveAll])
            let readback = try packet.reparsing(data, metadataReaderVersion: .current)
            XCTAssertEqual(readback.namedImageSubject, subject)
            XCTAssertEqual(try readback.imageRating()?.integer, 4)
        }

        for subject in ["https://example.invalid/photo", "uuid:\(uuid.dropLast())", "urn:uuid:\(uuid)?other"] {
            let input = replacingSubject(of: standardPacket, with: subject)
            XCTAssertThrowsError(try XMPPacket(input, jpegSubjectPolicy: .singleUUID)) {
                XCTAssertEqual($0 as? XMPStoreError, .invalidNamedJPEGXMPSubject)
            }
        }
        let first = replacingSubject(of: standardPacket, with: "uuid:\(uuid)")
        let mixed = Data(String(decoding: first, as: UTF8.self).replacingOccurrences(
            of: "</rdf:RDF>", with: "<rdf:Description rdf:about=\"urn:uuid:\(uuid)\"/></rdf:RDF>"
        ).utf8)
        XCTAssertThrowsError(try XMPPacket(mixed, jpegSubjectPolicy: .singleUUID)) {
            XCTAssertEqual($0 as? XMPStoreError, .ambiguousNamedJPEGXMPSubject)
        }
    }

    func testBlankJPEGSubjectRemainsPrimaryWithNamedAuxiliaryDescription() throws {
        let source = Data(String(decoding: standardPacket, as: UTF8.self).replacingOccurrences(of: "</rdf:RDF>", with: """
            <rdf:Description rdf:about="uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1" xmlns:aux="urn:framereview:test">
              <aux:Value>Auxiliary description</aux:Value>
            </rdf:Description></rdf:RDF>
            """).utf8)
        let packet = try XMPPacket(source, jpegSubjectPolicy: .singleUUID)
        XCTAssertNil(packet.namedImageSubject)
        try packet.setTemplateLiteralAttribute(.rating, value: "4")
        let readback = try packet.reparsing(packet.document.xmlData(options: [.nodePreserveAll]), metadataReaderVersion: .current)
        XCTAssertNil(readback.namedImageSubject)
        XCTAssertEqual(try readback.imageRating()?.integer, 4)
        let auxiliary = try XCTUnwrap(readback.document.nodes(forXPath: "//*[local-name()='Value']").first)
        XCTAssertEqual(auxiliary.stringValue, "Auxiliary description")
        XCTAssertEqual((auxiliary.parent as? XMLElement)?
            .attribute(forLocalName: "about", uri: "http://www.w3.org/1999/02/22-rdf-syntax-ns#")?.stringValue,
                       "uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1")
        XCTAssertTrue(try JPEGExtendedXMP.equivalent(packet, readback))
    }

    func testQualifiedNamedSubjectPreservesOtherPropertyBodiesAndLanguage() throws {
        let subject = "uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1"
        let source = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="\(subject)" xmlns:cam="urn:framereview:device" xmlns:dc="http://purl.org/dc/elements/1.1/">
                <cam:Details rdf:parseType="Resource"><cam:ID>Device-156</cam:ID></cam:Details>
                <dc:description><rdf:Alt><rdf:li xml:lang="fr">Légende originale</rdf:li></rdf:Alt></dc:description>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        let packet = try XMPPacket(source, jpegSubjectPolicy: .singleUUID)
        try packet.setTemplateLiteralAttribute(.rating, value: "4")
        let data = packet.document.xmlData(options: [.nodePreserveAll])
        let readback = try packet.reparsing(data, metadataReaderVersion: .current)
        XCTAssertTrue(try JPEGExtendedXMP.equivalent(packet, readback))
        let id = try XCTUnwrap(readback.document.nodes(forXPath: "//*[local-name()='ID']").first)
        id.stringValue = "Different device"
        XCTAssertFalse(try JPEGExtendedXMP.equivalent(packet, readback))
    }

    func testNamedMPFRejectsIdentityAndLegacySegmentChanges() throws {
        let subject = "uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1"
        let named = replacingSubject(of: standardPacket, with: subject)
        let originalPacket = named + Data(repeating: 0x20, count: 1024)
        let (fixture, _) = try indexedFixture(indexBetweenMetadata: true, indexTail: Data([0x2a]), packet: originalPacket)
        let disabled = try JPEGXMPLayout(fixture, qualifiedWrites: [])
        XCTAssertFalse(disabled.allowsNamedFixedPositionWrite)
        XCTAssertThrowsError(try disabled.replacingMetadata(named, legacyFields: [:], in: fixture, namedImageSubject: subject)) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedNamedJPEGXMPSubject)
        }
        let enabled = try JPEGXMPLayout(fixture, qualifiedWrites: [.namedFixedPositionMPF])
        XCTAssertTrue(enabled.allowsNamedFixedPositionWrite)
        let otherSubject = "uuid:5491a5fa-472b-4f81-8cbe-efab612a06a3"
        let other = replacingSubject(of: standardPacket, with: otherSubject)
        XCTAssertThrowsError(try enabled.replacingMetadata(other, legacyFields: [:], in: fixture, namedImageSubject: subject)) {
            XCTAssertEqual($0 as? XMPStoreError, .invalidPacket)
        }
        XCTAssertThrowsError(try enabled.replacingMetadata(other, legacyFields: [:], in: fixture, namedImageSubject: otherSubject)) {
            XCTAssertEqual($0 as? XMPStoreError, .invalidPacket)
        }
        XCTAssertThrowsError(try enabled.replacingMetadata(named, legacyFields: [120: .values(["different caption"])],
                                                           in: fixture, namedImageSubject: subject)) {
            XCTAssertEqual($0 as? XMPStoreError, .multiPictureJPEGFixedOffsets)
        }
    }

    func testQualifiedPanasonicNamedMPFPublishesFittingEditAndKeepsOversizedEditInSidecar() async throws {
        guard JPEGXMPLayout.QualifiedWrites.enabled.contains(.namedFixedPositionMPF),
              let fixturePath = ProcessInfo.processInfo.environment["FRAME_REVIEW_CAMERA_MPF_FIXTURES"] else {
            throw XCTSkip("The real Panasonic writer requires its fixture and JPEG qualification flag")
        }
        let fixture = URL(fileURLWithPath: fixturePath, isDirectory: true).appendingPathComponent("Panasonic-DC-S1RM2-PB-01.jpg")
        let original = try Data(contentsOf: fixture, options: .mappedIfSafe)
        XCTAssertEqual(SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined(),
                       "51bf89ceea4e9690c2deec278a6671eb12d10e036df4451464c0385c6bfa5d97")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let jpeg = scratch.appendingPathComponent(fixture.lastPathComponent)
        try original.write(to: jpeg, options: .atomic)
        let photo = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
        let store = XMPStore()
        let baseline = try await store.readJPEG(photo)
        XCTAssertEqual(baseline.metadata.rating, 0)
        // Rating and label fit the existing XMP slot without inserting an IPTC segment.
        let published = try await store.embedJPEG(XMPPatch(rating: .set(4), label: .set("Blue")), in: photo,
                                                  expected: baseline.version)
        let embedded = try await store.readEmbedded(jpeg)
        XCTAssertEqual(embedded.rating, 4)
        XCTAssertEqual(embedded.label, "Blue")
        let subject = "uuid:d874e788-25f8-4d1d-947a-6e77822b5d6a"
        let packet = try XMPPacket(JPEGXMPLayout.readHeaderPacket(jpeg), jpegSubjectPolicy: .singleUUID)
        XCTAssertEqual(packet.namedImageSubject, subject)
        let current = try Data(contentsOf: jpeg, options: .mappedIfSafe)
        let slot = try standardXMPSlot(in: original)
        XCTAssertEqual(try standardXMPSlot(in: current), slot)
        XCTAssertEqual(current.count, original.count)
        XCTAssertTrue(current.prefix(upTo: slot.lowerBound).elementsEqual(original.prefix(upTo: slot.lowerBound)))
        XCTAssertTrue(current.suffix(from: slot.upperBound).elementsEqual(original.suffix(from: slot.upperBound)))

        // Even a short caption needs a new APP13 segment, which would change fixed offsets.
        do {
            _ = try await store.embedJPEG(XMPPatch(caption: .set("Desk")), in: published.image,
                                          expected: published.snapshot.version)
            XCTFail("Expected insertion of an IPTC segment to be refused")
        } catch let error as XMPStoreError {
            XCTAssertEqual(error, .multiPictureJPEGFixedOffsets)
        }
        XCTAssertEqual(try Data(contentsOf: jpeg), current)

        let tooLarge = String(repeating: "a", count: slot.count + 1)
        let patch = XMPPatch(label: .set(tooLarge))
        let sidecar = jpeg.deletingPathExtension().appendingPathExtension("xmp")
        let sidecarBefore = try await store.read(sidecar)
        let saved = try await store.apply(patch, to: sidecar, expected: sidecarBefore.version, sourceFiles: [published.image])
        XCTAssertEqual(saved.metadata.label, tooLarge)
        do {
            _ = try await store.embedJPEG(patch, in: published.image, expected: published.snapshot.version)
            XCTFail("Expected the oversized edit to stay on the sidecar route")
        } catch let error as XMPStoreError {
            XCTAssertEqual(error, .multiPictureJPEGFixedOffsets)
            XCTAssertTrue(error.usesJPEGSidecarFallback)
        }
        XCTAssertEqual(try Data(contentsOf: jpeg), current)
        let sidecarAfter = try await store.read(sidecar)
        XCTAssertEqual(sidecarAfter.metadata.label, tooLarge)
    }

    func testPublicCameraMPFPreservesEveryByteOutsideTheXMPSlot() async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["FRAME_REVIEW_CAMERA_MPF_FIXTURES"] else {
            throw XCTSkip("Public camera MPF fixtures are optional in routine test runs")
        }
        let fixtureDirectory = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let samples = [
            ("Sony-ILCE-1M2-PB-01.jpg", "8531900be4d385bb6e8de5b6309edd6d5b2b276f4a51e2e690ae05f7fdac4ae8"),
            ("Sony-ILCE-7RM5-PB-67.jpg", "9629d36756152bf0c00eab36eceafdcb709dc3e30948370e17e5d8d15a5239e4")
        ]
        let store = XMPStore()
        let caption = "Public camera MPF compatibility"
        for (name, expectedSHA) in samples {
            let original = try Data(contentsOf: fixtureDirectory.appendingPathComponent(name), options: .mappedIfSafe)
            let fingerprint = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(fingerprint, expectedSHA, name)
            let edited = scratch.appendingPathComponent(name)
            try original.write(to: edited, options: .atomic)
            let photo = try XCTUnwrap(PhotoFile(url: edited, kind: .raster))
            let before = try await store.readJPEG(photo)
            _ = try await store.embedJPEG(XMPPatch(rating: .set(4), caption: .set(caption)), in: photo, expected: before.version)
            let physical = try await store.readEmbedded(edited)
            XCTAssertEqual(physical.rating, 4, name)
            XCTAssertEqual(physical.caption, caption, name)
            let result = try Data(contentsOf: edited, options: .mappedIfSafe)
            let slot = try standardXMPSlot(in: original)
            // A caption writes IIM alongside XMP. The adjacent APP13 must fit
            // exactly within the old padding, without moving the MP Index.
            let xmp = try standardXMPSlot(in: result)
            XCTAssertEqual(xmp.lowerBound, slot.lowerBound, name)
            let iptc = xmp.upperBound
            let marker = try XCTUnwrap(result.indices.contains(iptc + 3) ? result[iptc..<(iptc + 4)] : nil)
            XCTAssertTrue(marker.starts(with: [0xff, 0xed]), name)
            let length = Int(marker[iptc + 2]) << 8 | Int(marker[iptc + 3])
            XCTAssertEqual(iptc + 2 + length, slot.upperBound, name)
            let header = try XCTUnwrap(JPEGXMPLayout.readHeaderMetadata(edited, includesAllLegacyFields: true))
            XCTAssertEqual(header.legacy.caption, caption, name)
            let cameraJPEG = try XCTUnwrap(JPEGXMPLayout.cameraPreview(
                in: MetadataBuffer(bytes: original), maximumBytes: CameraPreview.maximumBytes
            ))
            XCTAssertEqual(try JPEGXMPLayout.cameraPreview(
                in: MetadataBuffer(bytes: result), maximumBytes: CameraPreview.maximumBytes
            ), cameraJPEG, name)
            XCTAssertEqual(result.count, original.count, name)
            XCTAssertTrue(result.prefix(upTo: slot.lowerBound).elementsEqual(original.prefix(upTo: slot.lowerBound)), name)
            XCTAssertTrue(result.suffix(from: slot.upperBound).elementsEqual(original.suffix(from: slot.upperBound)), name)
        }
    }

    private func standardXMPSlot(in jpeg: Data) throws -> Range<Int> {
        let signature = try XCTUnwrap(jpeg.range(of: JPEGTestFixture.xmpIdentifier))
        let lengthOffset = signature.lowerBound - 2
        let length = Int(jpeg[lengthOffset]) << 8 | Int(jpeg[lengthOffset + 1])
        return (lengthOffset - 2)..<(lengthOffset + length)
    }

    private func replacingSubject(of packet: Data, with subject: String) -> Data {
        Data(String(decoding: packet, as: UTF8.self)
            .replacingOccurrences(of: "rdf:about=\"\"", with: "rdf:about=\"\(subject)\"").utf8)
    }

    private func indexedFixture(indexBetweenMetadata: Bool, opaque: Bool = false, indexTail: Data = Data(),
                                packet: Data? = nil) throws -> (Data, Data) {
        let frame = try JPEGTestFixture.segment(0xc0, payload: Data([8, 0, 1, 0, 1, 1, 1, 0x11, 0]))
        let scan = try JPEGTestFixture.segment(0xda, payload: Data([1, 1, 0, 0, 63, 0]))
        let image = Data([0xff, 0xd8]) + frame + scan + Data([0, 0xff, 0xd9])
        let xmp = try JPEGTestFixture.xmpSegment(packet ?? standardPacket + Data(repeating: 0x20, count: 8))
        let iim = Data([0x1c, 2, 120, 0, 1, 0x61])
        let resource = Data("8BIM".utf8) + Data([4, 4, 0, 0, 0, 0, 0, 6]) + iim
        let iptc = try JPEGTestFixture.segment(0xed, payload: Data(JPEGIPTC.photoshopIdentifier) + resource)
        let privateSegment = opaque ? try JPEGTestFixture.segment(0xe3, payload: Data("opaque".utf8)) : Data()
        // Byte-order marker, three directory tags, the next-directory field, and two MP entries.
        let byteOrder = TIFFByteOrder.big
        let primaryEnd = image.count + xmp.count + iptc.count + privateSegment.count + 8 + Self.mpIndexTIFFBytes + indexTail.count
        let base = 10 + xmp.count + (indexBetweenMetadata ? 0 : iptc.count)
        var tiff = Data("MM".utf8)
        tiff.append(contentsOf: byteOrder.bytes(UInt16(42)))
        tiff.append(contentsOf: byteOrder.bytes(UInt32(8)))
        tiff.append(contentsOf: byteOrder.bytes(UInt16(3)))
        let tags: [(UInt16, UInt16, UInt32, UInt32)] = [
            (0xb000, 7, 4, 0x30313030), (0xb001, 4, 1, 2), (0xb002, 7, 32, 50)
        ]
        for (tag, type, count, value) in tags {
            tiff.append(contentsOf: byteOrder.bytes(tag))
            tiff.append(contentsOf: byteOrder.bytes(type))
            tiff.append(contentsOf: byteOrder.bytes(count))
            tiff.append(contentsOf: byteOrder.bytes(value))
        }
        let entries: [UInt32] = [0, 0x20030000, UInt32(primaryEnd - (opaque ? 5 : 0)), 0, 0,
                                 0x00010001, UInt32(image.count), UInt32(primaryEnd - base), 0]
        for word in entries {
            tiff.append(contentsOf: byteOrder.bytes(word))
        }
        XCTAssertEqual(tiff.count, Self.mpIndexTIFFBytes)
        let mpf = try JPEGTestFixture.segment(0xe2, payload: Data("MPF\0".utf8) + tiff + indexTail)
        let metadata = indexBetweenMetadata ? [xmp, mpf, iptc] : [xmp, iptc, mpf]
        return (JPEGTestFixture.inserting(metadata + [privateSegment], in: image) + image, image)
    }

    private func mpfFields(in jpeg: Data) throws -> (base: Int, primarySize: Int, previewOffset: Int) {
        let base = try XCTUnwrap(jpeg.range(of: Data("MPF\0".utf8))).upperBound
        return jpeg.withUnsafeBytes { bytes in
            (base, Int(TIFFByteOrder.big.uint32(bytes, at: base + 54)),
             Int(TIFFByteOrder.big.uint32(bytes, at: base + 74)))
        }
    }

    private func requireFixtureDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_JPEG_QUALIFICATION_FIXTURES"] else {
            throw XCTSkip("External JPEG qualification fixtures are optional in routine test runs")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func testPublicExtendedXMPAndCleanMPFThroughPublisher() async throws {
        let directory = try requireFixtureDirectory()
        guard JPEGXMPLayout.QualifiedWrites.enabled.isSuperset(of: [.extendedXMP, .relocatedMPF]) else {
            throw XCTSkip("Extended XMP and MPF resizing require the qualification flags")
        }
        for name in ["paris_extended_xmp.jpg", "clean-mpf.jpg", "clean-mpf-extended.jpg"] {
            let file = directory.appendingPathComponent(name)
            let edited = directory.appendingPathComponent("edited-\(name)")
            try Data(contentsOf: file).write(to: edited, options: .atomic)
            let image = try XCTUnwrap(PhotoFile(url: edited, kind: .raster))
            let store = XMPStore()
            let baseline = try await store.readJPEG(image)
            let published = try await store.embedJPEG(XMPPatch(rating: .set(4)), in: image, expected: baseline.version)
            let snapshot = try await store.readJPEG(published.image)
            XCTAssertEqual(snapshot.metadata.rating, 4, name)
            let physical = try await store.readEmbedded(edited)
            XCTAssertEqual(physical.rating, 4, name)
        }
    }

    func testPublicJPEGWithCameraXMPAndTrailingNullThroughPublisher() async throws {
        let directory = try requireFixtureDirectory()
        let samples = [
            ("dog_exif_extended_xmp_icc.jpg", "fc67748b1f04aba4ae38476adae70bd9c6157ee0d86db1e93c05aca5815b42e4"),
            ("paris_xmp_trailing_null.jpg", "9292501544eb6e44bc1188efff6d4d9d4e43926789317d5fa84883aad537c91c")
        ]
        let store = XMPStore()
        let patch = XMPPatch(rating: .set(4))
        for (name, hash) in samples {
            let original = try Data(contentsOf: directory.appendingPathComponent(name))
            XCTAssertEqual(SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined(), hash, name)
            let edited = directory.appendingPathComponent("edited-\(name)")
            try original.write(to: edited, options: .atomic)
            let image = try XCTUnwrap(PhotoFile(url: edited, kind: .raster))
            let before = try await store.readJPEG(image)
            let hasExtendedXMP = original.range(of: JPEGExtendedXMP.identifier) != nil
            let originalPacket = try XCTUnwrap(JPEGXMPLayout.readHeaderPacket(edited))
            let originalMakerNote = hasExtendedXMP ? try XCTUnwrap(cameraMakerNote(in: originalPacket)) : nil
            if !hasExtendedXMP {
                XCTAssertTrue(try standardPacketEndsWithNull(in: original))
            }

            if hasExtendedXMP, !JPEGXMPLayout.QualifiedWrites.enabled.contains(.extendedXMP) {
                let sidecar = edited.deletingPathExtension().appendingPathExtension("xmp")
                let existing = try await store.read(sidecar)
                let saved = try await store.apply(patch, to: sidecar, expected: existing.version, sourceFiles: [image])
                XCTAssertEqual(saved.metadata.rating, 4)
                do {
                    _ = try await store.embedJPEG(patch, in: image, expected: before.version)
                    XCTFail("Expected the default writer to keep Extended XMP on the sidecar route")
                } catch let error as XMPStoreError {
                    XCTAssertEqual(error, .unqualifiedJPEGLayout("Extended XMP"))
                }
                XCTAssertEqual(try Data(contentsOf: edited), original)
            } else {
                let published = try await store.embedJPEG(patch, in: image, expected: before.version)
                let readback = try await store.readJPEG(published.image)
                XCTAssertEqual(readback.metadata.rating, 4)
                let written = try Data(contentsOf: edited)
                if hasExtendedXMP {
                    XCTAssertNil(written.range(of: JPEGExtendedXMP.identifier), "The edited packet fits in one APP1 segment")
                    let writtenPacket = try XCTUnwrap(JPEGXMPLayout.readHeaderPacket(edited))
                    XCTAssertEqual(try cameraMakerNote(in: writtenPacket), originalMakerNote)
                } else {
                    XCTAssertTrue(try standardPacketEndsWithNull(in: written))
                }
            }
        }
    }

    private func cameraMakerNote(in packet: Data) throws -> String? {
        try XMPPacket(packet).document.nodes(forXPath: "//*[local-name()='hdrp_makernote'] | //@*[local-name()='hdrp_makernote']")
            .first { $0.uri == "http://ns.google.com/photos/1.0/camera/" }?.stringValue
    }

    private func standardPacketEndsWithNull(in jpeg: Data) throws -> Bool {
        let signature = try XCTUnwrap(jpeg.range(of: Data("http://ns.adobe.com/xap/1.0/\0".utf8)))
        let lengthOffset = signature.lowerBound - 2
        let length = Int(jpeg[lengthOffset]) << 8 | Int(jpeg[lengthOffset + 1])
        return jpeg[lengthOffset + length - 1] == 0
    }

    func testPinnedAndroidFixturesProtectGainMapThroughCodec() throws {
        let directory = try requireFixtureDirectory()
        for name in ["android-xmp.jpg", "android-dual.jpg", "pixel-01.jpg"] {
            let file = directory.appendingPathComponent(name)
            let data = try Data(contentsOf: file)
            let layout = try JPEGXMPLayout(data, qualifiedWrites: [.hdrGainMap, .extendedXMP])
            let before = try XCTUnwrap(layout.packet(in: data))
            let packet = try XMPPacket(before)
            try packet.setTemplateLiteralAttribute(.rating, value: "4")
            let replacement = packet.document.xmlData(options: [.nodePreserveAll])
            let rewritten = try XCTUnwrap(layout.replacingMetadata(replacement, legacyFields: [:], in: data))
            try rewritten.write(to: directory.appendingPathComponent("codec-\(name)"), options: .atomic)
            if name == "pixel-01.jpg" {
                let identifier = try XCTUnwrap(data.range(of: JPEGExtendedXMP.identifier))
                let start = identifier.lowerBound - 4
                let length = Int(data[start + 2]) << 8 | Int(data[start + 3])
                let extent = start..<(start + length + 2)
                XCTAssertEqual(data[extent], rewritten[extent], "The Pixel's opaque camera packet must stay in place")
            }
        }
    }

    func testPinnedAndroidFixturesThroughPublisherWithQualificationFlag() async throws {
        let directory = try requireFixtureDirectory()
        guard JPEGXMPLayout.QualifiedWrites.enabled.isSuperset(of: [.hdrGainMap, .extendedXMP]) else {
            throw XCTSkip("HDR JPEG writes require the qualification flags")
        }
        for name in ["android-xmp.jpg", "android-dual.jpg", "pixel-01.jpg"] {
            let file = directory.appendingPathComponent(name)
            let edited = directory.appendingPathComponent("edited-\(name)")
            try Data(contentsOf: file).write(to: edited, options: .atomic)
            let image = try XCTUnwrap(PhotoFile(url: edited, kind: .raster))
            let store = XMPStore()
            let baseline = try await store.readJPEG(image)
            let growsHeader = name != "pixel-01.jpg"
            let caption = "Frame Review HDR compatibility " + String(repeating: "checks ", count: 400)
            let patch = XMPPatch(rating: .set(4), caption: growsHeader ? .set(caption) : .unchanged)
            let published = try await store.embedJPEG(patch, in: image, expected: baseline.version)
            let written = try await store.readJPEG(published.image)
            XCTAssertEqual(written.metadata.rating, 4, name)
            if growsHeader {
                let grown = try Data(contentsOf: edited)
                XCTAssertGreaterThan(grown.count, try Data(contentsOf: file).count, name)
                XCTAssertEqual(written.metadata.caption, caption, name)
                try grown.write(to: directory.appendingPathComponent("grown-\(name)"), options: .atomic)
                let cleared = try await store.embedJPEG(XMPPatch(caption: .clear), in: published.image, expected: written.version)
                let readback = try await store.readJPEG(cleared.image)
                XCTAssertNil(readback.metadata.caption, name)
            }
        }
    }

    func testAppleLegacyGainMapRemainsSidecarOnly() async throws {
        let directory = try requireFixtureDirectory()
        let file = directory.appendingPathComponent("apple_gainmap_old.jpg")
        let original = try Data(contentsOf: file)
        let edited = directory.appendingPathComponent("sidecar-apple_gainmap_old.jpg")
        try original.write(to: edited, options: .atomic)
        let image = try XCTUnwrap(PhotoFile(url: edited, kind: .raster))
        let request = await ReviewImageRequest(url: edited, revision: image.revision, isRAW: false,
                                               representation: .fit, maximumPixelSize: 512).inspectionRequest()
        let preview = try await MediaPipeline().image(for: request, priority: .visible)
        XCTAssertGreaterThan(preview.pixelWidth, 0)

        let store = XMPStore()
        let sidecar = edited.deletingPathExtension().appendingPathExtension("xmp")
        let baseline = try await store.read(sidecar)
        let patch = XMPPatch(rating: .set(4))
        let saved = try await store.apply(patch, to: sidecar, expected: baseline.version, sourceFiles: [image])
        XCTAssertEqual(saved.metadata.rating, 4)
        let imageVersion = try await store.publishedImageVersion(for: image)
        do {
            _ = try await store.embedJPEG(patch, in: image, expected: imageVersion)
            XCTFail("Expected Apple’s legacy gain map to remain sidecar-only")
        } catch let error as XMPStoreError {
            XCTAssertEqual(error, .multiPictureJPEG)
            XCTAssertTrue(error.usesJPEGSidecarFallback)
        }
        XCTAssertEqual(try Data(contentsOf: edited), original)

        // A registered thumbnail label and corrected primary length cannot make this gain map writable.
        let base = try XCTUnwrap(original.range(of: Data("MPF\0".utf8))).upperBound
        let byteOrder: TIFFByteOrder = original[base] == 0x4d ? .big : .little
        let (auxiliaryEntry, primaryLength) = try original.withUnsafeBytes { data in
            let directory = base + Int(byteOrder.uint32(data, at: base + 4))
            let count = Int(byteOrder.uint16(data, at: directory))
            let entry = try XCTUnwrap((0..<count).map { directory + 2 + 12 * $0 }.first {
                byteOrder.uint16(data, at: $0) == 0xb002
            })
            let auxiliary = base + Int(byteOrder.uint32(data, at: entry + 8)) + 16
            return (auxiliary, UInt32(base) + byteOrder.uint32(data, at: auxiliary + 8))
        }
        var relabeled = original
        relabeled.replaceSubrange(auxiliaryEntry..<(auxiliaryEntry + 4), with: byteOrder.bytes(UInt32(0x0001_0001)))
        relabeled.replaceSubrange((auxiliaryEntry - 12)..<(auxiliaryEntry - 8), with: byteOrder.bytes(primaryLength))
        XCTAssertThrowsError(try JPEGXMPLayout(relabeled, qualifiedWrites: [.extendedXMP, .relocatedMPF, .hdrGainMap])) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedHDRJPEG)
        }
    }
}
