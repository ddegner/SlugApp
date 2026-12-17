import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@MainActor
final class IPTCLegacyDateTests: XCTestCase {
    func testDateProjectionPreservesCalendarAndClockPrecision() {
        let projections: [(String?, IPTCLegacyDate.Projection, IPTCLegacyDate.Projection)] = [
            (nil, .clear, .clear),
            ("", .clear, .clear),
            ("1918", .set("19180000"), .clear),
            ("1918-11", .set("19181100"), .clear),
            ("1918-11-11", .set("19181111"), .clear),
            ("2000-02-29T06:16:17.125-03:30", .set("20000229"), .set("061617-0330")),
            ("2024-02-29T23:59Z", .set("20240229"), .set("235900+0000")),
            ("2026-12-31T01:59:05+05:45", .set("20261231"), .set("015905+0545")),
            ("2026-12-31T01:59:05", .set("20261231"), .unrepresentable),
            ("1900-02-29", .unrepresentable, .unrepresentable),
            ("2026-04-31", .unrepresentable, .unrepresentable),
            ("2026-00-10", .unrepresentable, .unrepresentable),
            ("2026-11T12:00Z", .unrepresentable, .unrepresentable),
            ("2026-12-31T24:00Z", .unrepresentable, .unrepresentable),
            ("2026-12-31T12:00+00:60", .unrepresentable, .unrepresentable),
            ("2026-12-31T12:00:60Z", .unrepresentable, .unrepresentable)
        ]
        for (value, date, time) in projections {
            let projected = IPTCLegacyDate.project(value)
            XCTAssertEqual(projected.date, date, "\(value ?? "nil") date")
            XCTAssertEqual(projected.time, time, "\(value ?? "nil") time")
        }
    }

    func testLegacyDateReadPreservesKnownPrecisionAndOriginalFormattedInput() {
        XCTAssertEqual(IPTCLegacyDate.xmpValue(date: "19180000", time: nil), "1918")
        XCTAssertEqual(IPTCLegacyDate.xmpValue(date: "19181100", time: "120000+0100"), "1918-11")
        XCTAssertEqual(IPTCLegacyDate.xmpValue(date: "20000229", time: "061617-0330"), "2000-02-29T06:16:17-03:30")
        XCTAssertEqual(IPTCLegacyDate.xmpValue(date: "20261125", time: "062817"), "2026-11-25T06:28:17")
        XCTAssertEqual(IPTCLegacyDate.xmpValue(date: "20261125", time: "062817+0060"), "2026-11-25")
        XCTAssertEqual(IPTCLegacyDate.xmpValue(date: "2026-11-25T06:28:17", time: nil), "2026-11-25T06:28:17")
        XCTAssertNil(IPTCLegacyDate.xmpValue(date: "19000229", time: nil))
        XCTAssertNil(IPTCLegacyDate.xmpValue(date: "00000000", time: nil))
        XCTAssertNil(IPTCLegacyDate.xmpValue(date: "19180011", time: nil))
        XCTAssertNil(IPTCLegacyDate.read(date: "2026-11-25T06:28:17", time: nil))
    }

    func testPhysicalEditorialDateBeatsEXIFAndAnExplicitXMPDateBeatsBoth() async throws {
        let captureDate = "2022:05:07 10:12:26"
        let cases: [([UInt8: String], String?, String?)] = [
            ([:], nil, nil),
            ([62: "20351118", 63: "010203-0700"], nil, nil),
            ([55: "20201231", 60: "010203-0700"], nil, "2020-12-31T01:02:03-07:00"),
            ([55: "19181100"], nil, "1918-11"),
            ([55: "19180000"], nil, "1918"),
            ([55: "20201231", 60: "010203-0700"], "2023-02-01T09:10:11.25+09:30", "2023-02-01T09:10:11.25+09:30"),
            ([55: "20201231", 60: "010203-0700"], "", "")
        ]
        for (datasets, xmpDate, expected) in cases {
            try await withJPEG(datasets: datasets, captureDate: captureDate, xmpDate: xmpDate) { image in
                XCTAssertEqual(PhotoLibrary.captureDateCreatedText(for: image.url), "2022-05-07T10:12:26")
                let metadata = try await XMPStore().readEmbedded(image.url)
                XCTAssertEqual(metadata.iptc[.dateCreated], expected.map(IPTCValue.text))
            }
        }
    }

    func testTIFFEditorialDateReadsPhysicalIIMAndPaddedXMPWithoutBorrowingFromEXIF() async throws {
        try await withRaster(type: .tiff, extension: "tiff", captureDate: "2022:05:07 10:12:26") { url in
            let cameraTIFF = try Data(contentsOf: url)
            let iim = dataset(55, "20201231") + dataset(60, "010203-0700")
            let authored = "2023-02-01T09:10:11.25+09:30"
            let cases: [(hasIIM: Bool, xmpDate: String?, expected: String?, fixedClock: String)] = [
                (false, nil, nil, "10:12:26"),
                (true, nil, "2020-12-31T01:02:03-07:00", "01:02:03-07:00"),
                (true, authored, authored, "09:10:11.25+09:30"),
                (true, "", "", "10:12:26")
            ]
            let store = XMPStore()
            let patch = XMPPatch(dateCreatedSource: .fixedDay("2030-03-15"))
            let sidecar = url.deletingPathExtension().appendingPathExtension("xmp")
            for (hasIIM, xmpDate, expected, fixedClock) in cases {
                let xmp = xmpDate.map { editorialPacket($0) + Data([0, 0]) }
                let image = try addingTIFFMetadata(to: cameraTIFF, xmp: xmp, iim: hasIIM ? iim : nil)
                try image.write(to: url)
                XCTAssertEqual(PhotoLibrary.captureDateCreatedText(for: url), "2022-05-07T10:12:26")
                let metadata = try await store.readEmbedded(url)
                XCTAssertEqual(metadata.iptc[.dateCreated], expected.map(IPTCValue.text))

                let earlier = try XCTUnwrap(XMPStore.renderCopySidecar(
                    patch, sourceSidecar: sidecar, sourceImage: url, metadataReaderVersion: .primaryHEIFDescriptions
                ))
                let current = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: url))
                XCTAssertEqual(try XMPPacket(earlier).metadata().iptc[.dateCreated], .text("2030-03-15T10:12:26"))
                XCTAssertEqual(try XMPPacket(current).metadata().iptc[.dateCreated], .text("2030-03-15T\(fixedClock)"))
            }
        }
    }

    func testPositionalSupplementalInheritanceRejectsMalformedTIFFTag700() async throws {
        try await withRaster(type: .tiff, extension: "tiff", captureDate: nil) { url in
            let original = try Data(contentsOf: url)
            let packet = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                         xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
                  <rdf:Description rdf:about="">
                    <photoshop:SupplementalCategories><rdf:Bag><rdf:li>First</rdf:li><rdf:li>Second</rdf:li>
                      <rdf:li>Third</rdf:li><rdf:li>Fourth</rdf:li></rdf:Bag></photoshop:SupplementalCategories>
                  </rdf:Description>
                </rdf:RDF>
                """.utf8)
            let tagged = try addingTIFFMetadata(to: original, xmp: packet, iim: nil)
            let sidecar = url.deletingPathExtension().appendingPathExtension("xmp")
            let patch = XMPPatch(supplementalCategoryEdits: [.first: .set("New")])

            func inheritedCategories(_ image: Data) throws -> IPTCValue? {
                try image.write(to: url)
                let output = try XCTUnwrap(XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: url))
                return try XMPPacket(output).metadata().iptc[.supplementalCategories]
            }

            XCTAssertEqual(try inheritedCategories(original), .list(["New"]))
            XCTAssertEqual(try inheritedCategories(tagged), .list(["New", "Second", "Third", "Fourth"]))

            let (order, root, count, row) = try tagged.withUnsafeBytes { bytes in
                let order: TIFFByteOrder = bytes[0] == 0x49 ? .little : .big
                let root = Int(order.uint32(bytes, at: 4))
                let count = order.uint16(bytes, at: root)
                let rows = stride(from: root + 2, to: root + 2 + 12 * Int(count), by: 12)
                let row = try XCTUnwrap(rows.first { order.uint16(bytes, at: $0) == TIFFXMPDirectory.xmpTag })
                return (order, root, count, row)
            }
            var duplicate = tagged
            duplicate.insert(contentsOf: tagged[row..<(row + 12)], at: row + 12)
            duplicate.replaceSubrange(root..<(root + 2), with: order.bytes(count + 1))

            var wrongType = tagged
            wrongType.replaceSubrange((row + 2)..<(row + 4), with: order.bytes(UInt16(2)))
            var emptyTag = tagged
            emptyTag.replaceSubrange((row + 4)..<(row + 8), with: order.bytes(UInt32(0)))
            var invalidOffset = tagged
            invalidOffset.replaceSubrange((row + 8)..<(row + 12), with: order.bytes(UInt32.max))
            var invalidDirectory = tagged
            invalidDirectory.replaceSubrange(4..<8, with: order.bytes(UInt32.max))
            for (name, image) in [("duplicate", duplicate), ("wrong type", wrongType), ("empty tag", emptyTag),
                                  ("invalid offset", invalidOffset), ("unreadable table", invalidDirectory)] {
                try image.write(to: url)
                XCTAssertNil(TIFFCaptureMetadata.readEditorialPacket(from: url), name)
                XCTAssertThrowsError(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: url), name) {
                    XCTAssertEqual($0 as? XMPStoreError, .invalidPacket, name)
                }
                let append = XMPPatch(iptcAppends: [.creatorIdentity: .list(["New identity"])])
                XCTAssertThrowsError(try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: url), name) {
                    XCTAssertEqual($0 as? XMPStoreError, .invalidPacket, name)
                }
                XCTAssertEqual(try Data(contentsOf: url), image, name)
                XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path), name)
            }
        }
    }

    func testJPEGEmbedsDateAndTimeWithoutLosingXMPSubsecondsOrChangingDigitalCreationDate() async throws {
        try await withJPEG(datasets: [55: "20000102", 60: "030405+0400", 62: "20261125"]) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let date = "2024-02-29T06:16:17.125-03:30"
            let patch = XMPPatch(iptc: [.dateCreated: .set(.text(date))])
            let saved = try await store.embedJPEG(patch, in: image, expected: before.version)
            let bytes = try Data(contentsOf: image.url)
            XCTAssertEqual(saved.snapshot.metadata.iptc[.dateCreated], .text(date))
            XCTAssertNotNil(bytes.range(of: dataset(55, "20240229")))
            XCTAssertNotNil(bytes.range(of: dataset(60, "061617-0330")))
            XCTAssertNotNil(bytes.range(of: dataset(62, "20261125")))
            XCTAssertNil(bytes.range(of: dataset(55, "20000102")))
            XCTAssertNil(bytes.range(of: dataset(60, "030405+0400")))

            let repeated = try await store.embedJPEG(patch, in: saved.image, expected: saved.snapshot.version)
            XCTAssertEqual(repeated.image.revision, saved.image.revision)
            XCTAssertEqual(try Data(contentsOf: image.url), bytes)
        }
    }

    func testTruncatedAndClearedDateReplacesTheLegacyDateAndRemovesTheLegacyTime() async throws {
        try await withJPEG(datasets: [55: "20000102", 60: "030405+0400", 62: "20261125"]) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let saved = try await store.embedJPEG(XMPPatch(iptc: [.dateCreated: .set(.text("1918-11"))]),
                                                  in: image, expected: before.version)
            let bytes = try Data(contentsOf: image.url)
            XCTAssertNotNil(bytes.range(of: dataset(55, "19181100")))
            XCTAssertNil(bytes.range(of: dataset(60, "030405+0400")))
            let cleared = try await store.embedJPEG(XMPPatch(iptc: [.dateCreated: .clear]),
                                                    in: saved.image, expected: saved.snapshot.version)
            XCTAssertEqual(cleared.snapshot.metadata.iptc[.dateCreated], .text(""))
            let clearedBytes = try Data(contentsOf: image.url)
            XCTAssertNil(clearedBytes.range(of: dataset(55, "19181100")))
            XCTAssertNotNil(clearedBytes.range(of: dataset(62, "20261125")))
        }
    }

    func testUnzonedTimeRefusesToRewriteExistingLegacyTimeButStillUpdatesAnXMPOnlyTime() async throws {
        let date = "2024-02-29T06:16:17"
        let patch = XMPPatch(iptc: [.dateCreated: .set(.text(date))])
        try await withJPEG(datasets: [55: "20000102", 60: "030405+0400"]) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let bytes = try Data(contentsOf: image.url)
            do {
                _ = try await store.embedJPEG(patch, in: image, expected: before.version)
                XCTFail("An authored time without a zone cannot replace an IIM Time Created value.")
            } catch XMPStoreError.unsupportedLegacyIPTC {
                XCTAssertEqual(try Data(contentsOf: image.url), bytes)
            }
        }
        try await withJPEG(datasets: [55: "20000102"]) { image in
            let store = XMPStore()
            let before = try await store.readJPEG(image)
            let saved = try await store.embedJPEG(patch, in: image, expected: before.version)
            XCTAssertEqual(saved.snapshot.metadata.iptc[.dateCreated], .text(date))
            let bytes = try Data(contentsOf: image.url)
            XCTAssertNotNil(bytes.range(of: dataset(55, "20240229")))
            XCTAssertNil(bytes.range(of: Data([0x1c, 2, 60])))
        }
    }

    private func withJPEG(
        datasets: [UInt8: String], captureDate: String? = nil, xmpDate: String? = nil,
        _ body: (PhotoFile) async throws -> Void
    ) async throws {
        try await withRaster(type: .jpeg, extension: "jpg", captureDate: captureDate) { url in
            var segments: [Data] = []
            if !datasets.isEmpty {
                let iim = datasets.sorted { $0.key < $1.key }.reduce(Data()) { $0 + dataset($1.key, $1.value) }
                var payload = Data("Photoshop 3.0\0".utf8) + Data("8BIM".utf8) + Data([0x04, 0x04, 0x00, 0x00])
                withUnsafeBytes(of: UInt32(iim.count).bigEndian) { payload.append(contentsOf: $0) }
                payload.append(iim)
                if !iim.count.isMultiple(of: 2) { payload.append(0) }
                segments.append(try JPEGTestFixture.segment(0xED, payload: payload))
            }
            if let xmpDate {
                segments.append(try JPEGTestFixture.xmpSegment(editorialPacket(xmpDate)))
            }
            if !segments.isEmpty {
                try JPEGTestFixture.inserting(segments, in: Data(contentsOf: url)).write(to: url)
            }
            try await body(XCTUnwrap(PhotoFile(url: url, kind: .raster)))
        }
    }

    private func withRaster(
        type: UTType, extension fileExtension: String, captureDate: String?,
        _ body: (URL) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FrameReview-Editorial-Date-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Fixture").appendingPathExtension(fileExtension)
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        let properties = captureDate.map { [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: $0]] as CFDictionary }
        CGImageDestinationAddImage(target, try XCTUnwrap(context.makeImage()), properties)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        try await body(url)
    }

    private func editorialPacket(_ date: String) -> Data {
        Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:DateCreated="\(date)"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
    }

    private func addingTIFFMetadata(to original: Data, xmp: Data?, iim: Data?) throws -> Data {
        guard xmp != nil || iim != nil else { return original }
        // Add physical tags without asking ImageIO to rewrite the EXIF clock from the editorial date.
        return try original.withUnsafeBytes { bytes in
            let order: TIFFByteOrder = bytes[0] == 0x49 ? .little : .big
            let root = Int(order.uint32(bytes, at: 4))
            let count = Int(order.uint16(bytes, at: root))
            let entries = (root + 2)..<(root + 2 + 12 * count)
            var rows: [(tag: UInt16, data: Data)] = stride(from: entries.lowerBound, to: entries.upperBound, by: 12).map {
                (order.uint16(bytes, at: $0), original.subdata(in: $0..<($0 + 12)))
            }
            var result = original
            let packets: [(UInt16, UInt16, Data?)] = [(700, 1, xmp), (33723, 7, iim)]
            for (tag, type, packet) in packets {
                guard let packet else { continue }
                XCTAssertFalse(rows.contains { $0.tag == tag })
                if !result.count.isMultiple(of: 2) { result.append(0) }
                let offset = try XCTUnwrap(UInt32(exactly: result.count))
                result.append(packet)
                let entry = order.bytes(tag) + order.bytes(type) + order.bytes(UInt32(packet.count)) + order.bytes(offset)
                rows.append((tag, Data(entry)))
            }
            if !result.count.isMultiple(of: 2) { result.append(0) }
            let newRoot = try XCTUnwrap(UInt32(exactly: result.count))
            result.append(contentsOf: order.bytes(UInt16(rows.count)))
            for row in rows.sorted(by: { $0.tag < $1.tag }) { result.append(row.data) }
            result.append(original[entries.upperBound..<(entries.upperBound + 4)])
            result.replaceSubrange(4..<8, with: order.bytes(newRoot))
            return result
        }
    }

    private func dataset(_ id: UInt8, _ value: String) -> Data {
        let bytes = Data(value.utf8)
        return Data([0x1c, 2, id, UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)]) + bytes
    }
}
