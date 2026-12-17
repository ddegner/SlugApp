import Foundation
@testable import FrameReviewCore
@testable import FrameReviewMetadata
import ImageIO
import Testing

struct PanasonicRW2MetadataTests {
    @Test func readsQualifiedRW2EditorialXMPGPSAndFixedDayTimeWithoutModifyingRAW() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceRoot = root.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        let rw2 = sourceRoot.appending(path: "Sample.RW2")
        let packet = xmpPacket(city: "Kyoto", dateCreated: "2025-07-04T15:30:00+09:00")
        let rawBytes = buildRAW(
            header: .panasonicRW2,
            xmp: packet,
            exif: (dateTimeOriginal: "2025:07:03 08:15:00", offset: "+09:00"),
            gps: (latDeg: 35, latMin: 0, latSec: 36, latRef: 78,
                  lonDeg: 135, lonMin: 46, lonSec: 6, lonRef: 69)
        )
        try rawBytes.write(to: rw2)

        assertNoImageIOMetadata(rw2)

        let clock = try #require(TIFFCaptureMetadata.read(from: rw2))
        #expect(clock.original == "2025:07:03 08:15:00")
        #expect(clock.offset == "+09:00")

        let embedded = try await XMPStore().readEmbedded(rw2)
        #expect(embedded.iptc[.dateCreated] == .text("2025-07-04T15:30:00+09:00"))

        let packetData = try #require(TIFFCaptureMetadata.readEditorialPacket(from: rw2, trimmingUTF8Padding: true))
        let packetMetadata = try XMPPacket(packetData).metadata()
        #expect(packetMetadata.iptc[.city] == .text("Kyoto"))
        #expect(packetMetadata.iptc[.dateCreated] == .text("2025-07-04T15:30:00+09:00"))

        let capture = try makeCapture([rw2])
        let report = try CaptureGPSReport.read(for: capture, includesGPS: true)
        #expect(report.availability == .embedded)
        let coordinate = try #require(report.coordinate)
        #expect(abs(coordinate.latitude - 35.01) < 0.0001)
        #expect(abs(coordinate.longitude - (135 + 46.0 / 60 + 6.0 / 3600)) < 0.0001)
        #expect(report.hasExistingCity)
        #expect(report.existingLegacyLocation == [.city: "Kyoto"])

        let sidecar = sourceRoot.appending(path: "Sample.xmp")
        let template = XMPPatch(
            dateCreatedSource: .fixedDay("2041-05-01"),
            templateVariableStyle: .photoMechanic
        )
        let rendered = try #require(try XMPStore.renderCopySidecar(
            template, sourceSidecar: sidecar, sourceImage: rw2
        ))
        let renderedMetadata = try XMPPacket(rendered).metadata()
        #expect(renderedMetadata.iptc[.dateCreated] == .text("2041-05-01T15:30:00+09:00"))

        let ingestDest = root.appending(path: "Ingest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: ingestDest, withIntermediateDirectories: true)
        let journal = root.appending(path: "jobs.sqlite")
        let operations = try FileOperations(journalURL: journal)
        var ingestPatch = XMPPatch(dateCreatedSource: .fixedDay("2041-05-01"), templateVariableStyle: .frameReview)
        ingestPatch.prepareCaptureTemplate(
            filenameBase: capture.storageStem,
            date: CaptureTemplateDate(capture),
            on: try Date.ISO8601FormatStyle().parse("2025-07-05T12:00:00Z"),
            timeZone: .gmt, locale: .current, calendar: .current,
            place: nil, gps: [:], preservedFields: []
        )
        let copyMeta = PhotoCopyMetadata(image: rw2, sidecar: sidecar, patch: ingestPatch)
        let preview = try await operations.previewIngest(
            groups: [IngestGroup(files: [rw2], relativeDirectory: [], metadata: copyMeta, sourceRoot: sourceRoot)],
            primary: ingestDest
        )
        let accepted = try await operations.confirmIngest(preview)
        let completed = try await operations.run(jobID: accepted.id)
        #expect(completed.isComplete)

        let ingestedRW2 = ingestDest.appending(path: "Sample.RW2")
        let ingestedXMP = ingestDest.appending(path: "Sample.xmp")
        #expect(try Data(contentsOf: ingestedRW2) == rawBytes)
        let ingestedMetadata = try await XMPStore().read(ingestedXMP).metadata
        #expect(ingestedMetadata.iptc[.dateCreated] == .text("2041-05-01T15:30:00+09:00"))

        #expect(try Data(contentsOf: rw2) == rawBytes)
    }

    @Test func damagedPanasonicSignatureIsRejectedWhileTIFFAndORFControlsStillRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let packet = xmpPacket(city: "Osaka", dateCreated: "2025-08-09T11:22:33+09:00")
        let store = XMPStore()

        let damaged = root.appending(path: "Damaged.RW2")
        var damagedBytes = buildRAW(
            header: .panasonicRW2,
            xmp: packet,
            exif: (dateTimeOriginal: "2025:08:08 07:00:00", offset: "+09:00"),
            gps: (latDeg: 34, latMin: 41, latSec: 0, latRef: 78,
                  lonDeg: 135, lonMin: 30, lonSec: 0, lonRef: 69)
        )
        damagedBytes[10] ^= 0xFF
        try damagedBytes.write(to: damaged)

        #expect(TIFFCaptureMetadata.read(from: damaged) == nil)
        #expect(TIFFCaptureMetadata.readEditorialPacket(from: damaged) == nil)
        #expect(try await store.readEmbedded(damaged) == XMPMetadata())
        let damagedReport = try CaptureGPSReport.read(for: makeCapture([damaged]), includesGPS: true)
        #expect(damagedReport.coordinate == nil)
        #expect(damagedReport.availability != .embedded)
        #expect(try Data(contentsOf: damaged) == damagedBytes)

        for (name, header) in [("Control.NEF", RAWHeader.classicTIFF), ("Control.ORF", RAWHeader.olympusORF)] {
            let control = root.appending(path: name)
            let controlBytes = buildRAW(
                header: header,
                xmp: packet,
                exif: (dateTimeOriginal: "2025:08:08 07:00:00", offset: "+09:00"),
                gps: (latDeg: 34, latMin: 41, latSec: 0, latRef: 78,
                      lonDeg: 135, lonMin: 30, lonSec: 0, lonRef: 69)
            )
            try controlBytes.write(to: control)
            let embedded = try await store.readEmbedded(control)
            #expect(embedded.iptc[.city] == .text("Osaka"))
            #expect(embedded.iptc[.dateCreated] == .text("2025-08-09T11:22:33+09:00"))
            let report = try CaptureGPSReport.read(for: makeCapture([control]), includesGPS: true)
            #expect(report.availability == .embedded)
            #expect(report.coordinate != nil)
            #expect(try Data(contentsOf: control) == controlBytes)
        }
    }

    @Test func pairedJPEGAndSidecarKeepPrecedenceOverRW2() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let rw2 = root.appending(path: "Pair.RW2")
        let jpeg = root.appending(path: "Pair.JPG")
        let sidecar = root.appending(path: "Pair.xmp")

        let rawBytes = buildRAW(
            header: .panasonicRW2,
            xmp: xmpPacket(city: "RawCity", dateCreated: "2025-07-04T15:30:00+09:00", includesLocationCreated: true),
            exif: (dateTimeOriginal: "2025:07:03 08:15:00", offset: "+09:00"),
            gps: (latDeg: 35, latMin: 0, latSec: 0, latRef: 78,
                  lonDeg: 135, lonMin: 0, lonSec: 0, lonRef: 69)
        )
        try rawBytes.write(to: rw2)

        try jpegWithXMP("""
        <exif:GPSLatitude>42,15N</exif:GPSLatitude>
        <exif:GPSLongitude>71,7,30W</exif:GPSLongitude>
        <photoshop:City>JpegCity</photoshop:City>
        <iptc:LocationCreated><rdf:Bag><rdf:li rdf:parseType="Resource">
          <iptc:City>JpegCity</iptc:City>
        </rdf:li></rdf:Bag></iptc:LocationCreated>
        <photoshop:DateCreated>2025-09-01T10:00:00-04:00</photoshop:DateCreated>
        """).write(to: jpeg)

        // Paired capture uses JPEG over RAW for GPS & city conflict checks.
        let pairedCapture = try makeCapture([rw2, jpeg])
        let pairedReport = try CaptureGPSReport.read(for: pairedCapture, includesGPS: true)
        #expect(pairedReport.availability == .conflict)
        #expect(pairedReport.hasConflictingLocations)

        let renderedJPEGPreferred = try #require(try XMPStore.renderCopySidecar(
            XMPPatch(headline: .set("{city}"), templateVariableStyle: .photoMechanic),
            sourceSidecar: sidecar, sourceImage: jpeg
        ))
        #expect(try XMPPacket(renderedJPEGPreferred).metadata().headline == "JpegCity")

        // Adding a sidecar overrides both RAW and JPEG.
        let store = XMPStore()
        _ = try await store.apply(
            XMPPatch(iptc: [.city: .set(.text("SidecarCity")), .dateCreated: .set(.text("2025-10-02T12:00:00Z"))]),
            to: sidecar,
            expected: try await store.read(sidecar).version
        )
        let withSidecar = try makeCapture([rw2, jpeg, sidecar])
        let loaded = try await store.readReviewSidecar(for: withSidecar)
        #expect(loaded.metadata.iptc[.city] == .text("SidecarCity"))
        #expect(loaded.metadata.iptc[.dateCreated] == .text("2025-10-02T12:00:00Z"))
        #expect(try Data(contentsOf: rw2) == rawBytes)
    }

    private enum RAWHeader {
        case panasonicRW2
        case classicTIFF
        case olympusORF

        var bytes: [UInt8] {
            switch self {
            case .panasonicRW2:
                return [
                    0x49, 0x49, 0x55, 0x00, 0x18, 0x00, 0x00, 0x00,
                    0x88, 0xe7, 0x74, 0xd8, 0xf8, 0x25, 0x1d, 0x4d, 0x94, 0x7a, 0x6e, 0x77, 0x82, 0x2b, 0x5d, 0x6a,
                ]
            case .classicTIFF:
                return [0x49, 0x49, 42, 0, 8, 0, 0, 0]
            case .olympusORF:
                return [0x49, 0x49, 0x52, 0x4F, 8, 0, 0, 0]
            }
        }
    }

    private func buildRAW(
        header: RAWHeader,
        xmp: Data,
        exif: (dateTimeOriginal: String, offset: String),
        gps: (latDeg: UInt32, latMin: UInt32, latSec: UInt32, latRef: UInt8,
              lonDeg: UInt32, lonMin: UInt32, lonSec: UInt32, lonRef: UInt8)
    ) -> Data {
        let order = TIFFByteOrder.little
        var data = Data(header.bytes)
        let ifd0Offset = data.count
        let ifd0Count = 3
        let ifd0Size = 2 + ifd0Count * 12 + 4
        let xmpOffset = UInt32(ifd0Offset + ifd0Size)
        let paddedXMP = xmp + (xmp.count.isMultiple(of: 2) ? Data() : Data([0]))

        let exifIFDOffset = UInt32(Int(xmpOffset) + paddedXMP.count)
        let dateOriginalBytes = Data((exif.dateTimeOriginal + "\0").utf8) // 20 bytes
        let offsetBytes = Data((exif.offset + "\0").utf8) // 7 bytes
        let exifIFDSize = 2 + 2 * 12 + 4
        let exifValuesOffset = exifIFDOffset + UInt32(exifIFDSize)
        let dateOriginalOffset = exifValuesOffset
        let offsetStringOffset = dateOriginalOffset + UInt32(dateOriginalBytes.count)
        let offsetStringPadded = offsetBytes + (offsetBytes.count.isMultiple(of: 2) ? Data() : Data([0]))

        let gpsIFDOffset = offsetStringOffset + UInt32(offsetStringPadded.count)
        let gpsIFDSize = 2 + 4 * 12 + 4
        let gpsValuesOffset = gpsIFDOffset + UInt32(gpsIFDSize)

        // IFD0 entries sorted by tag: 700 (XMP), 34665 (ExifIFD), 34853 (GPSInfo)
        data += Data(order.bytes(UInt16(ifd0Count)))
        data += entry(tag: 700, type: 1, count: UInt32(xmp.count), value: order.bytes(xmpOffset))
        data += entry(tag: 34665, type: 4, count: 1, value: order.bytes(exifIFDOffset))
        data += entry(tag: 34853, type: 4, count: 1, value: order.bytes(gpsIFDOffset))
        data += Data(repeating: 0, count: 4)
        data += paddedXMP

        // ExifIFD entries sorted by tag: 36867 (DateTimeOriginal), 36881 (OffsetTimeOriginal)
        data += Data(order.bytes(UInt16(2)))
        data += entry(tag: 36867, type: 2, count: UInt32(dateOriginalBytes.count), value: order.bytes(dateOriginalOffset))
        data += entry(tag: 36881, type: 2, count: UInt32(offsetBytes.count), value: order.bytes(offsetStringOffset))
        data += Data(repeating: 0, count: 4)
        data += dateOriginalBytes
        data += offsetStringPadded

        // GPS IFD entries sorted by tag: 1, 2, 3, 4
        data += Data(order.bytes(UInt16(4)))
        data += entry(tag: 1, type: 2, count: 2, value: [gps.latRef, 0, 0, 0])
        data += entry(tag: 2, type: 5, count: 3, value: order.bytes(gpsValuesOffset))
        data += entry(tag: 3, type: 2, count: 2, value: [gps.lonRef, 0, 0, 0])
        data += entry(tag: 4, type: 5, count: 3, value: order.bytes(gpsValuesOffset + 24))
        data += Data(repeating: 0, count: 4)
        let rationals: [UInt32] = [
            gps.latDeg, 1, gps.latMin, 1, gps.latSec, 1,
            gps.lonDeg, 1, gps.lonMin, 1, gps.lonSec, 1,
        ]
        data += Data(rationals.flatMap(order.bytes))
        return data
    }

    private func entry(tag: UInt16, type: UInt16, count: UInt32, value: [UInt8]) -> Data {
        let order = TIFFByteOrder.little
        return Data(order.bytes(tag) + order.bytes(type) + order.bytes(count) + value)
    }

    private func xmpPacket(city: String, dateCreated: String, includesLocationCreated: Bool = false) -> Data {
        let location = includesLocationCreated ? """
            <iptc:LocationCreated><rdf:Bag><rdf:li rdf:parseType="Resource">
              <iptc:City>\(city)</iptc:City>
            </rdf:li></rdf:Bag></iptc:LocationCreated>
            """ : ""
        return Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                 xmlns:iptc="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
          <rdf:Description rdf:about="">
            <photoshop:City>\(city)</photoshop:City>
            <photoshop:DateCreated>\(dateCreated)</photoshop:DateCreated>
            \(location)
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
    }

    private func jpegWithXMP(_ fields: String) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let jpeg = data as Data
        let packet = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:exif="http://ns.adobe.com/exif/1.0/"
                 xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                 xmlns:iptc="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
          <rdf:Description rdf:about="">\(fields)</rdf:Description>
        </rdf:RDF>
        """.utf8)
        let payload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + packet
        return Data(jpeg.prefix(2))
            + Data([0xff, 0xe1] + TIFFByteOrder.big.bytes(UInt16(payload.count + 2)))
            + payload + Data(jpeg.dropFirst(2))
    }

    private func makeCapture(_ urls: [URL]) throws -> PhotoCapture {
        let files = try urls.map { url in
            let kind = try #require(PhotoFile.Kind.from(extension: url.pathExtension))
            return try #require(PhotoFile(url: url, kind: kind))
        }
        let first = try #require(urls.first)
        return PhotoCapture(
            id: first.path, files: files, directory: first.deletingLastPathComponent(),
            storageStem: first.deletingPathExtension().lastPathComponent, hasAmbiguousCompanions: false
        )
    }

    private func assertNoImageIOMetadata(_ url: URL) {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            #expect(props[kCGImagePropertyGPSDictionary] == nil)
            #expect(props[kCGImagePropertyExifDictionary] == nil)
        }
    }
}
