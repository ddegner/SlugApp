import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct CaptureGPSReportTests {
    @Test func metadataSourcesIdentifyTheSameImagesForLocationsAndCaptions() {
        func pair(_ source: MetadataReadOrder.Source) -> String? {
            source.value(primary: "Frame.NEF", role: .raw, paired: "Frame.JPG", sidecar: "Frame.xmp")
        }
        func standalone(_ source: MetadataReadOrder.Source) -> String? {
            source.value(primary: "Frame.TIFF", role: .developedImage, paired: nil, sidecar: "Frame.TIFF.xmp")
        }
        #expect(pair(.raw) == "Frame.NEF")
        #expect(pair(.developedImage) == "Frame.JPG")
        #expect(pair(.sidecar) == "Frame.xmp")
        #expect(standalone(.raw) == nil)
        #expect(standalone(.developedImage) == "Frame.TIFF")
        #expect(standalone(.sidecar) == "Frame.TIFF.xmp")
    }

    @Test(arguments: [UTType.jpeg, .heic])
    func readsImageIOCoordinatesInBothHemispheres(type: UTType) throws {
        try withFixture { root in
            let ext = try #require(type.preferredFilenameExtension)
            let url = root.appending(path: "Frame.\(ext)")
            let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 42.25, kCGImagePropertyGPSLatitudeRef: "S",
                                        kCGImagePropertyGPSLongitude: 71.125, kCGImagePropertyGPSLongitudeRef: "E"]
            let bytes = try makeImage(type: type, properties: [kCGImagePropertyGPSDictionary: gps])
            try bytes.write(to: url)
            let result = try report(url)
            #expect(result.availability == .embedded)
            #expect(result.coordinate == GPSCoordinate(latitude: -42.25, longitude: 71.125))
            #expect(!result.hasExistingLocation)
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test func distinguishesSidecarCoordinatesFromMissingInvalidAndUnreadableGPS() throws {
        try withFixture { root in
            let image = root.appending(path: "Frame.jpg")
            let sidecar = root.appending(path: "Frame.xmp")
            try makeImage().write(to: image)
            #expect(try report(image).availability == .missing)

            try packet("<exif:GPSLatitude>42,15S</exif:GPSLatitude><exif:GPSLongitude>71,7,30W</exif:GPSLongitude>")
                .write(to: sidecar)
            let sidecarOnly = try report(image, sidecar)
            #expect(sidecarOnly.availability == .sidecarOnly)
            #expect(sidecarOnly.coordinate == GPSCoordinate(latitude: -42.25, longitude: -71.125))

            for invalid in ["<exif:GPSLatitude>42,15S</exif:GPSLatitude>",
                            "<exif:GPSLatitude>91,00N</exif:GPSLatitude><exif:GPSLongitude>71,15E</exif:GPSLongitude>",
                            "<exif:GPSLatitude>NaN</exif:GPSLatitude><exif:GPSLongitude>71,15E</exif:GPSLongitude>"] {
                try packet(invalid).write(to: sidecar)
                let result = try report(image, sidecar)
                #expect(result.availability == .unavailable)
                #expect(result.coordinate == nil)
            }

            try Data("unreadable".utf8).write(to: sidecar)
            let unreadable = try report(image, sidecar)
            #expect(unreadable.availability == .unavailable)
            #expect(!unreadable.canReadExistingLocation)
        }
    }

    @Test func unreadablePlaceIsNotAnIntentionalClear() throws {
        try withFixture { root in
            let image = root.appending(path: "Frame.JPG")
            let sidecar = root.appending(path: "Frame.xmp")
            try makeImage().write(to: image)
            try packet("<iptc:LocationCreated>invalid</iptc:LocationCreated>").write(to: sidecar)
            let unreadable = try report(image, sidecar)
            #expect(!unreadable.canReadExistingLocation)
            #expect(unreadable.editableLocationCreated == nil)
            #expect(!unreadable.preservesLocationClear(for: .city))
            try packet("<iptc:LocationCreated><rdf:Bag/></iptc:LocationCreated>").write(to: sidecar)
            let cleared = try report(image, sidecar)
            #expect(cleared.canReadExistingLocation)
            #expect(cleared.preservesLocationClear(for: .city))
        }
    }

    @Test func reconcilesPairedEmbeddedCoordinatesAndPreservesTheJPEGPlace() throws {
        try withFixture { root in
            let raw = root.appending(path: "Frame.CR3")
            let jpeg = root.appending(path: "Frame.JPG")
            let sidecar = root.appending(path: "Frame.xmp")
            try canonRAW(gps: nil).write(to: raw)
            try withPacket(makeImage(), packet("""
                <exif:GPSLatitude>42,15N</exif:GPSLatitude><exif:GPSLongitude>71,7,30W</exif:GPSLongitude>
                \(location("Boston"))
                """)).write(to: jpeg)
            let jpegOnly = try report(raw, jpeg)
            #expect(jpegOnly.availability == .embedded)
            #expect(jpegOnly.coordinate == GPSCoordinate(latitude: 42.25, longitude: -71.125))
            #expect(jpegOnly.hasExistingCity)
            #expect(jpegOnly.existingLocationCreated == [IPTCRecord(fields: [.locationCity: .text("Boston")])])

            try canonRAW(gps: gpsDirectory(), xmp: packet(location("Cambridge"))).write(to: raw)
            let paired = try report(raw, jpeg)
            #expect(paired.availability == .embedded)
            #expect(paired.coordinate == jpegOnly.coordinate)
            #expect(paired.hasConflictingLocations)
            #expect(paired.existingLocationCreated == jpegOnly.existingLocationCreated)
            #expect(paired.editableLocationCreated == nil)

            try packet(location("Somerville")).write(to: sidecar)
            let overridden = try report(raw, jpeg, sidecar)
            #expect(!overridden.hasConflictingLocations)
            let rawFirst = try report(raw, jpeg, sidecar, order: .rawJPEGSidecar)
            #expect(rawFirst.existingLocationCreated == [IPTCRecord(fields: [.locationCity: .text("Cambridge")])])
            #expect(rawFirst.hasConflictingLocations)
            #expect(rawFirst.editableLocationCreated == nil)
            #expect(overridden.existingLocationCreated == [IPTCRecord(fields: [.locationCity: .text("Somerville")])])

            try canonRAW(gps: gpsDirectory(latitude: 43)).write(to: raw)
            let conflictingGPS = try report(raw, jpeg)
            #expect(conflictingGPS.availability == .conflict)
            #expect(conflictingGPS.coordinate == nil)

            try packet("<exif:GPSLatitude>41,00N</exif:GPSLatitude><exif:GPSLongitude>71,00W</exif:GPSLongitude>")
                .write(to: sidecar)
            #expect(try report(jpeg, sidecar).availability == .conflict)
        }
    }

    @Test func storedXMPDoesNotAuthorizeEnrichmentWhenLegacyPropertiesAreUnavailable() throws {
        try withFixture { root in
            let raw = root.appending(path: "Frame.CR3")
            try canonRAW(gps: nil, xmp: packet("<photoshop:City>Boston</photoshop:City>")).write(to: raw)
            let place = try report(raw)
            #expect(place.savedPlaceValue(for: .city) == "Boston")
            #expect(!place.canReadExistingLocation)
            #expect(place.editableLocationCreated == nil)
        }
    }

    @Test func readsMetadataOnlyCameraFilesAndExistingPlaceTextWithoutGPS() throws {
        try withFixture { root in
            let canon = root.appending(path: "Canon.CR3")
            try canonRAW(gps: gpsDirectory()).write(to: canon)
            #expect(try report(canon).coordinate == GPSCoordinate(latitude: 42.25, longitude: -71.125))

            let nef = root.appending(path: "TIFF.NEF")
            try classicTIFF().write(to: nef)
            let tiff = try report(nef)
            #expect(tiff.availability == .embedded)
            #expect(tiff.coordinate == GPSCoordinate(latitude: 42.25, longitude: -71.125))

            let jpeg = root.appending(path: "City.JPG")
            try withPacket(makeImage(), packet("<photoshop:City>Boston</photoshop:City>")).write(to: jpeg)
            let place = try report(jpeg)
            #expect(place.availability == .missing)
            #expect(place.hasExistingLocation)
            #expect(place.hasExistingCity)
            #expect(place.existingLocationCreated == nil)

            try withPacket(makeImage(), packet("<photoshop:Country>United States</photoshop:Country>")).write(to: jpeg)
            let countryOnly = try report(jpeg)
            #expect(countryOnly.hasExistingLocation)
            #expect(!countryOnly.hasExistingCity)

            let malformed = root.appending(path: "Unreadable.NEF")
            try Data("not metadata".utf8).write(to: malformed)
            #expect(try report(malformed).availability == .unavailable)
        }
    }

    private func report(_ urls: URL..., order: MetadataReadOrder = .default) throws -> CaptureGPSReport {
        let files = try urls.map { url in
            let kind = try #require(PhotoFile.Kind.from(extension: url.pathExtension))
            return try #require(PhotoFile(url: url, kind: kind))
        }
        let first = try #require(urls.first)
        return try CaptureGPSReport.read(for: PhotoCapture(id: first.path, files: files,
                                                          directory: first.deletingLastPathComponent(),
                                                          storageStem: first.deletingPathExtension().lastPathComponent,
                                                          hasAmbiguousCompanions: false), includesGPS: true, readOrder: order)
    }

    private func withFixture(_ run: (URL) throws -> Void) throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try run(root)
    }

    private func makeImage(type: UTType = .jpeg, properties: [CFString: Any] = [:]) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func withPacket(_ jpeg: Data, _ packet: Data) -> Data {
        let payload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + packet
        return Data(jpeg.prefix(2)) + Data([0xff, 0xe1] + TIFFByteOrder.big.bytes(UInt16(payload.count + 2)))
            + payload + Data(jpeg.dropFirst(2))
    }

    private func packet(_ fields: String) -> Data {
        Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                 xmlns:iptc="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
          <rdf:Description rdf:about="">\(fields)</rdf:Description>
        </rdf:RDF>
        """.utf8)
    }

    private func location(_ city: String) -> String {
        """
        <iptc:LocationCreated><rdf:Bag><rdf:li rdf:parseType="Resource">
          <iptc:City>\(city)</iptc:City>
        </rdf:li></rdf:Bag></iptc:LocationCreated>
        """
    }

    private func canonRAW(gps: Data?, xmp: Data? = nil) -> Data {
        func box(_ type: String, _ payload: Data) -> Data {
            Data(TIFFByteOrder.big.bytes(UInt32(payload.count + 8)) + Array(type.utf8)) + payload
        }
        var image = box("ftyp", Data("crx \0\0\0\u{01}crx isom".utf8))
        if let gps { image += box("moov", box("uuid", BMFFCaptureMetadata.canonMetadataID + box("CMT4", gps))) }
        if let xmp { image += box("uuid", BMFFCaptureMetadata.adobeXMPID + xmp) }
        return image
    }

    private func classicTIFF() -> Data {
        let order = TIFFByteOrder.little
        return Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]) + Data(order.bytes(UInt16(1)))
            + row(34853, type: 4, count: 1, value: order.bytes(UInt32(26))) + Data(repeating: 0, count: 4)
            + gpsDirectoryBody(start: 26)
    }

    private func gpsDirectory(latitude: UInt32 = 42) -> Data {
        Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]) + gpsDirectoryBody(start: 8, latitude: latitude)
    }

    private func gpsDirectoryBody(start: UInt32, latitude: UInt32 = 42) -> Data {
        let order = TIFFByteOrder.little
        let rationalStart = start + 2 + 4 * 12 + 4
        let entries = [row(1, type: 2, count: 2, value: [78, 0, 0, 0]),
                       row(2, type: 5, count: 3, value: order.bytes(rationalStart)),
                       row(3, type: 2, count: 2, value: [87, 0, 0, 0]),
                       row(4, type: 5, count: 3, value: order.bytes(rationalStart + 24))]
        let values: [UInt32] = [latitude, 1, 15, 1, 0, 1, 71, 1, 7, 1, 30, 1]
        return Data(order.bytes(UInt16(4))) + entries.reduce(Data(), +) + Data(repeating: 0, count: 4)
            + Data(values.flatMap(order.bytes))
    }

    private func row(_ tag: UInt16, type: UInt16, count: UInt32, value: [UInt8]) -> Data {
        let order = TIFFByteOrder.little
        return Data(order.bytes(tag) + order.bytes(type) + order.bytes(count) + value)
    }
}
