import CryptoKit
import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct RAFRatingTests {
    @Test func readsOnlyRAFCameraRatingAndHonorsAnExplicitSidecarClear() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Camera.RAF")
        let fixture = raf(jpeg(app1: [standardXMP(rating: 4)]))
        try fixture.write(to: image)
        let capture = try await scanCapture(folder)
        let store = XMPStore()

        let embedded = try await store.readEmbedded(image)
        #expect(embedded.rating == 4)
        #expect(embedded.label == nil)
        #expect(try await store.readRating(sidecar: capture.sidecar, embedded: image) == 4)
        let marks = try await store.readReviewMarks(for: [capture])
        #expect(marks.first.flatMap { $0 }?.rating == 4)
        #expect(try await store.readReviewMetadata(for: capture).values.rating == 4)

        let clear = try await store.planCaptureWrite(XMPPatch(rating: .clear), to: capture, policy: .sidecar)
        let saved = try await store.applyCaptureSidecar(clear)
        #expect(saved.projections.isEmpty)
        let updated = try await scanCapture(folder)
        #expect(try await store.readRating(sidecar: updated.sidecar, embedded: image) == 0)
        #expect(try await store.readReviewMetadata(for: updated).values.rating == 0)
        #expect(try await store.readEmbedded(image).rating == 4)
        #expect(try Data(contentsOf: image) == fixture)
    }

    @Test func refusesMalformedAndAmbiguousCameraPackets() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let standard = standardXMP(rating: 4)
        let validJPEG = jpeg(app1: [standard])
        let fixtures: [(name: String, data: Data)] = [
            ("WrongExtension.NEF", raf(validJPEG)),
            ("NotRAF.RAF", validJPEG),
            ("OverlapsHeader.RAF", raf(validJPEG, offset: 80)),
            ("PastEnd.RAF", raf(validJPEG, length: UInt32.max)),
            ("Truncated.RAF", raf(Data(validJPEG.dropLast()))),
            ("Duplicate.RAF", raf(jpeg(app1: [standard, standardXMP(rating: 2)]))),
            ("Extended.RAF", raf(jpeg(app1: [standard, Data("http://ns.adobe.com/xmp/extension/\0extra".utf8)]))),
        ]
        for fixture in fixtures {
            let image = folder.appendingPathComponent(fixture.name)
            try fixture.data.write(to: image)
            #expect(RAFCameraJPEG.readRatingPacket(image) == nil, "\(fixture.name)")
        }

        let store = XMPStore()
        let image = folder.appendingPathComponent("BadRating.RAF")
        try raf(jpeg(app1: [standardXMP(rating: 9)])).write(to: image)
        #expect(try await store.readEmbedded(image).rating == nil)
    }

    @Test func removesOnlyTrailingUTF8PacketPadding() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Padded.RAF")
        let standard = standardXMP(rating: 4)
        try raf(jpeg(app1: [standard + Data([0, 0])])).write(to: image)
        let store = XMPStore()
        #expect(try await store.readEmbedded(image).rating == 4)

        var embeddedNUL = standard
        embeddedNUL.insert(0, at: embeddedNUL.count - 10)
        try raf(jpeg(app1: [embeddedNUL])).write(to: image)
        #expect(RAFCameraJPEG.readRatingPacket(image) == nil)

        let identifier = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        let xml = try #require(String(data: standard.dropFirst(identifier.count), encoding: .utf8))
        let encoded = try #require(xml.data(using: .utf16))
        let widePacket = raf(jpeg(app1: [identifier + encoded]))
        try widePacket.write(to: image)
        #expect(RAFCameraJPEG.readRatingPacket(image) == nil)
        #expect(try Data(contentsOf: image) == widePacket)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_RAF_RATING_FIXTURE"] != nil))
    func readsTheRatingFromThePinnedPublicRAFDerivative() async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_RAF_RATING_FIXTURE"])
        let image = URL(fileURLWithPath: fixture)
        let data = try Data(contentsOf: image, options: .mappedIfSafe)
        #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() ==
                "91135d46dc13ae08520c2a93c6072c64c162d29170b7ac966eadecfcd787cdbf")
        let store = XMPStore()
        #expect(try await store.readEmbedded(image).rating == 4)
        let marks = try await store.readReviewMarks(
            sidecar: image.deletingPathExtension().appendingPathExtension("xmp"), embedded: image
        )
        #expect(marks.rating == 4)
        #expect(PhotoLibrary.originalCaptureText(for: image) == "2024-03-02T17:00:42.27+00:00")
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func scanCapture(_ folder: URL) async throws -> PhotoCapture {
        for try await batch in PhotoLibrary.scan(folder) where batch.isComplete {
            return try #require(batch.captures.first)
        }
        throw CocoaError(.fileReadUnknown)
    }

    private func standardXMP(rating: Int) -> Data {
        Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/">
                <xmp:Rating>\(rating)</xmp:Rating><xmp:Label>Red</xmp:Label>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
    }

    private func jpeg(app1: [Data]) -> Data {
        var data = Data([0xff, 0xd8])
        for payload in app1 {
            data.append(contentsOf: [0xff, 0xe1] + TIFFByteOrder.big.bytes(UInt16(payload.count + 2)))
            data.append(payload)
        }
        data.append(contentsOf: [0xff, 0xc0, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0])
        data.append(contentsOf: [0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0, 0xff, 0xd9])
        return data
    }

    private func raf(_ jpeg: Data, offset: UInt32 = 0x5c, length: UInt32? = nil) -> Data {
        var header = Data("FUJIFILMCCD-RAW ".utf8)
        header.append(Data(repeating: 0, count: 0x54 - header.count))
        header.append(contentsOf: TIFFByteOrder.big.bytes(offset) + TIFFByteOrder.big.bytes(length ?? UInt32(jpeg.count)))
        header.append(jpeg)
        return header
    }
}
