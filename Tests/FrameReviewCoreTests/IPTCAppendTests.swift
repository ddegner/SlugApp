import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameReviewCore

@MainActor
final class IPTCAppendTests: XCTestCase {
    func testAppendingKeepsExistingListQualifiersAndUnknownRecordMembers() async throws {
        try await withFixture { sidecar in
            try Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:ps="http://ns.adobe.com/photoshop/1.0/"
                xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmlns:other="https://example.test/opaque/">
                <ps:CaptionWriter>Original Desk</ps:CaptionWriter>
                <ext:PersonInImage>
                  <rdf:Bag other:Role="Assignment">
                    <rdf:li other:Identity="existing-id">Existing Person</rdf:li>
                  </rdf:Bag>
                </ext:PersonInImage>
                <ext:LocationShown><rdf:Bag>
                  <rdf:li rdf:parseType="Resource">
                    <ext:City>Cambridge</ext:City>
                    <other:ArchiveKey>reference-42</other:ArchiveKey>
                  </rdf:li>
                </rdf:Bag></ext:LocationShown>
              </rdf:Description>
            </rdf:RDF>
            """.utf8).write(to: sidecar)
            let store = XMPStore()
            let initial = try await store.read(sidecar)
            let saved = try await store.apply(XMPPatch(iptcAppends: [
                .captionWriter: .text("Jones, Morgan"),
                .personsShown: .list(["Existing Person", "Adding One", " ", "Adding One"]),
                .locationsShown: .records([IPTCRecord(fields: [.locationCity: .text("Boston")])])
            ]), to: sidecar, expected: initial.version)

            XCTAssertEqual(saved.metadata.iptc[.captionWriter], .text("Original Desk; Jones, Morgan"))
            XCTAssertEqual(saved.metadata.iptc[.personsShown], .list(["Existing Person", "Adding One"]))
            XCTAssertEqual(saved.metadata.iptc[.locationsShown], .records([
                IPTCRecord(fields: [.locationCity: .text("Cambridge")]), IPTCRecord(fields: [.locationCity: .text("Boston")])
            ]))
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name()='Role']").map(\.stringValue), ["Assignment"])
            XCTAssertEqual(try document.nodes(forXPath: "//@*[local-name()='Identity']").map(\.stringValue), ["existing-id"])
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name()='ArchiveKey']").map(\.stringValue), ["reference-42"])
            let repeated = try await store.apply(XMPPatch(iptcAppends: [.personsShown: .list(["Adding One"])]),
                                                 to: sidecar, expected: saved.version)
            XCTAssertEqual(repeated, saved)
        }
    }

    func testAppendInheritsEmbeddedFieldsAndUpdatesJPEGWithoutCollapsingWriterNames() async throws {
        try await withFixture { sidecar in
            let jpeg = sidecar.deletingPathExtension().appendingPathExtension("jpg")
            try writeJPEG(to: jpeg, legacyWriters: ["First Desk", "Second Desk"])
            let image = try XCTUnwrap(PhotoFile(url: jpeg, kind: .raster))
            let store = XMPStore()
            let empty = try await store.readJPEG(image)
            let seeded = try await store.embedJPEG(XMPPatch(iptc: [
                .captionWriter: .set(.text("First Desk, Second Desk")), .personsShown: .set(.list(["Camera Person"]))
            ]), in: image, expected: empty.version)
            let original = try Data(contentsOf: jpeg)
            let append = XMPPatch(iptcAppends: [.captionWriter: .text("Jones, Morgan"), .personsShown: .list(["New Person"])])
            let copiedPacket = try XCTUnwrap(XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: jpeg))
            let copiedMetadata = try XMPPacket(copiedPacket).metadata()
            XCTAssertEqual(copiedMetadata.iptc[.captionWriter], .text("First Desk, Second Desk; Jones, Morgan"))
            XCTAssertEqual(copiedMetadata.iptc[.personsShown], .list(["Camera Person", "New Person"]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
            let absent = try await store.read(sidecar)
            let inherited = try await store.apply(append, to: sidecar, expected: absent.version, inheritingKeywordsFrom: seeded.image)
            XCTAssertEqual(inherited.metadata, copiedMetadata)
            XCTAssertEqual(try Data(contentsOf: jpeg), original)

            let explicitlyEmpty = try await store.apply(XMPPatch(iptc: [.captionWriter: .clear, .personsShown: .clear]),
                                                        to: sidecar, expected: inherited.version)
            let afterClear = try await store.apply(append, to: sidecar, expected: explicitlyEmpty.version, inheritingKeywordsFrom: seeded.image)
            XCTAssertEqual(afterClear.metadata.iptc[.captionWriter], .text("Jones, Morgan"))
            XCTAssertEqual(afterClear.metadata.iptc[.personsShown], .list(["New Person"]))

            let embedded = try await store.embedJPEG(append, in: seeded.image, expected: seeded.snapshot.version)
            XCTAssertEqual(embedded.snapshot.metadata, copiedMetadata)
            let embeddedData = try Data(contentsOf: jpeg)
            for name in ["First Desk", "Second Desk", "Jones, Morgan"] {
                XCTAssertNotNil(embeddedData.range(of: legacyWriterDataset(name)))
            }
            XCTAssertNil(embeddedData.range(of: legacyWriterDataset("First Desk, Second Desk")))

            _ = try await store.embedJPEG(XMPPatch(iptc: [.captionWriter: .set(.text("Other, Desk; Updated Writer"))]),
                                         in: embedded.image, expected: embedded.snapshot.version)
            let replaced = try Data(contentsOf: jpeg)
            XCTAssertNotNil(replaced.range(of: legacyWriterDataset("Other, Desk")))
            XCTAssertNotNil(replaced.range(of: legacyWriterDataset("Updated Writer")))
            XCTAssertNil(replaced.range(of: legacyWriterDataset("First Desk")))
        }
    }

    func testConflictingOrUnsupportedAppendsFailWithoutPublishingAndCodableStillReadsOldPatches() async throws {
        let old = XMPPatch(iptc: [.personsShown: .set(.list(["Before"]))])
        let legacyData = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("storedIPTCAppends"))
        XCTAssertEqual(try JSONDecoder().decode(XMPPatch.self, from: legacyData), old)
        let modern = XMPPatch(iptcAppends: [.personsShown: .list(["After"])])
        XCTAssertEqual(try JSONDecoder().decode(XMPPatch.self, from: JSONEncoder().encode(modern)), modern)

        try await withFixture { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            let seeded = try await store.apply(old, to: sidecar, expected: start.version)
            let bytes = try Data(contentsOf: sidecar)
            for (patch, error) in [
                (XMPPatch(iptc: [.personsShown: .clear], iptcAppends: [.personsShown: .list(["After"])]),
                 XMPStoreError.unsupportedProperty("Iptc4xmpExt:PersonInImage")),
                (XMPPatch(iptcAppends: [.city: .text("After")]), XMPStoreError.unsupportedProperty("photoshop:City")),
                (XMPPatch(iptcAppends: [.personsShown: .list(["Invalid\u{0}"])]), XMPStoreError.invalidText)
            ] {
                do {
                    _ = try await store.apply(patch, to: sidecar, expected: seeded.version)
                    XCTFail("Invalid append must fail")
                } catch let failure as XMPStoreError {
                    XCTAssertEqual(failure, error)
                }
                XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
            }
        }
    }

    private func writeJPEG(to url: URL, legacyWriters: [String]) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let iim = legacyWriters.reduce(into: Data()) { $0.append(legacyWriterDataset($1)) }
        var resource = Data("Photoshop 3.0\0".utf8) + Data("8BIM".utf8) + Data([4, 4, 0, 0])
        withUnsafeBytes(of: UInt32(iim.count).bigEndian) { resource.append(contentsOf: $0) }
        resource.append(iim)
        if !iim.count.isMultiple(of: 2) { resource.append(0) }
        let iptc = try JPEGTestFixture.segment(0xed, payload: resource)
        let jpeg = try Data(contentsOf: url)
        try JPEGTestFixture.inserting([iptc], in: jpeg).write(to: url)
    }

    private func legacyWriterDataset(_ name: String) -> Data {
        Data([0x1c, 2, 122, 0, UInt8(name.utf8.count)] + name.utf8)
    }

    private func withFixture(_ body: (URL) async throws -> Void) async throws {
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory.appendingPathComponent("Capture.xmp"))
    }
}
