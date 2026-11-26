import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore

struct NEFCaptionInheritanceTests {
    private static let fixtureDirectory = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF_DIR"]
    private static let cameraCaption = "Camera description"
    private static let physicalCaption = "Physical XMP caption"
    private static let pairedCaption = "Paired JPEG caption"

    @Test(.enabled(if: fixtureDirectory != nil), arguments: [true, false])
    func plannedCaptionMatchesFrameDetailsOnPairedD750(withPhysicalCaption: Bool) async throws {
        let samples = URL(filePath: try #require(Self.fixtureDirectory), directoryHint: .isDirectory)
        let original = try Data(contentsOf: samples.appending(path: "Nikon-898.NEF"))
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "frame-review-nef-caption-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let nef = folder.appending(path: "Frame.NEF")
        let jpeg = folder.appending(path: "Frame.JPG")
        let rawBytes = try withPhysicalCaption ? d750WithConflictingCaptions(original) : original
        try rawBytes.write(to: nef)
        try writePairedJPEG(to: jpeg)
        let jpegBytes = try Data(contentsOf: jpeg)

        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { captures = scan.captures }
        let capture = try #require(captures.first)
        let paired = try #require(capture.raster)
        #expect(capture.isPair)
        #expect(capture.primary.kind == .raw)
        #expect(capture.primary.url.pathExtension == "NEF")

        let store = XMPStore()
        let expectedBefore = withPhysicalCaption ? Self.physicalCaption : nil
        let addition = " + batch edit"
        let patch = XMPPatch(caption: .set(addition), captionPlacement: .append)
        let expectedAfter = (expectedBefore ?? "") + addition
        #expect(try await store.readEmbedded(capture.primary.url).caption == expectedBefore)
        #expect(try await store.readEmbedded(paired.url).caption == Self.pairedCaption)

        let sampled = try await store.planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: capture.primary,
            validatingCapture: capture, includePreview: true
        )
        let preview = try #require(sampled.preview)
        #expect(preview.before.caption == expectedBefore)
        #expect(preview.after.caption == expectedAfter)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))

        // Already prepared transfer rows retain their old resolver and byte interpretation.
        let replayBytes = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: capture.sidecar, sourceImage: capture.primary.url
        ))
        let replayCaption = try XMPPacket(replayBytes).metadata().caption
        #expect(replayCaption == (withPhysicalCaption ? Self.cameraCaption : "") + addition)

        let unsampled = try await store.planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: capture.primary,
            validatingCapture: capture
        )
        let saved = try await store.apply(unsampled)
        #expect(saved.metadata.caption == expectedAfter)

        if withPhysicalCaption {
            _ = try await store.apply(XMPPatch(caption: .set("")), to: capture.sidecar, expected: saved.version)
            let explicitEmpty = try await store.planSidecarWrite(
                patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: capture.primary,
                validatingCapture: capture, includePreview: true
            )
            #expect(explicitEmpty.preview?.before.caption == "")
            #expect(explicitEmpty.preview?.after.caption == addition)
        }
        #expect(try Data(contentsOf: nef) == rawBytes)
        #expect(try Data(contentsOf: jpeg) == jpegBytes)
    }

    private func d750WithConflictingCaptions(_ original: Data) throws -> Data {
        // Reuse the D750's 37-byte Artist allocation for ImageDescription. Keep offsets
        // and tag order intact, then fill the existing writable tag-700 packet slot.
        let order = TIFFByteOrder.little
        try #require(original.prefix(8) == Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]))
        let count = original.withUnsafeBytes { Int(order.uint16($0, at: 8)) }
        let range = 10..<(10 + count * 12)
        try #require(range.upperBound <= original.count)
        var entries = stride(from: range.lowerBound, to: range.upperBound, by: 12)
            .map { original.subdata(in: $0..<($0 + 12)) }
        func tag(_ entry: Data) -> UInt16 { entry.withUnsafeBytes { order.uint16($0, at: 0) } }
        let artist = try #require(entries.firstIndex { tag($0) == 315 })
        var description = entries.remove(at: artist)
        let (type, capacity, offset) = description.withUnsafeBytes {
            (order.uint16($0, at: 2), Int(order.uint32($0, at: 4)), Int(order.uint32($0, at: 8)))
        }
        let cameraBytes = Data(Self.cameraCaption.utf8)
        try #require(type == 2 && capacity == 37 && cameraBytes.count < capacity && offset + capacity <= original.count)
        let insertion = try #require(entries.firstIndex { tag($0) > 270 })
        description.replaceSubrange(0..<2, with: order.bytes(UInt16(270)))
        entries.insert(description, at: insertion)
        var changed = original
        changed.replaceSubrange(range, with: entries.joined())
        changed.replaceSubrange(offset..<(offset + capacity), with: cameraBytes + Data(count: capacity - cameraBytes.count))
        let packet = Data("""
            <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">
              <rdf:Description rdf:about="">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(Self.physicalCaption)</rdf:li></rdf:Alt></dc:description>
              </rdf:Description>
            </rdf:RDF>
            <?xpacket end="w"?>
            """.utf8)
        return try NikonRAWXMPLayout(changed).replacingPacket(packet, in: changed)
    }

    private func writePairedJPEG(to url: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let editorial = [kCGImagePropertyIPTCCaptionAbstract: Self.pairedCaption] as CFDictionary
        CGImageDestinationAddImage(encoder, image, [kCGImagePropertyIPTCDictionary: editorial] as CFDictionary)
        try #require(CGImageDestinationFinalize(encoder))
    }
}
