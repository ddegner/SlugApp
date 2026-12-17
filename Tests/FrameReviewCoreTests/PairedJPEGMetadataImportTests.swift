import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct PairedJPEGMetadataImportTests {
    @Test func fillMissingRespectsRawMetadataAndSidecarClears() async throws {
        try await withPair(
            raw: "<photoshop:Credit>RAW credit</photoshop:Credit>",
            sidecar: """
                <xmp:Rating>0</xmp:Rating><xmp:Label/>
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default"/></rdf:Alt></dc:description>
                """,
            jpeg: """
                <xmp:Rating>5</xmp:Rating><xmp:Label>Blue</xmp:Label>
                <photoshop:Credit>JPEG credit</photoshop:Credit>
                <photoshop:Headline>JPEG headline</photoshop:Headline>
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">JPEG caption</rdf:li></rdf:Alt></dc:description>
                <dc:creator><rdf:Seq><rdf:li>Reporter</rdf:li><rdf:li>Contributor</rdf:li></rdf:Seq></dc:creator>
                """
        ) { capture in
            let store = XMPStore()
            let source = try #require(capture.raster)
            let originalRaw = try Data(contentsOf: capture.primary.url)
            let originalJPEG = try Data(contentsOf: source.url)
            let plan = try await store.planPairedJPEGMetadataImport(.fillMissing, to: capture, policy: .sidecarAndJPEG)
            #expect(Set(plan.changes.map(\.field)) == ["Byline", "Headline"])
            #expect(plan.changes.first { $0.field == "Byline" }?.after == "Reporter, Contributor")
            #expect(try await store.read(capture.sidecar).metadata.headline == nil)
            let saved = try await store.applyCaptureSidecar(plan.write)
            #expect(saved.projections.isEmpty)
            #expect(saved.snapshot.metadata.headline == "JPEG headline")
            #expect(saved.snapshot.metadata.rating == 0)
            #expect(saved.snapshot.metadata.caption == "")
            #expect(saved.snapshot.hasExplicitLabel)
            let packet = try XMPPacket(Data(contentsOf: capture.sidecar))
            #expect(try packet.document.nodes(forXPath: "//*[local-name()='creator']/*/*").map(\.stringValue) ==
                    ["Reporter", "Contributor"])
            #expect(saved.snapshot.metadata.credit == nil)
            #expect(try Data(contentsOf: capture.primary.url) == originalRaw)
            #expect(try Data(contentsOf: source.url) == originalJPEG)
        }
    }

    @Test func overwritePreservesUnspecifiedFieldsAndReplaysFractionalAndLocalizedValues() async throws {
        try await withPair(
            raw: """
                <xmp:Rating>1</xmp:Rating><photoshop:Credit>RAW credit</photoshop:Credit>
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">RAW caption</rdf:li></rdf:Alt></dc:description>
                """,
            sidecar: """
                <xmp:Rating>3</xmp:Rating><photoshop:Credit>Keep this</photoshop:Credit>
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Saved caption</rdf:li></rdf:Alt></dc:description>
                """,
            jpeg: """
                <xmp:Rating>4.5</xmp:Rating>
                <dc:description><rdf:Alt><rdf:li xml:lang="fr">Légende importée</rdf:li></rdf:Alt></dc:description>
                """
        ) { capture in
            let store = XMPStore()
            let source = try #require(capture.raster)
            let originalJPEG = try Data(contentsOf: source.url)
            let plan = try await store.planPairedJPEGMetadataImport(.overwritePopulated, to: capture, policy: .sidecarRAWAndJPEG)
            #expect(Set(plan.changes.map(\.field)) == ["Rating", "Caption"])
            let saved = try await store.applyCaptureSidecar(plan.write)
            #expect(saved.snapshot.metadata.ratingText == "4.5")
            #expect(saved.snapshot.metadata.caption == "Saved caption")
            #expect(saved.snapshot.metadata.credit == "Keep this")
            let packet = try XMPPacket(Data(contentsOf: capture.sidecar))
            #expect(try packet.document.nodes(forXPath: "//*[@xml:lang='fr']").first?.stringValue == "Légende importée")
            let projection = try #require(saved.projections.first)
            #expect(saved.projections.map(\.image) == [capture.primary])
            let decoded = try JSONDecoder().decode(CaptureMetadataProjection.self, from: JSONEncoder().encode(projection))
            #expect(decoded == projection)
            let changed = try await store.applyCaptureProjection(decoded, capture: capture)
            let raw = try await store.readDNG(changed)
            #expect(raw.metadata.ratingText == "4.5")
            #expect(raw.metadata.caption == "RAW caption")
            #expect(raw.metadata.credit == "RAW credit")
            #expect(try Data(contentsOf: source.url) == originalJPEG)
        }
    }

    @Test(arguments: [PhotoFile.Kind.raw, .raster, .xmp])
    func changedSourceOrSidecarInvalidatesTheImport(_ kind: PhotoFile.Kind) async throws {
        try await withPair(raw: "", sidecar: "", jpeg: "<photoshop:Headline>JPEG headline</photoshop:Headline>") { capture in
            let store = XMPStore()
            let plan = try await store.planPairedJPEGMetadataImport(.fillMissing, to: capture, policy: .sidecarAndJPEG)
            let changed = try #require(capture.files.first { $0.kind == kind })
            let edit = try Data(contentsOf: changed.url) + Data(" ".utf8)
            try edit.write(to: changed.url)
            await #expect(throws: XMPSidecarWriteFailure.self) {
                _ = try await store.applyCaptureSidecar(plan.write)
            }
            #expect(try await store.read(capture.sidecar).metadata.headline == nil)
        }
    }

    @Test func importsPhysicalLegacyIIMWithoutTreatingEXIFArtistAsEditorial() async throws {
        let artist = Data("Camera Owner\0".utf8)
        let tiff = Data([
            0x4d, 0x4d, 0, 42, 0, 0, 0, 8,
            0, 1, 1, 0x3b, 0, 2, 0, 0, 0, UInt8(artist.count), 0, 0, 0, 26, 0, 0, 0, 0
        ]) + artist
        let exif = try JPEGTestFixture.segment(0xe1, payload: Data("Exif\0\0".utf8) + tiff)
        let text = Data("Physical IIM headline".utf8)
        let iim = Data([0x1c, 2, 105, 0, UInt8(text.count)]) + text
        let resource = Data("8BIM".utf8) + Data([0x04, 0x04, 0, 0, 0, 0, 0, UInt8(iim.count)]) + iim
            + Data(count: iim.count % 2)
        let iptc = try JPEGTestFixture.segment(0xed, payload: Data(JPEGIPTC.photoshopIdentifier) + resource)
        try await withPair(raw: "", sidecar: "", jpeg: nil, segments: [exif, iptc]) { capture in
            let store = XMPStore()
            let plan = try await store.planPairedJPEGMetadataImport(.fillMissing, to: capture, policy: .sidecarAndJPEG)
            #expect(plan.changes.map(\.field) == ["Headline"])
            let saved = try await store.applyCaptureSidecar(plan.write)
            #expect(saved.snapshot.metadata.headline == "Physical IIM headline")
            #expect(saved.snapshot.metadata.creator == nil)
        }
    }

    private func withPair(
        raw: String, sidecar: String, jpeg: String?, segments: [Data] = [], _ body: (PhotoCapture) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "frame-review-jpeg-import-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try DNGFixture(order: .little).file(packet: packet(raw)).write(to: directory.appending(path: "Pair.dng"))
        let xmp = try jpeg.map { try JPEGTestFixture.xmpSegment(packet($0)) }
        let image = try JPEGTestFixture.inserting((xmp.map { [$0] } ?? []) + segments, in: makeJPEG())
        try image.write(to: directory.appending(path: "Pair.jpg"))
        try packet(sidecar).write(to: directory.appending(path: "Pair.xmp"))
        for try await scan in PhotoLibrary.scan(directory) where scan.isComplete {
            let capture = try #require(scan.captures.first)
            try #require(capture.isPair)
            try await body(capture)
            return
        }
        Issue.record("No complete scan")
    }

    private func packet(_ properties: String) -> Data {
        Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                  xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
                \(properties)
              </rdf:Description>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
    }

    private func makeJPEG() throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }
}
