import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct JPEGHeaderReadTests {
    @Test func jpegHeaderUsesTheSameSourceContract() throws {
        try withDirectory { directory in
            let jpeg = try JPEGTestFixture.inserting([JPEGTestFixture.xmpSegment(packet)], in: baselineJPEG())
            let url = directory.appending(path: "header.jpg")
            try jpeg.write(to: url)
            let buffered = try JPEGXMPLayout.readHeaderMetadata(MetadataBuffer(bytes: jpeg))?.packet
            #expect(buffered == packet)
            #expect(try JPEGXMPLayout.readHeaderPacket(url) == buffered)
        }
    }

    @Test(arguments: ["about", "rdf:about"])
    func localReviewReadsOneLegacyJPEGSubjectAcrossDescriptions(_ about: String) async throws {
        let folder = testTemporaryDirectory.appendingPathComponent("FrameReviewLegacyJPEG-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let subject = "uuid:8a412e0d-8812-4f58-b232-23048d4cd4b1"
        let xmp = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                     xmlns:x="http://ns.adobe.com/xap/1.0/" xmlns:p="http://ns.adobe.com/photoshop/1.0/"
                     xmlns:dc="http://purl.org/dc/elements/1.1/">
              <rdf:Description \(about)="\(subject)" x:Rating="4"/>
              <rdf:Description \(about)="\(subject)" p:Credit="Photo desk">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Portfolio caption</rdf:li></rdf:Alt></dc:description>
                <dc:creator><rdf:Seq><rdf:li>First</rdf:li><rdf:li>Second</rdf:li></rdf:Seq></dc:creator>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        let jpeg = try JPEGTestFixture.inserting([JPEGTestFixture.xmpSegment(xmp)], in: baselineJPEG())
        let url = folder.appendingPathComponent("Portfolio.jpg")
        try jpeg.write(to: url)
        let image = try #require(PhotoFile(url: url, kind: .raster))
        let capture = PhotoCapture(id: url.path, files: [image], directory: folder,
                                   storageStem: "Portfolio", hasAmbiguousCompanions: false)
        let store = XMPStore()
        for order in [MetadataReadOrder.default, .jpegSidecarRAW] {
            let review = try await store.readReviewMetadata(for: capture, readOrder: order)
            #expect(review.values.caption == "Portfolio caption")
            #expect(review.values.credit == "Photo desk")
            #expect(review.values.rating == 4)
        }
        let marks = try await store.readReviewMarks(for: [capture])
        #expect((marks.first ?? nil)?.rating == 4)
        let editorial = try await store.readEditorialMetadataSnapshot(for: capture)
        #expect(editorial.creators == ["First", "Second"])
        #expect(try Data(contentsOf: url) == jpeg)
    }

    @Test(arguments: [true, false])
    func localJPEGReviewKeepsXMPWhenLegacyIPTCFails(_ validPadding: Bool) async throws {
        let directory = testTemporaryDirectory.appendingPathComponent("FrameReviewPaddedIPTC-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let resource = try legacyDateSegment(tail: [validPadding ? 0 : 1])
        let jpeg = try JPEGTestFixture.inserting([resource, JPEGTestFixture.xmpSegment(packet)], in: baselineJPEG())
        let url = directory.appendingPathComponent("Legacy.jpg")
        try jpeg.write(to: url)
        let image = try #require(PhotoFile(url: url, kind: .raster))
        let capture = PhotoCapture(id: url.path, files: [image], directory: directory,
                                   storageStem: "Legacy", hasAmbiguousCompanions: false)
        let store = XMPStore()
        let editorialDate: IPTCValue? = validPadding ? .text("2001-02-03") : nil
        for order in [MetadataReadOrder.default, .jpegSidecarRAW] {
            let review = try await store.readReviewMetadata(for: capture, readOrder: order)
            #expect(review.values.headline == "Original")
            #expect(review.values.iptc[.dateCreated] == editorialDate)
            #expect(review.hasUnreadableJPEGIPTC == !validPadding)
            #expect(review.sidecarWriteError == nil)
        }
        let selection = try await store.readSelectionEditorialMetadata(for: capture)
        #expect(selection.values.headline == "Original")
        #expect(selection.values.iptc[.dateCreated] == editorialDate)
        #expect(try Data(contentsOf: url) == jpeg)
    }

    @Test func readsAndRewritesAnEightBitExtendedSequentialJPEG() throws {
        try withDirectory { directory in
            let source = try JPEGTestFixture.inserting([exifSegment(), JPEGTestFixture.xmpSegment(packet)], in: baselineJPEG())
            let frame = try #require(source.range(of: Data([0xFF, 0xC0])))
            var extended = source
            extended[frame.lowerBound + 1] = 0xC1
            let image = directory.appendingPathComponent("Extended.jpg")
            try extended.write(to: image)

            #expect(try JPEGXMPLayout.readHeaderPacket(image) == packet)
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == captureTime)
            let replacement = Data(String(decoding: packet, as: UTF8.self).replacingOccurrences(of: "Original", with: "Edited").utf8)
            let layout = try JPEGXMPLayout(extended)
            let edited = try layout.replacingMetadata(replacement, legacyFields: [:], in: extended)
            let output = try #require(edited)
            #expect(try JPEGXMPLayout(output).packet(in: output) == replacement)
            let originalScan = try #require(extended.range(of: Data([0xFF, 0xDA])))
            let outputScan = try #require(output.range(of: Data([0xFF, 0xDA])))
            #expect(extended[originalScan.lowerBound...] == output[outputScan.lowerBound...])
            let encoded = try #require(CGImageSourceCreateWithData(output as CFData, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(encoded, 0, nil))
            #expect(decoded.width == 16)
            #expect(decoded.height == 8)
        }
    }

    @Test func readsPhysicalMetadataBeyondSixteenMiBOfUnrelatedSegments() throws {
        try withDirectory { directory in
            let baseline = try baselineJPEG()
            let filler = try JPEGTestFixture.segment(0xE2, payload: Data(repeating: 0xA5, count: 65_533))
            let count = 258
            #expect(filler.count * count > 16 * 1024 * 1024)
            var contents = Data(baseline.prefix(2))
            contents.reserveCapacity(filler.count * count + baseline.count + 512)
            for _ in 0..<count { contents.append(filler) }
            contents.append(try exifSegment())
            contents.append(try JPEGTestFixture.xmpSegment(packet))
            contents.append(try legacyDateSegment())
            contents.append(baseline.dropFirst(2))
            let image = directory.appendingPathComponent("LargeHeader.jpg")
            try contents.write(to: image)

            #expect(try JPEGXMPLayout.readHeaderPacket(image) == packet)
            let metadata = try JPEGXMPLayout.readHeaderMetadata(image)
            #expect(metadata?.packet == packet)
            #expect(metadata?.legacyEditorial[.dateCreated] == .text("2001-02-03"))
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == captureTime)
        }
    }

    @Test func rejectsCaptureMetadataWithoutACompleteScanHeader() throws {
        try withDirectory { directory in
            let baseline = try baselineJPEG()
            let valid = JPEGTestFixture.inserting(try [exifSegment(), JPEGTestFixture.xmpSegment(packet)], in: baseline)
            let scan = try #require(valid.range(of: Data([0xFF, 0xDA])))
            var wrongScanLength = valid
            wrongScanLength.replaceSubrange((scan.lowerBound + 2)..<(scan.lowerBound + 4), with: [0, 3])
            let noFrame = JPEGTestFixture.inserting(
                try [exifSegment(), JPEGTestFixture.xmpSegment(packet)],
                in: Data([0xFF, 0xD8]) + valid[scan.lowerBound...]
            )
            let cases = [Data(valid.prefix(scan.upperBound)), wrongScanLength, noFrame]
            for (index, data) in cases.enumerated() {
                let image = directory.appendingPathComponent("Incomplete_\(index).jpg")
                try data.write(to: image)
                #expect((try? JPEGXMPLayout.readHeaderPacket(image)) == nil, "Fixture \(index)")
                #expect((try? JPEGXMPLayout.readHeaderMetadata(image)) == nil, "Fixture \(index)")
                #expect(PhotoLibrary.captureDateCreatedText(for: image) == nil, "Fixture \(index)")
            }
        }
    }

    @Test func largePhotoshopResourcesLeaveStandardXMPAvailable() throws {
        try withDirectory { directory in
            let signature = JPEGIPTC.photoshopIdentifier
            let payload = Data(signature) + Data(repeating: 0xA5, count: 65_533 - signature.count)
            let filler = try JPEGTestFixture.segment(0xED, payload: payload)
            var segments = Array(repeating: filler, count: 258)
            segments.append(try JPEGTestFixture.xmpSegment(packet))
            let image = directory.appendingPathComponent("LargePhotoshopResources.jpg")
            try JPEGTestFixture.inserting(segments, in: baselineJPEG()).write(to: image)
            let metadata = try JPEGXMPLayout.readHeaderMetadata(image)
            #expect(metadata?.packet == packet)
            #expect(metadata?.legacyEditorial.isEmpty == true)
        }
    }

    @Test func refusesDuplicateExifIndependentlyOfTheStandardXMPPacket() throws {
        try withDirectory { directory in
            let exif = try exifSegment()
            let filler = try JPEGTestFixture.segment(0xE2, payload: Data(repeating: 0xA5, count: 65_533))
            let contents = try JPEGTestFixture.inserting(
                [exif, filler, JPEGTestFixture.xmpSegment(packet), exif], in: baselineJPEG()
            )
            let image = directory.appendingPathComponent("DuplicateExif.jpg")
            try contents.write(to: image)
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == nil)
            #expect(try JPEGXMPLayout.readHeaderPacket(image) == packet)
        }
    }

    private let captureTime = "2024-02-29T23:02:57"
    private let packet = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:Headline="Original"/>
        </rdf:RDF>
        """.utf8)

    private func baselineJPEG() throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        var jpeg = Data(referencing: data)
        // ImageIO may emit its own undated EXIF segment, even with no input metadata.
        if let nativeExif = jpeg.range(of: Data("Exif\0\0".utf8)) {
            let start = nativeExif.lowerBound - 4
            try #require(start >= 2 && jpeg[start..<(start + 2)].elementsEqual([0xFF, 0xE1]))
            let length = Int(jpeg[start + 2]) << 8 | Int(jpeg[start + 3])
            jpeg.removeSubrange(start..<(start + 2 + length))
        }
        return jpeg
    }

    private func exifSegment() throws -> Data {
        let tiff = Data([
            0x49, 0x49, 42, 0, 8, 0, 0, 0, // Little-endian TIFF, IFD0 at byte 8.
            1, 0, 0x69, 0x87, 4, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0, // ExifIFD pointer.
            1, 0, 3, 0x90, 2, 0, 20, 0, 0, 0, 44, 0, 0, 0, 0, 0, 0, 0 // DateTimeOriginal pointer.
        ]) + Data("2024:02:29 23:02:57\0".utf8)
        return try JPEGTestFixture.segment(0xE1, payload: Data("Exif\0\0".utf8) + tiff)
    }

    private func legacyDateSegment(tail: [UInt8] = []) throws -> Data {
        let iim = Data([0x1C, 2, 55, 0, 8]) + Data("20010203".utf8) + Data(tail)
        let resourceHeader = Data("8BIM".utf8) + Data([0x04, 0x04, 0, 0, 0, 0, 0, UInt8(iim.count)])
        let padding = Data(repeating: 0, count: iim.count % 2)
        let photoshop = Data("Photoshop 3.0\0".utf8) + resourceHeader + iim + padding
        return try JPEGTestFixture.segment(0xED, payload: photoshop)
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = testTemporaryDirectory.appendingPathComponent("FrameReviewJPEGHeader-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
