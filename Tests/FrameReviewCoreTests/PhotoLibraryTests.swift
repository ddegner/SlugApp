import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata
import os

struct PhotoLibraryTests {
    @Test func photoRolesAreIndependentOfFormatAndStorageSupport() throws {
        let roles: [(PhotoFile.Kind.Role, [String])] = [
            (.raw, ["NEF", "cr3", "DNG"]),
            (.developedImage, ["jpg", "JPEG", "jpe", "jfif", "tif", "TiFF", "HEIC", "PNG", "PSD", "avif"]),
            (.sidecar, ["XMP", "acr"]),
            (.audio, ["WAV"])
        ]
        for (role, suffixes) in roles {
            for suffix in suffixes {
                let kind = try #require(PhotoFile.Kind.from(extension: suffix))
                #expect(kind.role == role)
                #expect(kind.isImage == (role == .raw || role == .developedImage))
                #expect(PhotoFile.Kind.sidecarKinds.contains(kind) == (role == .sidecar))
            }
        }
        #expect(PhotoFile.Kind.from(extension: "txt") == nil)
        #expect(MetadataEmbeddingFormat(fileExtension: "TiFF", kind: .raster) == .tiff)
        #expect(MetadataEmbeddingFormat(fileExtension: "HEIC", kind: .raster) == nil)
        #expect(!PhotoFile.Kind.isJPEGExtension("TiFF"))
        #expect(MetadataEmbeddingFormat(fileExtension: "TIFF", kind: .raw) == nil)
        #expect(MetadataImageKind.tiff.accepts(fileExtension: "Tif"))
        #expect(!MetadataImageKind.jpeg.accepts(fileExtension: "TIFF"))
        #expect(MetadataImageKind.sidecar.accepts(fileExtension: "XMP"))
        #expect(!MetadataImageKind.sidecar.accepts(fileExtension: "acr"))
        #expect(MetadataImageKind.qualifiedRAW(.cr2).accepts(fileExtension: "CR2"))
        #expect((MetadataEmbeddingFormat(fileExtension: "CR2", kind: .raw) != nil) == MetadataEmbeddingFormat.cr2.isAvailable)
    }

    @Test(arguments: ["tif", "jpg"])
    func oversizedImageUsesItsOwnSidecarBeyondTheWritersLimit(_ ext: String) async throws {
        try await withLibrary { root in
            let image = root.appending(path: "Large.\(ext)")
            try Data([1]).write(to: image)
            let handle = try FileHandle(forWritingTo: image)
            defer { try? handle.close() }
            let limit = UInt64((ext == "tif" ? MetadataImageKind.tiff : .jpeg).limit)
            try handle.truncate(atOffset: limit)
            let supported = try #require(try PhotoLibrary.currentCapture(containing: image))
            #expect(!supported.requiresImageSidecar)
            try handle.truncate(atOffset: limit + 1)
            let large = try #require(try PhotoLibrary.currentCapture(containing: image))
            #expect(large.requiresImageSidecar)
            #expect(MetadataWritePolicy.jpeg.destinationURLs(for: large) == [image.appendingPathExtension("xmp")])
            #expect(try await readAll(root, recursive: true) == [large])
        }
    }

    @Test func standaloneDevelopedImagesUseTheSamePolicyInEveryScan() async throws {
        try await withLibrary { root in
            for name in ["One.JPG", "Two.TiFF", "Three.HEIC", "Four.NEF", "Five.wav", "Six.acr"] {
                try Data([1]).write(to: root.appendingPathComponent(name))
            }
            let flat = try await readAll(root, recursive: false)
            #expect(flat.count == 4)
            #expect(try await readAll(root, recursive: true) == flat)
            for capture in flat {
                let file = capture.primary
                #expect(ExportFileType(file).mediaKind == file.kind)
                #expect(capture.requiresImageSidecar == (file.name == "Three.HEIC"))
                #expect(try PhotoLibrary.currentCapture(containing: file.url) == capture)
            }
        }
    }

    @Test func batchCaptureDatesPreserveOffsetsLocalTimeAndModificationFallback() async throws {
        try await withLibrary { root in
            let cases: [(date: String?, offset: String?, fraction: String?)] = [
                ("2024:01:15 12:55:07", "+05:30", "0070"), ("2024:11:03 01:15:00", "-04:00", nil),
                ("2024:11:03 01:15:00", "-05:00", nil), ("2024:01:15 12:55:07", nil, nil),
                ("2023:02:29 09:15:00", nil, nil), (nil, nil, nil),
                ("2024:01:15 12:55:07", "+05:30", "0071"), ("2024:01:15 12:55:07", "+14:30", "24"),
                ("2024:01:15 12:55:07", "+05:30", "invalid")
            ]
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let image = try #require(context.makeImage())
            let modified = Date(timeIntervalSince1970: 1_500_000_000)
            for (index, item) in cases.enumerated() {
                let url = root.appendingPathComponent("Frame_\(index).JPG")
                let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                var exif: [String: String] = [:]
                exif[kCGImagePropertyExifDateTimeOriginal as String] = item.date
                exif[kCGImagePropertyExifOffsetTimeOriginal as String] = item.offset
                exif[kCGImagePropertyExifSubsecTimeOriginal as String] = item.fraction
                CGImageDestinationAddImage(encoder, image, [kCGImagePropertyExifDictionary as String: exif] as CFDictionary)
                try #require(CGImageDestinationFinalize(encoder))
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
            let captures = try await readAll(root, recursive: false)
            try #require(captures.count == cases.count)
            let dates = PhotoLibrary.captureDates(for: captures)
            let utc = ISO8601DateFormatter()
            let local = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(
                timeZone: .current, year: 2024, month: 1, day: 15, hour: 12, minute: 55, second: 7
            )))
            let early = try #require(utc.date(from: "2024-01-15T07:25:07Z"))
            #expect(captures.map { dates[$0.id] } == [
                early.addingTimeInterval(0.0070), utc.date(from: "2024-11-03T05:15:00Z"),
                utc.date(from: "2024-11-03T06:15:00Z"), local, modified, modified,
                early.addingTimeInterval(0.0071), local.addingTimeInterval(0.24), early
            ])
            #expect(captures.map { dates[$0.id] } == captures.map { PhotoLibrary.captureDate(for: $0) })
            let repeated = Array(repeating: captures, count: 8).flatMap { $0 }
            #expect(await PhotoLibrary.captureDatesConcurrently(for: repeated) == dates)
        }
    }

    @Test func editorialCaptureTimeUsesOnlyTheOriginalClockAndItsPrecision() async throws {
        try await withLibrary { root in
            let cases: [(original: String?, subseconds: String?, offset: String?, result: String?)] = [
                ("2024:02:29 23:02:57", "0070", "+05:45", "2024-02-29T23:02:57.0070+05:45"),
                ("2024:11:03 01:15:00", "12", "-03:30", "2024-11-03T01:15:00.12-03:30"),
                ("2024:11:03 01:15:00", nil, "+00:00", "2024-11-03T01:15:00+00:00"),
                ("2024:03:10 02:15:00", "001", nil, "2024-03-10T02:15:00.001"),
                ("2024:01:15 12:55:07", "oops", "+14:30", "2024-01-15T12:55:07"),
                ("2024:01:15 12:55:07", nil, "+14:00", "2024-01-15T12:55:07+14:00"),
                ("2023:02:29 09:15:00", nil, nil, nil),
                ("2024:01:15 24:00:00", nil, nil, nil),
                ("    :  :     :  :  ", nil, nil, nil),
                (nil, nil, nil, nil),
            ]
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let image = try #require(context.makeImage())
            let modified = Date(timeIntervalSince1970: 1_500_000_000)
            for (index, item) in cases.enumerated() {
                let url = root.appendingPathComponent("Capture_\(index).jpg")
                let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                var exif: [CFString: String] = [
                    kCGImagePropertyExifDateTimeDigitized: "2007:06:05 04:03:02",
                    kCGImagePropertyExifOffsetTimeDigitized: "-07:00",
                    kCGImagePropertyExifSubsecTimeDigitized: "89",
                ]
                exif[kCGImagePropertyExifDateTimeOriginal] = item.original
                exif[kCGImagePropertyExifSubsecTimeOriginal] = item.subseconds
                exif[kCGImagePropertyExifOffsetTimeOriginal] = item.offset
                let tiff = [kCGImagePropertyTIFFDateTime: "2008:06:05 04:03:02"]
                let properties = [kCGImagePropertyExifDictionary: exif, kCGImagePropertyTIFFDictionary: tiff] as CFDictionary
                CGImageDestinationAddImage(encoder, image, properties)
                try #require(CGImageDestinationFinalize(encoder))
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
                #expect(PhotoLibrary.captureDateCreatedText(for: url) == item.result, "Fixture \(index)")
            }

            let editorialOnly = root.appendingPathComponent("EditorialOnly.jpg")
            let encoder = try #require(CGImageDestinationCreateWithURL(editorialOnly as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(encoder, image, nil)
            try #require(CGImageDestinationFinalize(encoder))
            let packet = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                      photoshop:DateCreated="2021-02-03T04:05:06+09:00"/>
                </rdf:RDF>
                """.utf8)
            let baseJPEG = try Data(contentsOf: editorialOnly)
            let editorialSegment = try JPEGTestFixture.xmpSegment(packet)
            try JPEGTestFixture.inserting([editorialSegment], in: baseJPEG).write(to: editorialOnly)
            let created = Date(timeIntervalSince1970: 1_200_000_000)
            try FileManager.default.setAttributes(
                [.creationDate: created, .modificationDate: modified], ofItemAtPath: editorialOnly.path
            )
            #expect(PhotoLibrary.captureDateCreatedText(for: editorialOnly) == nil)
            let editorialCapture = try #require(try await readAll(root, recursive: false).first { $0.filename == "EditorialOnly.jpg" })
            #expect(PhotoLibrary.captureDate(for: editorialCapture) == modified)
            #expect(PhotoLibrary.captureDates(for: [editorialCapture], usesFileCreationFallback: true)[editorialCapture.id] == created)
            #expect(PhotoLibrary.captureDateCreatedText(for: root.appendingPathComponent("Missing.jpg")) == nil)

            let capture = root.appendingPathComponent("Capture_0.jpg")
            let physicalExif = try Data(contentsOf: capture)
            try JPEGTestFixture.inserting([editorialSegment, editorialSegment], in: physicalExif).write(to: capture)
            #expect(PhotoLibrary.captureDateCreatedText(for: capture) == cases[0].result)
            #expect(throws: XMPStoreError.unsupportedJPEG) { try JPEGXMPLayout.readHeaderPacket(capture) }
        }
    }

    @Test(arguments: [TIFFByteOrder.little, .big])
    func editorialCaptureTimeReadsBoundedClassicTIFFFields(_ order: TIFFByteOrder) async throws {
        try await withLibrary { root in
            func entry(_ tag: UInt16, type: UInt16, count: UInt32, value: [UInt8]) -> [UInt8] {
                order.bytes(tag) + order.bytes(type) + order.bytes(count) + value
            }
            var bytes = Data(order == .little ? [0x49, 0x49] : [0x4d, 0x4d])
            bytes.append(contentsOf: order.bytes(UInt16(42)) + order.bytes(UInt32(8)))
            bytes.append(contentsOf: order.bytes(UInt16(1)))
            bytes.append(contentsOf: entry(34665, type: 4, count: 1, value: order.bytes(UInt32(26))))
            bytes.append(contentsOf: order.bytes(UInt32(0)))
            bytes.append(contentsOf: order.bytes(UInt16(3)))
            bytes.append(contentsOf: entry(36867, type: 2, count: 20, value: order.bytes(UInt32(68))))
            bytes.append(contentsOf: entry(36881, type: 2, count: 7, value: order.bytes(UInt32(88))))
            bytes.append(contentsOf: entry(37521, type: 2, count: 3, value: [48, 50, 0, 0]))
            bytes.append(contentsOf: order.bytes(UInt32(0)))
            bytes.append(contentsOf: "2031:08:15 17:45:19\0-02:30\0".utf8)

            let raw = root.appendingPathComponent("Clock.NEF")
            try bytes.write(to: raw)
            #expect(PhotoLibrary.captureDateCreatedText(for: raw) == "2031-08-15T17:45:19.02-02:30")
            let capture = try #require(try await readAll(root, recursive: false).first)
            let expected = try #require(ISO8601DateFormatter().date(from: "2031-08-15T20:15:19Z"))
            #expect(PhotoLibrary.captureDates(for: [capture])[capture.id] == expected.addingTimeInterval(0.02))

            bytes.replaceSubrange(36..<40, with: order.bytes(UInt32.max))
            try bytes.write(to: raw)
            #expect(PhotoLibrary.captureDateCreatedText(for: raw) == nil)
        }
    }

    @Test(arguments: [TIFFByteOrder.little, .big])
    func editorialCaptureTimeRejectsAmbiguousPhysicalClocks(_ order: TIFFByteOrder) async throws {
        try await withLibrary { root in
            let original = "2031:08:15 17:45:19"
            let different = "2031:08:15 18:45:19"
            let offset = (UInt16(36881), "+01:00")
            let fraction = (UInt16(37521), "68")
            let date = (UInt16(36867), original)
            let cases: [(name: String, root: [String], exif: [(UInt16, String)], expected: String?)] = [
                ("IdenticalNikon", [original], [date, offset, fraction], "2031-08-15T17:45:19.68+01:00"),
                ("ConflictingRoot", [different], [date, offset, fraction], nil),
                ("DuplicateRoot", [original, original], [date, offset, fraction], nil),
                ("DuplicateEXIFDate", [], [date, date], nil),
                ("DuplicateOffset", [], [date, offset, (offset.0, "-03:00")], nil),
                ("DuplicateFraction", [], [date, fraction, fraction], nil),
                ("DuplicateOffsetWithMalformedValue", [], [date, offset, (offset.0, "")], nil),
                ("RootOnly", [original], [offset, fraction], nil),
            ]
            for item in cases {
                let raw = root.appendingPathComponent("\(item.name).NEF")
                try captureClockTIFF(order, rootDates: item.root, exifFields: item.exif).write(to: raw)
                #expect(PhotoLibrary.captureDateCreatedText(for: raw) == item.expected, "\(item.name)")
            }
        }
    }

    @Test(arguments: [TIFFByteOrder.little, .big])
    func editorialCaptureTimeRetainsDigitsBeforeSubsecondPadding(_ order: TIFFByteOrder) async throws {
        try await withLibrary { root in
            let cases: [(subseconds: String, fraction: String)] = [
                ("02\0", ".02"),
                ("0070\0\0", ".0070"),
                ("0070   ", ".0070"),
                ("0070 \0\0", ".0070"),
                ("  ", ""),
                (" 07", ""),
                ("0 7", ""),
                ("07\t", ""),
                ("07\0x\0", ""),
            ]
            for (index, item) in cases.enumerated() {
                let raw = root.appendingPathComponent("Padded_\(index).NEF")
                try captureClockTIFF(order, exifFields: [
                    (36867, "2031:08:15 17:45:19"), (36881, "-02:30"), (37521, item.subseconds)
                ]).write(to: raw)
                #expect(PhotoLibrary.captureDateCreatedText(for: raw) == "2031-08-15T17:45:19\(item.fraction)-02:30",
                        "Padding fixture \(index)")
            }
        }
    }

    @Test(arguments: [TIFFByteOrder.little, .big])
    func canonCaptureTimeUsesOnlyThePhysicalCMT2Directory(_ order: TIFFByteOrder) async throws {
        try await withLibrary { root in
            let fileType = containerBox("ftyp", Data("crx \0\0\0\u{01}crx isom".utf8))
            let canonID = Data([0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0,
                                0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48])
            let xmpID = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                               0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])
            let physical = captureClockTIFF(order, exifFields: [
                (36867, "2021:05:10 16:58:14"), (36881, "+01:00"), (37521, "0030")
            ], standaloneEXIF: true)
            let editorial = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/">
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                        <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                            photoshop:DateCreated="2000-02-29T01:23:45-05:00"/>
                    </rdf:RDF>
                </x:xmpmeta>
                """.utf8)
            let clockBox = containerBox("CMT2", physical)
            let movie = containerBox("moov", containerBox("uuid", canonID + clockBox, extended: true))
            let packet = containerBox("uuid", xmpID + editorial)
            let media = containerBox("mdat", clockBox)
            let image = root.appendingPathComponent("Physical.CR3")
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            try (fileType + movie + packet + media).write(to: image)
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2021-05-10T16:58:14.0030+01:00")
            #expect(PhotoLibrary.captureDateCreatedText(for: image, version: .original) == nil)

            let fixed = XMPPatch(dateCreatedSource: .fixedDay("2010-06-17"))
            let fixedResult = try XMPStore.renderCopySidecar(fixed, sourceSidecar: sidecar, sourceImage: image)
            let output = root.appendingPathComponent("Applied.xmp")
            try #require(fixedResult).write(to: output)
            let snapshot = try await XMPStore().read(output)
            #expect(snapshot.metadata.iptc[.dateCreated] == .text("2010-06-17T01:23:45-05:00"))

            let malformedBoxes = [
                containerBox("uuid", canonID + clockBox + clockBox),
                containerBox("uuid", xmpID + clockBox),
                containerBox("uuid", canonID + containerBox("CMT2", physical.dropLast(20))),
                containerBox("uuid", canonID + Data([0, 0, 0, 1]) + Data("CMT2".utf8)),
                Data()
            ]
            for boxes in malformedBoxes {
                try (fileType + containerBox("moov", boxes) + packet + media).write(to: image)
                #expect(PhotoLibrary.captureDateCreatedText(for: image) == nil)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_CANON_CR3"] != nil))
    func canonicalCaptureClockMatchesCanonCR3() throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_CANON_CR3"])
        #expect(PhotoLibrary.captureDateCreatedText(for: URL(fileURLWithPath: path)) == "2021-05-10T16:58:14.40+01:00")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_CANON_CRAW"] != nil))
    func canonicalCaptureClockMatchesCanonCRAW() throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_CANON_CRAW"])
        #expect(PhotoLibrary.captureDateCreatedText(for: URL(fileURLWithPath: path)) == "2026-01-22T15:41:52.26-08:00")
    }

    @Test func containerReviewMarksPreserveAnEmbeddedLabelClear() async throws {
        try await withLibrary { root in
            let image = root.appendingPathComponent("Physical.CR3")
            let fileType = containerBox("ftyp", Data("crx \0\0\0\u{01}crx isom".utf8))
            let xmpID = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                              0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])
            let packet = Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                        xmp:Rating="3.50" xmp:Label=""/>
                </rdf:RDF>
                """.utf8)
            try (fileType + containerBox("uuid", xmpID + packet)).write(to: image)
            let store = XMPStore()
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: image)
            #expect(marks.rating == nil)
            #expect(marks.label == "")
            #expect(try await store.readEmbeddedLabel(image) == "")
            let embedded = try await store.readEmbedded(image)
            #expect(embedded.hasExplicitRating)
            #expect(embedded.label == "")

            let local = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(rating: .set(5), label: .set("Blue")), to: sidecar, expected: local.version)
            let overridden = try await store.readReviewMarks(sidecar: sidecar, embedded: image)
            #expect(overridden.rating == 5)
            #expect(overridden.label == "Blue")
        }
    }

    private func containerBox(_ type: String, _ payload: Data, extended: Bool = false) -> Data {
        let order = TIFFByteOrder.big
        if extended {
            return Data(order.bytes(UInt32(1)) + Array(type.utf8) + order.bytes(UInt32(0))
                        + order.bytes(UInt32(payload.count + 16))) + payload
        }
        return Data(order.bytes(UInt32(payload.count + 8)) + Array(type.utf8)) + payload
    }

    private func captureClockTIFF(
        _ order: TIFFByteOrder, rootDates: [String] = [], exifFields: [(UInt16, String)], standaloneEXIF: Bool = false
    ) -> Data {
        let rootCount = rootDates.count + 1
        let exifStart = UInt32(8 + (standaloneEXIF ? 0 : 6 + 12 * rootCount))
        let valueStart = exifStart + UInt32(6 + 12 * exifFields.count)
        var payload = Data()
        func entry(_ tag: UInt16, type: UInt16, count: UInt32, value: [UInt8]) -> [UInt8] {
            order.bytes(tag) + order.bytes(type) + order.bytes(count) + value
        }
        func ascii(_ tag: UInt16, _ text: String) -> [UInt8] {
            let bytes = Array(text.utf8) + [0]
            let value: [UInt8]
            if bytes.count <= 4 {
                value = bytes + Array(repeating: 0, count: 4 - bytes.count)
            } else {
                if !payload.count.isMultiple(of: 2) { payload.append(0) }
                value = order.bytes(valueStart + UInt32(payload.count))
                payload.append(contentsOf: bytes)
            }
            return entry(tag, type: 2, count: UInt32(bytes.count), value: value)
        }
        let lastIFD = order.bytes(UInt32(0))
        var data = Data(order == .little ? [0x49, 0x49] : [0x4d, 0x4d])
        data.append(contentsOf: order.bytes(UInt16(42)) + order.bytes(UInt32(8)))
        if !standaloneEXIF {
            data.append(contentsOf: order.bytes(UInt16(rootCount)))
            data.append(contentsOf: entry(34665, type: 4, count: 1, value: order.bytes(exifStart)))
            for date in rootDates { data.append(contentsOf: ascii(36867, date)) }
            data.append(contentsOf: lastIFD)
        }
        data.append(contentsOf: order.bytes(UInt16(exifFields.count)))
        for (tag, text) in exifFields { data.append(contentsOf: ascii(tag, text)) }
        data.append(contentsOf: lastIFD)
        data.append(payload)
        return data
    }

    @Test func emitsAnActionableBatchBeforeFinishing() async throws {
        try await withLibrary { root in
            for index in 1...130 {
                try Data().write(to: root.appendingPathComponent("Frame_\(index).JPG"))
            }
            let milestones = OSAllocatedUnfairLock(initialState: [FolderScanMilestone]())
            var batches: [FolderScan] = []
            for try await result in PhotoLibrary.scan(root, observe: { milestone in
                milestones.withLock { $0.append(milestone) }
            }) {
                #expect(milestones.withLock { $0.count } == 2)
                batches.append(result)
            }
            #expect(batches.count == 2)
            #expect(batches.first?.isComplete == false)
            #expect(batches.first?.captures.count == 64)
            #expect(batches.last?.isComplete == true)
            #expect(batches.last?.captures.count == 130)
            #expect(batches.last?.captures[9].filename == "Frame_10.JPG")

            let observed = milestones.withLock { $0 }
            #expect(observed.count == 2)
            guard let first = observed.first, case .workerStarted = first,
                  let last = observed.last, case let .firstBatchProduced(count) = last else {
                Issue.record("Expected worker start followed by first batch production.")
                return
            }
            #expect(count == 64)
        }
    }

    @Test func refreshPublishesOnlyACompleteSnapshotAndSeesCompanionRevisions() async throws {
        try await withLibrary { root in
            for index in 1...300 {
                try Data([0]).write(to: root.appendingPathComponent("Frame_\(index).JPG"))
            }
            let raw = root.appendingPathComponent("Frame_30.ARW")
            let jpeg = root.appendingPathComponent("Frame_30.JPG")
            try Data([0]).write(to: raw)
            let previous = try await readAll(root, recursive: false)

            func refresh() async throws -> FolderScan {
                var batches: [FolderScan] = []
                for try await batch in PhotoLibrary.scan(root, previousCaptures: previous) {
                    batches.append(batch)
                }
                try #require(batches.count == 1)
                #expect(batches[0].isComplete)
                return batches[0]
            }

            let unchanged = try await refresh()
            #expect(unchanged.isUnchanged)
            #expect(unchanged.captures == previous)

            try Data([1, 2]).write(to: jpeg, options: .atomic)
            let changed = try await refresh()
            let oldPair = try #require(previous.first { $0.primary.url == raw })
            let newPair = try #require(changed.captures.first { $0.id == oldPair.id })
            #expect(!changed.isUnchanged)
            #expect(changed.captures.map(\.id) == previous.map(\.id))
            #expect(newPair.primary == oldPair.primary)
            #expect(newPair.raster?.revision != oldPair.raster?.revision)
        }
    }

    @Test func targetedRefreshMatchesAFullScanAcrossPairedArrivalsAndCollisions() async throws {
        try await withLibrary { root in
            func write(_ name: String, as bytes: [UInt8] = [0]) throws {
                try Data(bytes).write(to: root.appendingPathComponent(name), options: .atomic)
            }

            for name in ["Frame_2.NEF", "Frame_2.JPG", "Frame_2.xmp", "Frame_8.JPG", "Frame_10.JPG"] {
                try write(name)
            }
            let before = try await readAll(root, recursive: false)
            let pair = try #require(before.first { $0.isPair })
            let unaffected = try #require(before.first { $0.filename == "Frame_8.JPG" })

            try write("Frame_2.JPG", as: [1])
            try write("Frame_2.xmp", as: [2])
            try write("Frame_3.ARW")
            try write("Frame_3.JPG")
            try write("Frame_3.xmp")
            try FileManager.default.moveItem(at: root.appendingPathComponent("Frame_10.JPG"),
                                             to: root.appendingPathComponent("Frame_1.JPG"))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Frame_4.JPG"),
                                                        withDestinationURL: unaffected.primary.url)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Frame_5.JPG"),
                                                     withIntermediateDirectories: false)
            try write(".Hidden.JPG")
            let updated = try PhotoLibrary.refresh(root, previous: before, changedNames: [
                "Frame_2.JPG", "Frame_2.xmp", "Frame_3.JPG", "Frame_1.JPG", "Frame_10.JPG", "Frame_4.JPG", "Frame_5.JPG", ".Hidden.JPG"
            ])
            #expect(updated == (try await readAll(root, recursive: false)))
            #expect(updated.map(\.filename) == ["Frame_1.JPG", "Frame_2.NEF", "Frame_3.ARW", "Frame_8.JPG"])
            let updatedPair = try #require(updated.first { $0.id == pair.id })
            #expect(updatedPair.isPair)
            #expect(updatedPair.raster?.revision != pair.raster?.revision)
            #expect(updatedPair.files.first { $0.kind == .xmp }?.revision != pair.files.first { $0.kind == .xmp }?.revision)
            #expect(updated.last == unaffected)

            try write("Frame_2.CR3")
            let split = try PhotoLibrary.refresh(root, previous: updated, changedNames: ["Frame_2.CR3"])
            #expect(split == (try await readAll(root, recursive: false)))
            #expect(split.filter(\.hasAmbiguousCompanions).count == 3)
            try FileManager.default.removeItem(at: root.appendingPathComponent("Frame_2.CR3"))
            let reunited = try PhotoLibrary.refresh(root, previous: split, changedNames: ["Frame_2.CR3"])
            #expect(reunited == updated)
        }
    }

    @Test func targetedRefreshPreservesScanPathsAndOnlyUpdatesNamedStems() async throws {
        try await withLibrary { root in
            let alias = testTemporaryDirectory.appending(component: root.lastPathComponent, directoryHint: .isDirectory)
            try #require(alias.path != root.path)
            let raw = root.appendingPathComponent("Cafe\u{0301} 2.ARW")
            let existing = root.appendingPathComponent("Café 11.JPG")
            try Data([0]).write(to: raw)
            try Data([0]).write(to: existing)
            let before = try await readCompleteScan(alias)
            let identity = try #require(before.rootIdentity)

            try Data([1]).write(to: root.appendingPathComponent("Café 2.JPG"))
            try Data([2]).write(to: existing, options: .atomic)
            let firstBatch = try await readCompleteScan(alias, previous: before.captures, changedNames: ["Café 2.JPG"],
                                                        expectedRoot: identity)
            let first = firstBatch.captures
            #expect(firstBatch.rootIdentity == identity)
            #expect(first.last == before.captures.last)
            #expect(first.first?.isPair == true)
            let second = try PhotoLibrary.refresh(alias, previous: first, changedNames: ["Café 11.JPG"])
            #expect(second == (try await readAll(alias, recursive: false)))
            #expect(try PhotoLibrary.refresh(alias, previous: second, changedNames: ["Not a Capture.txt"]) == second)

            #expect(throws: (any Error).self) {
                try PhotoLibrary.refresh(alias, previous: second, changedNames: ["Nested/Frame.JPG"])
            }
            #expect(throws: (any Error).self) {
                try PhotoLibrary.refresh(alias.appendingPathComponent("Missing"), previous: second, changedNames: ["Frame.JPG"])
            }
        }
    }

    @Test func targetedRefreshFallsBackBeforePublishingAnUncertainCaptureGroup() async throws {
        try await withLibrary { root in
            let original = root.appendingPathComponent("Original.JPG")
            let linked = root.appendingPathComponent("Linked.JPG")
            try Data([0]).write(to: original)
            let before = try await readCompleteScan(root)
            let identity = try #require(before.rootIdentity)
            try FileManager.default.linkItem(at: original, to: linked)
            try Data([1]).write(to: linked)
            #expect(throws: (any Error).self) {
                try PhotoLibrary.refresh(root, previous: before.captures, changedNames: ["Linked.JPG"], expectedRoot: identity)
            }

            var batches: [FolderScan] = []
            for try await batch in PhotoLibrary.scan(root, previousCaptures: before.captures, changedNames: ["Linked.JPG"],
                                                     expectedRoot: identity) {
                batches.append(batch)
            }
            try #require(batches.count == 1)
            #expect(batches[0].isComplete)
            #expect(batches[0].captures == (try await readAll(root, recursive: false)))
            #expect(batches[0].captures.count == 2)
        }
    }

    @Test func targetedRefreshAndCaptureRechecksPreserveStoredUnicodePaths() async throws {
        try await withLibrary { library in
            // Use POSIX paths so Foundation cannot decompose the spelling before the fixture is created.
            let parentPath = library.path + "/Pr\u{00E9}compos\u{00E9} M\u{00E9}t\u{00E9}o"
            try #require(parentPath.withCString { mkdir($0, 0o700) } == 0)
            let root = parentPath.withCString {
                URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil)
            }
            let descriptor = parentPath.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
            try #require(descriptor >= 0)
            defer { close(descriptor) }

            func create(_ leaf: String) throws {
                let file = leaf.withCString { openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) }
                try #require(file >= 0, Comment(rawValue: leaf))
                close(file)
            }

            try create("Existing.JPG")
            let before = try await readCompleteScan(root)
            let identity = try #require(before.rootIdentity)
            let accent = "Caf\u{00E9} 2"
            let kelvin = "\u{212A}elvin 11"
            for leaf in ["\(accent).ARW", "\(accent).JPG", "\(accent).xmp",
                         "\(kelvin).ARW", "Kelvin 11.JPG", "\(kelvin).xmp"] {
                try create(leaf)
            }

            let targeted = try PhotoLibrary.refresh(root, previous: before.captures, changedNames: [
                "\(accent.decomposedStringWithCanonicalMapping).JPG", "Kelvin 11.ARW"
            ], expectedRoot: identity)
            let full = try await readAll(root, recursive: false)
            #expect(targeted == full)
            #expect(targeted.flatMap(\.files).map { Array($0.url.path.utf8) }
                    == full.flatMap(\.files).map { Array($0.url.path.utf8) })
            let paired = full.filter(\.isPair)
            try #require(paired.count == 2)
            #expect(try PhotoLibrary.changedCaptureGroups(paired).isEmpty)
            for capture in paired {
                #expect(try !PhotoLibrary.captureGroupHasChanged(capture))
            }
        }
    }

    @Test func targetedRefreshDoesNotMergeAReplacedFolderAtTheSamePath() async throws {
        try await withLibrary { library in
            let root = library.appendingPathComponent("Review", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Data([0]).write(to: root.appendingPathComponent("Original.JPG"))
            let before = try await readCompleteScan(root)
            let identity = try #require(before.rootIdentity)

            let oldRoot = library.appendingPathComponent("Previous", isDirectory: true)
            try FileManager.default.moveItem(at: root, to: oldRoot)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Data([1]).write(to: root.appendingPathComponent("Replacement.JPG"))
            #expect(throws: (any Error).self) {
                try PhotoLibrary.refresh(root, previous: before.captures, changedNames: ["Replacement.JPG"], expectedRoot: identity)
            }
            let complete = try await readCompleteScan(root, previous: before.captures, changedNames: ["Replacement.JPG"],
                                                      expectedRoot: identity)
            #expect(complete.captures.map(\.filename) == ["Replacement.JPG"])
            #expect(complete.rootIdentity != nil && complete.rootIdentity != identity)
        }
    }

    @Test func targetedRefreshRequiresAStableSnapshotOfTheDirectory() async throws {
        try await withLibrary { root in
            let existing = root.appendingPathComponent("First.JPG")
            let later = root.appendingPathComponent("Later.JPG")
            try Data([0]).write(to: existing)
            var complete: FolderScan?
            for try await scan in PhotoLibrary.scan(root, observe: { milestone in
                if case .firstBatchProduced = milestone { try? Data([1]).write(to: later) }
            }) where scan.isComplete {
                complete = scan
            }
            let before = try #require(complete)
            #expect(before.captures.map(\.filename) == ["First.JPG"])
            #expect(before.rootIdentity == nil)

            let next = try await readCompleteScan(root, previous: before.captures, changedNames: ["First.JPG"],
                                                 expectedRoot: before.rootIdentity)
            #expect(next.captures.map(\.filename) == ["First.JPG", "Later.JPG"])
            #expect(next.rootIdentity != nil)
        }
    }

    @Test func companionLookupsIncludeMixedCaseOnlyOnCaseSensitiveVolumes() {
        func candidates(caseSensitive: Bool) -> [String] {
            var result: [String] = []
            PhotoFile.Kind.forEachCompanion(of: "Frame", caseSensitive: caseSensitive) { name, _ in
                result.append(String(name.dropFirst("Frame.".count)))
                return false
            }
            return result
        }
        let common = candidates(caseSensitive: false)
        let exact = candidates(caseSensitive: true)
        #expect(common == PhotoFile.Kind.extensions)
        #expect(Set(exact.map { $0.lowercased() }) == Set(common))
        #expect(Set(exact).count == exact.count)
        #expect(exact.contains("jPeG"))
        #expect(exact.contains("Cr3"))
        #expect(exact.contains("XmP"))
        var dedicated: [String] = []
        PhotoFile.Kind.forEachCompanion(of: "Frame", caseSensitive: true, planned: ["Frame.JPG"]) { name, kind in
            if kind == .xmp { dedicated.append(name) }
            return name == "Frame.TIFF"
        }
        #expect(dedicated.contains("Frame.jpg.xMp"))
        #expect(dedicated.contains("Frame.TiFf.XMP"))
        #expect(!dedicated.contains("Frame.HEIC.xmp"))
        #expect(Set(dedicated).count == dedicated.count)
    }

    @Test(arguments: ["JPG", "HIF"])
    func pairsMediaAndKeepsCompanionsWithinEachFolder(_ suffix: String) async throws {
        try await withLibrary { root in
            let subfolder = root.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
            let raw = root.appendingPathComponent("Frame01.ARW")
            for name in ["Frame01.ARW", "Frame01.\(suffix)", "Frame01.xmp", "Frame01.acr", "Frame01.WAV", "Notes.txt"] {
                try Data([0]).write(to: root.appendingPathComponent(name))
            }
            try Data([0]).write(to: subfolder.appendingPathComponent("Frame01.\(suffix)"))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Other.JPG"), withDestinationURL: raw)
            for folder in ["CaptureOne", ".Private", "Example.app"] {
                let excluded = root.appendingPathComponent(folder, isDirectory: true)
                try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: false)
                try Data([0]).write(to: excluded.appendingPathComponent("Excluded.JPG"))
            }

            let flat = try await readAll(root, recursive: false)
            #expect(flat.count == 1)
            let capture = try #require(flat.first)
            #expect(capture.isPair)
            #expect(capture.primary.url.lastPathComponent == "Frame01.ARW")
            #expect(capture.raster?.name == "Frame01.\(suffix)")
            #expect(capture.files.count == 5)
            #expect(capture.sidecar.lastPathComponent == "Frame01.xmp")
            #expect(capture.primary.isCurrent())
            try Data([1, 2]).write(to: raw, options: .atomic)
            #expect(!capture.primary.isCurrent())

            let recursive = try await readAll(root, recursive: true)
            #expect(recursive.count == 2)
            #expect(recursive.filter(\.isPair).count == 1)
        }
    }

    @Test func cameraPairsAcrossRAWFormatsMatchInEveryScan() async throws {
        try await withLibrary { root in
            let rawExtensions = PhotoFile.Kind.extensions.filter { PhotoFile.Kind.from(extension: $0) == .raw }
            let renderings = ["JPG", "JpEg", "jpe", "jfif", "HiF"]
            for raw in rawExtensions {
                for rendering in renderings {
                    let stem = "\(raw)-\(rendering)"
                    for ext in [raw, rendering] {
                        try Data([1]).write(to: root.appendingPathComponent("\(stem).\(ext)"))
                    }
                }
            }
            let flat = try await readAll(root, recursive: false)
            #expect(flat.count == rawExtensions.count * renderings.count)
            #expect(flat.allSatisfy { $0.isPair && $0.primary.kind == .raw && $0.files.count == 2 })
            #expect(try await readAll(root, recursive: true) == flat)
            #expect(try await readCompleteScan(root, includingSubfolders: true).captures == flat)
            #expect(try PhotoLibrary.currentCompanions(of: flat) == flat)
        }
    }

    @Test(arguments: ["HIF", "JPG"])
    func cameraRenderingJoinsTheRAWUnlessItHasItsOwnSidecar(_ suffix: String) async throws {
        try await withLibrary { root in
            let raw = root.appendingPathComponent("Frame.ARW")
            let image = root.appendingPathComponent("Frame.\(suffix)")
            let dedicated = image.appendingPathExtension("xmp")
            try Data([1]).write(to: raw)
            let first = try await readAll(root, recursive: false)
            try Data([2]).write(to: image)
            let joined = try PhotoLibrary.refresh(root, previous: first, changedNames: [image.lastPathComponent])
            try #require(joined.count == 1 && joined[0].isPair)
            #expect(joined[0].id == first.first?.id)
            #expect(try PhotoLibrary.currentCapture(containing: image) == joined[0])

            try Data([3]).write(to: dedicated)
            #expect(try PhotoLibrary.captureGroupHasChanged(joined[0]))
            let split = try PhotoLibrary.refresh(root, previous: joined, changedNames: [dedicated.lastPathComponent])
            #expect(split == (try await readAll(root, recursive: true)))
            #expect(split.count == 2)
            #expect(split.first { $0.primary.url == raw }?.files.map(\.url) == [raw])
            #expect(split.first { $0.primary.url == image }?.files.map(\.url) == [image, dedicated])
            try FileManager.default.removeItem(at: dedicated)
            #expect(try PhotoLibrary.refresh(root, previous: split, changedNames: [dedicated.lastPathComponent]) == joined)
        }
    }

    @Test(arguments: ["HIF", "JPG"])
    func competingCameraImagesNeedAnUnambiguousOwner(_ independent: String) async throws {
        try await withLibrary { root in
            for name in ["Frame.ARW", "Frame.HIF", "Frame.JPG", "Frame.xmp"] {
                try Data([1]).write(to: root.appendingPathComponent(name))
            }
            let disputed = try await readAll(root, recursive: false)
            #expect(disputed.count == 3)
            #expect(disputed.allSatisfy { $0.hasAmbiguousCompanions && $0.reviewSidecar == nil && !$0.isPair })
            let dedicated = root.appendingPathComponent("Frame.\(independent).xmp")
            try Data([2]).write(to: dedicated)
            let resolved = try PhotoLibrary.refresh(root, previous: disputed, changedNames: [dedicated.lastPathComponent])
            #expect(resolved == (try await readAll(root, recursive: false)))
            #expect(resolved.count == 2)
            let pair = try #require(resolved.first { $0.isPair })
            #expect(pair.raster?.name == (independent == "HIF" ? "Frame.JPG" : "Frame.HIF"))
            #expect(pair.sidecar.lastPathComponent == "Frame.xmp")
            #expect(resolved.first { !$0.isPair }?.sidecar == dedicated)
            #expect(try PhotoLibrary.currentCompanions(of: resolved) == resolved)
            try FileManager.default.removeItem(at: dedicated)
            #expect(try PhotoLibrary.captureGroupHasChanged(pair))
        }
    }

    @Test func recursiveScansReportInvalidRootsWithoutPublishingCaptures() async throws {
        try await withLibrary { root in
            let missing = root.appendingPathComponent("Missing")
            let file = root.appendingPathComponent("Ordinary.JPG")
            try Data([0]).write(to: file)
            for (path, code) in [(missing, CocoaError.fileReadNoSuchFile), (file, CocoaError.fileReadUnknown)] {
                do {
                    for try await _ in PhotoLibrary.scan(path, recursive: true) {
                        Issue.record("An invalid root should never publish a capture batch.")
                    }
                    Issue.record("The scan should report the invalid root.")
                } catch let error as CocoaError {
                    #expect(error.code == code)
                }
            }
        }
    }

    @Test func recursiveContactSheetPublishesNaturalPrefixesAndKeepsChildCompanionsSeparate() async throws {
        try await withLibrary { root in
            let manager = FileManager.default
            let first = root.appending(path: "A", directoryHint: .isDirectory)
            let second = root.appending(path: "Z", directoryHint: .isDirectory)
            for folder in [first, second] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
            for number in (1...330).reversed() {
                let folder = number.isMultiple(of: 2) ? first : second
                try Data([1]).write(to: folder.appending(path: "Frame_\(number).JPG"))
            }
            let childSidecar = first.appending(path: "Frame_2.XMP")
            for url in [first.appending(path: "Frame_2.ARW"), childSidecar, second.appending(path: "Frame_2.JPG"),
                        root.appending(path: "Frame_2.JPG")] {
                try Data([2]).write(to: url)
            }
            for name in [".Private", "Example.app", "Example.cocatalog", "CaptureOne", "Lightroom.lrdata"] {
                let folder = second.appending(path: name, directoryHint: .isDirectory)
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                try Data([3]).write(to: folder.appending(path: "Excluded.JPG"))
            }
            try manager.createSymbolicLink(at: root.appending(path: "Linked subtree"), withDestinationURL: second)

            var batches: [FolderScan] = []
            for try await batch in PhotoLibrary.scan(root, includingSubfolders: true) { batches.append(batch) }
            let complete = try #require(batches.last)
            #expect(complete.isComplete)
            #expect(complete.captures.count == 332)
            #expect(complete.captures.prefix(5).map(\.filename) == ["Frame_1.JPG", "Frame_2.ARW", "Frame_2.JPG", "Frame_2.JPG", "Frame_3.JPG"])
            #expect(Set(complete.captures.map(\.id)).count == 332)
            #expect(complete.directoryRevision == nil)
            let flat = try await readCompleteScan(root)
            #expect(complete.rootIdentity == flat.rootIdentity)
            let top = try #require(flat.captures.first)
            #expect(complete.captures.contains(top))
            let paired = try #require(complete.captures.first { $0.sidecar.path == childSidecar.path })
            #expect(paired.isPair && paired.files.count == 3)
            #expect(complete.captures.filter { $0.storageStem == "Frame_2" && !$0.isPair }.allSatisfy { $0.files.count == 1 })
            #expect(batches.contains { !$0.isComplete && $0.captures.count == 256 })
            for batch in batches {
                #expect(batch.captures == Array(complete.captures.prefix(batch.captures.count)))
            }
        }
    }

    @Test func recursiveContactSheetNeverUsesAFlatRefreshForChildChanges() async throws {
        try await withLibrary { root in
            let child = root.appending(path: "Child", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            try Data([1]).write(to: root.appending(path: "Top.JPG"))
            let image = child.appending(path: "Child.JPG")
            try Data([2]).write(to: image)
            let flat = try await readCompleteScan(root)
            let before = try await readCompleteScan(root, includingSubfolders: true)
            let childBefore = try #require(before.captures.first { $0.filename == "Child.JPG" })

            let sidecar = child.appending(path: "Child.XMP")
            try Data([3]).write(to: image, options: .atomic)
            try Data([4]).write(to: sidecar)
            let revision = try #require(flat.directoryRevision)
            #expect(try PhotoLibrary.reviewChanges(in: root, since: revision, checking: flat.captures) == nil)
            let after = try await readCompleteScan(root, previous: before.captures, includingSubfolders: true,
                                                   changedNames: ["Top.JPG"], expectedRoot: before.rootIdentity)
            let childAfter = try #require(after.captures.first { $0.filename == "Child.JPG" })
            #expect(!after.isUnchanged && after.directoryRevision == nil && after.rootIdentity == before.rootIdentity)
            #expect(childAfter.id == childBefore.id && childAfter.primary.revision != childBefore.primary.revision)
            #expect(childAfter.files.contains { $0.kind == .xmp && $0.url.path == sidecar.path })

            var unchanged: [FolderScan] = []
            for try await batch in PhotoLibrary.scan(root, previousCaptures: after.captures, includingSubfolders: true) {
                unchanged.append(batch)
            }
            #expect(unchanged.count == 1 && unchanged.first?.isUnchanged == true)
            let fresh = try await readCompleteScan(root, includingSubfolders: true)
            #expect(!fresh.isUnchanged && fresh.captures == after.captures)
        }
    }

    @Test func recursiveContactSheetRejectsAReplacedChildDuringProgressivePublication() async throws {
        try await withLibrary { fixture in
            let root = fixture.appending(path: "Contact", directoryHint: .isDirectory)
            let child = root.appending(path: "Parent/Nested", directoryHint: .isDirectory)
            let outside = fixture.appending(path: "Outside", directoryHint: .isDirectory)
            let displaced = fixture.appending(path: "Displaced", directoryHint: .isDirectory)
            let manager = FileManager.default
            for folder in [child, outside] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
            for index in 1...80 { try Data([1]).write(to: child.appending(path: "Frame_\(index).JPG")) }
            try Data([2]).write(to: outside.appending(path: "Outside.JPG"))

            do {
                for try await batch in PhotoLibrary.scan(root, includingSubfolders: true, observe: { milestone in
                    guard case .firstBatchProduced = milestone else { return }
                    do {
                        try FileManager.default.moveItem(at: child, to: displaced)
                        try FileManager.default.createSymbolicLink(at: child, withDestinationURL: outside)
                    } catch { Issue.record("Could not replace the child: \(error)") }
                }) {
                    #expect(!batch.isComplete)
                }
                Issue.record("A replaced descendant cannot be treated as a complete library.")
            } catch {
                #expect((error as NSError).domain == NSPOSIXErrorDomain)
            }
            #expect(manager.fileExists(atPath: displaced.appending(path: "Frame_1.JPG").path))
            let latest = try await readCompleteScan(root, includingSubfolders: true)
            #expect(latest.captures.isEmpty)
        }
    }

    @Test func recursiveContactSheetResolvesAnExplicitRootLinkButSkipsLinksBelowIt() async throws {
        try await withLibrary { fixture in
            let root = fixture.appending(path: "Physical", directoryHint: .isDirectory)
            let alias = fixture.appending(path: "Explicit root", directoryHint: .isDirectory)
            let other = fixture.appending(path: "Other", directoryHint: .isDirectory)
            let manager = FileManager.default
            for directory in [root, other] { try manager.createDirectory(at: directory, withIntermediateDirectories: false) }
            try Data([1]).write(to: root.appending(path: "Actual.JPG"))
            try Data([2]).write(to: other.appending(path: "Outside.JPG"))
            try manager.createSymbolicLink(at: alias, withDestinationURL: root)
            try manager.createSymbolicLink(at: root.appending(path: "Child link"), withDestinationURL: other)

            let direct = try await readCompleteScan(root, includingSubfolders: true)
            let linked = try await readCompleteScan(alias, includingSubfolders: true)
            #expect(linked.captures == direct.captures && linked.rootIdentity == direct.rootIdentity)
            #expect(linked.captures.map(\.filename) == ["Actual.JPG"])
        }
    }

    @Test func recursiveContactSheetPreservesThePreviousSnapshotWhenADescendantCannotBeRead() async throws {
        guard getuid() != 0 else { return }
        try await withLibrary { root in
            let child = root.appending(path: "Child", directoryHint: .isDirectory)
            let manager = FileManager.default
            try manager.createDirectory(at: child, withIntermediateDirectories: false)
            try Data([1]).write(to: child.appending(path: "Child.JPG"))
            try Data([2]).write(to: root.appending(path: "Top.JPG"))
            let before = try await readCompleteScan(root, includingSubfolders: true)
            #expect(before.captures.count == 2)
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: child.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path) }

            do {
                for try await _ in PhotoLibrary.scan(root, previousCaptures: before.captures, includingSubfolders: true) {
                    Issue.record("An unreadable child must not publish a replacement snapshot.")
                }
                Issue.record("An unreadable child must report a traversal error.")
            } catch let error as CocoaError {
                #expect(error.code == .fileReadNoPermission)
            }
        }
    }

    @Test func recursiveContactSheetRejectsRetargetingOfAnExplicitRootLink() async throws {
        try await withLibrary { fixture in
            let original = fixture.appending(path: "Original", directoryHint: .isDirectory)
            let replacement = fixture.appending(path: "Replacement", directoryHint: .isDirectory)
            let alias = fixture.appending(path: "Explicit", directoryHint: .isDirectory)
            let manager = FileManager.default
            for directory in [original, replacement] { try manager.createDirectory(at: directory, withIntermediateDirectories: false) }
            for index in 1...80 { try Data([1]).write(to: original.appending(path: "Frame_\(index).JPG")) }
            try manager.createSymbolicLink(at: alias, withDestinationURL: original)

            do {
                for try await batch in PhotoLibrary.scan(alias, includingSubfolders: true, observe: { milestone in
                    guard case .firstBatchProduced = milestone else { return }
                    do {
                        try FileManager.default.removeItem(at: alias)
                        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: replacement)
                    } catch { Issue.record("Could not retarget the root: \(error)") }
                }) {
                    #expect(!batch.isComplete)
                }
                Issue.record("Retargeting a root cannot produce a complete scan of its former path.")
            } catch {
                let failure = error as NSError
                #expect(failure.domain == NSPOSIXErrorDomain && failure.code == Int(ESTALE))
            }
        }
    }

    @Test func flatScanPreservesStablePathIDsAndNaturalOrdering() async throws {
        try await withLibrary { library in
            let root = library.appendingPathComponent("Épreuves 12", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let filenames = [
                "Shot.10.JPG", "Shot.2.ARW", "SHOT.2.JPG", "Shot.2.XMP", "Shot.1.JPG",
                "Café 11.JPG", "Cafe\u{0301} 2.ARW", "Café 2.JPG", "Café 2.xmp",
                ".Private.JPG", "Unsupported.txt",
            ]
            for name in filenames { try Data([0]).write(to: root.appendingPathComponent(name)) }

            let flat = try await readAll(root, recursive: false)
            let recursive = try await readAll(root, recursive: true)
            #expect(flat == recursive)
            #expect(flat.flatMap(\.files).count == filenames.count - 2)
            let first = try #require(flat.firstIndex { $0.filename == "Shot.2.ARW" })
            let later = try #require(flat.firstIndex { $0.filename == "Shot.10.JPG" })
            #expect(first < later)

            let caseSensitive = PhotoLibrary.caseSensitiveNames(at: root)
            for capture in flat {
                let previousKey = capture.primary.url.deletingPathExtension().path.precomposedStringWithCanonicalMapping
                let expected = caseSensitive
                    ? previousKey
                    : previousKey.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                #expect(capture.id == expected)
            }
        }
    }

    @Test func numberedFlatScanPublishesNaturalPrefixes() async throws {
        try await withLibrary { root in
            let stems = (0..<300).reversed().map { String(format: "IMG_%05d", $0) }
            for stem in stems {
                try Data([0]).write(to: root.appendingPathComponent(stem + ".JPG"))
                if stem.hasSuffix("0") {
                    try Data([0]).write(to: root.appendingPathComponent(stem + ".XMP"))
                }
            }
            let expected = stems.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            var sawComplete = false
            for try await batch in PhotoLibrary.scan(root) {
                #expect(batch.captures.map(\.storageStem) == Array(expected.prefix(batch.captures.count)))
                if batch.isComplete {
                    sawComplete = true
                    #expect(batch.captures.count == stems.count)
                    #expect(batch.captures.count { $0.files.count == 2 } == 30)
                }
            }
            #expect(sawComplete)
        }
    }

    @Test func captureGroupRecheckFindsChangedMembersInOnlyTheAffectedParent() async throws {
        try await withLibrary { root in
            let nested = root.appendingPathComponent("Nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let jpeg = root.appendingPathComponent("Cafe\u{0301}.JPG")
            let adjustment = root.appendingPathComponent("Café.ACR")
            let nestedJPEG = nested.appendingPathComponent("Café.JPG")
            let sibling = root.appendingPathComponent("Another reviewed image.JPG")
            for url in [jpeg, adjustment, nestedJPEG, sibling] { try Data([1]).write(to: url) }
            let reviewed = try await readAll(root, recursive: true)
            let capture = try #require(reviewed.first { $0.primary.url.path == jpeg.path })
            try #require(reviewed.count == 3)
            #expect(try PhotoLibrary.changedCaptureGroups(reviewed).isEmpty)
            #expect(try !PhotoLibrary.captureGroupHasChanged(capture))

            try Data([2]).write(to: root.appendingPathComponent("Unselected.JPG"))
            #expect(try PhotoLibrary.changedCaptureGroups(reviewed).isEmpty)

            let mateName = PhotoLibrary.caseSensitiveNames(at: root) ? "Café.ARW" : "CAFÉ.ARW"
            let mate = root.appendingPathComponent(mateName)
            try Data([2]).write(to: mate)
            #expect(throws: FileOperationError.self) { try PhotoLibrary.currentCompanions(of: reviewed) }
            #expect(try PhotoLibrary.changedCaptureGroups(reviewed) == [capture.id])
            #expect(try PhotoLibrary.captureGroupHasChanged(capture))
            try FileManager.default.removeItem(at: mate)

            try Data([1]).write(to: jpeg, options: .atomic)
            #expect(try PhotoLibrary.changedCaptureGroups(reviewed) == [capture.id])
            #expect(try PhotoLibrary.captureGroupHasChanged(capture))
            let latest = try await readAll(root, recursive: true)

            try FileManager.default.removeItem(at: adjustment)
            #expect(try PhotoLibrary.changedCaptureGroups(latest) == [capture.id])
            let revised = try #require(latest.first { $0.id == capture.id })
            #expect(!capture.matchesEditTarget(revised))
            #expect(try PhotoLibrary.captureGroupHasChanged(revised))
            let withoutAdjustment = try #require(try await readAll(root, recursive: true).first { $0.id == capture.id })
            #expect(!revised.matchesEditTarget(withoutAdjustment))
        }
    }

    @Test func captureGroupRecheckLeavesSamePathSidecarChangesToTheWriter() async throws {
        try await withLibrary { root in
            try Data([1]).write(to: root.appendingPathComponent("Frame.JPG"))
            let reviewed = try #require(try await readAll(root, recursive: false).first)
            try Data([2]).write(to: reviewed.sidecar)
            #expect(try PhotoLibrary.changedCaptureGroups([reviewed]).isEmpty)
            #expect(try !PhotoLibrary.captureGroupHasChanged(reviewed))

            let latest = try #require(try await readAll(root, recursive: false).first)
            #expect(reviewed.matchesEditTarget(latest))
            try Data([3]).write(to: latest.sidecar, options: .atomic)
            #expect(try PhotoLibrary.currentCompanions(of: [latest]).first?.metadataFilesAreCurrent() == true)
            #expect(try PhotoLibrary.changedCaptureGroups([latest]).isEmpty)
            #expect(try !PhotoLibrary.captureGroupHasChanged(latest))

            try FileManager.default.removeItem(at: latest.sidecar)
            #expect(throws: FileOperationError.self) { try PhotoLibrary.currentCompanions(of: [latest]) }
            #expect(try PhotoLibrary.changedCaptureGroups([latest]).isEmpty)
            #expect(try !PhotoLibrary.captureGroupHasChanged(latest))
            try Data([4]).write(to: root.appendingPathComponent("Frame.XmP"))
            #expect(try PhotoLibrary.changedCaptureGroups([reviewed]) == [reviewed.id])
            #expect(try PhotoLibrary.captureGroupHasChanged(reviewed))

            let alternateSidecar = try #require(try await readAll(root, recursive: false).first)
            #expect(alternateSidecar.sidecar.lastPathComponent == "Frame.XmP")
            #expect(!reviewed.matchesEditTarget(alternateSidecar))
            #expect(try !PhotoLibrary.captureGroupHasChanged(alternateSidecar))
        }
    }

    @Test func captureGroupRecheckRejectsLateAmbiguityAndIgnoresNonMembers() async throws {
        try await withLibrary { root in
            let raw = root.appendingPathComponent("Frame.ARW")
            try Data([1]).write(to: raw)
            try Data([2]).write(to: root.appendingPathComponent("Frame.JPG"))
            let reviewed = try #require(try await readAll(root, recursive: false).first)

            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Frame.NEF"), withDestinationURL: raw)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Frame.WAV"), withIntermediateDirectories: false)
            var hidden = root.appendingPathComponent("Frame.PNG")
            try Data([3]).write(to: hidden)
            var values = URLResourceValues()
            values.isHidden = true
            try hidden.setResourceValues(values)
            #expect(try PhotoLibrary.changedCaptureGroups([reviewed]).isEmpty)
            #expect(try !PhotoLibrary.captureGroupHasChanged(reviewed))

            try Data([4]).write(to: root.appendingPathComponent("Frame.HeIc"))
            #expect(try PhotoLibrary.currentCompanions(of: [reviewed]) == [reviewed])
            #expect(try !PhotoLibrary.captureGroupHasChanged(reviewed))
            try Data([5]).write(to: root.appendingPathComponent("Frame.jpeg"))
            #expect(throws: FileOperationError.self) { try PhotoLibrary.currentCompanions(of: [reviewed]) }
            #expect(try PhotoLibrary.changedCaptureGroups([reviewed]) == [reviewed.id])
            #expect(try PhotoLibrary.captureGroupHasChanged(reviewed))
        }
    }

    @Test func captureGroupRecheckReportsCancellation() async throws {
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PhotoLibrary.changedCaptureGroups([])
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test(arguments: ["jpg", "JPEG", "JpE", "jfif"], ["TIF", "tiff"])
    func independentJPEGAndTIFFIgnoreTheCommonXMP(jpeg: String, tiff: String) async throws {
        try await withLibrary { root in
            let names = ["Frame.01." + jpeg, "Frame.01." + tiff]
            for name in names { try Data([1]).write(to: root.appendingPathComponent(name)) }
            let photos = try await readAll(root, recursive: false)
            #expect(Set(photos.map(\.filename)) == Set(names))
            #expect(Set(photos.map(\.id)).count == 2)
            for photo in photos {
                #expect(!photo.hasAmbiguousCompanions && !photo.isPair && photo.files.count == 1)
                #expect(photo.storageStem == "Frame.01")
                #expect(photo.reviewSidecar == photo.primary.url.appendingPathExtension("xmp"))
                let current = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
                #expect(current.primary.revision == photo.primary.revision)
                #expect(current.filename == photo.filename && current.files.count == 1)
                #expect(current.reviewSidecar == current.primary.url.appendingPathExtension("xmp"))
            }
            let sidecar = root.appendingPathComponent("Frame.01.XmP")
            try Data([2]).write(to: sidecar)
            let updated = try PhotoLibrary.refresh(root, previous: photos, changedNames: [sidecar.lastPathComponent])
            #expect(updated.map(\.id) == photos.map(\.id))
            #expect(updated == (try await readAll(root, recursive: false)))
            #expect(updated == (try await readAll(root, recursive: true)))
            #expect(try PhotoLibrary.currentCompanions(of: Array(updated.reversed())) == Array(updated.reversed()))
            #expect(try PhotoLibrary.changedCaptureGroups(updated).isEmpty)
            for photo in updated {
                #expect(try !PhotoLibrary.captureGroupHasChanged(photo))
                #expect(!photo.hasAmbiguousCompanions)
                #expect(photo.files == [photo.primary])
                #expect(photo.reviewSidecar == photo.primary.url.appendingPathExtension("xmp"))
                #expect(photo.metadataFilesAreCurrent())
            }
        }
    }

    @Test(arguments: ["ACR", "wav"])
    func unassignedCompanionStillBlocksJPEGAndTIFF(_ suffix: String) async throws {
        try await withLibrary { root in
            for name in ["Frame.jpg", "Frame.tiff"] { try Data([1]).write(to: root.appendingPathComponent(name)) }
            let photos = try await readAll(root, recursive: false)
            let shared = root.appendingPathComponent("Frame." + suffix)
            try Data([2]).write(to: shared)
            let disputed = try PhotoLibrary.refresh(root, previous: photos, changedNames: [shared.lastPathComponent])
            #expect(disputed.count == 2)
            #expect(disputed.map(\.id) == photos.map(\.id))
            #expect(disputed.allSatisfy { $0.hasAmbiguousCompanions && $0.reviewSidecar == nil && $0.files.count == 1 })
            #expect(throws: FileOperationError.self) { try PhotoLibrary.currentCompanions(of: photos) }
            #expect(try PhotoLibrary.changedCaptureGroups(photos) == Set(photos.map(\.id)))
            for photo in photos { #expect(try PhotoLibrary.captureGroupHasChanged(photo)) }
            try FileManager.default.removeItem(at: shared)
            #expect(try PhotoLibrary.refresh(root, previous: disputed, changedNames: [shared.lastPathComponent]) == photos)
        }
    }

    @Test func sameStemTIFFDoesNotJoinTheCameraPair() async throws {
        try await withLibrary { root in
            for name in ["Frame.ARW", "Frame.jpg", "Frame.tif", "Frame.xmp", "Frame.acr"] {
                try Data([1]).write(to: root.appendingPathComponent(name))
            }
            let photos = try await readAll(root, recursive: false)
            #expect(photos.count == 2)
            let pair = try #require(photos.first { $0.isPair })
            #expect(pair.raster?.url.pathExtension == "jpg")
            #expect(pair.files.map(\.url.pathExtension) == ["ARW", "jpg", "acr", "xmp"])
            #expect(photos.last?.files.map(\.url.pathExtension) == ["tif"])
            #expect(photos.last?.sidecar.lastPathComponent == "Frame.tif.xmp")
            #expect(try PhotoLibrary.currentCompanions(of: photos) == photos)
        }
    }

    @Test(arguments: ["JPG", "HIF"])
    func sameNameDevelopedImagesKeepTheirOwnSidecarsBesideACameraPair(_ suffix: String) async throws {
        try await withLibrary { root in
            let files = ["Frame.ARW", "Frame.\(suffix)", "Frame.HEIC", "Frame.TIFF", "Frame.png", "Frame.xmp", "Frame.acr"]
            for name in files { try Data([1]).write(to: root.appendingPathComponent(name)) }
            let initial = try await readAll(root, recursive: false)
            #expect(initial.count == 4)
            let changed = ["Frame.HEIC.XMP", "Frame.TIFF.xmp", "Frame.png.xmp"]
            for name in changed { try Data([2]).write(to: root.appendingPathComponent(name)) }
            let result = try await readAll(root, recursive: false)
            #expect(try PhotoLibrary.refresh(root, previous: initial, changedNames: Set(changed)) == result)
            #expect(try await readAll(root, recursive: true) == result)
            #expect(result.map(\.id) == initial.map(\.id))
            #expect(result.allSatisfy { !$0.hasAmbiguousCompanions })
            let pair = try #require(result.first { $0.isPair })
            #expect(pair.files.map(\.name) == ["Frame.ARW", "Frame.\(suffix)", "Frame.acr", "Frame.xmp"])
            for photo in result where !photo.isPair {
                #expect(photo.files.count == 2)
                #expect(photo.sidecar.deletingPathExtension() == photo.primary.url)
                let lookup = try #require(try PhotoLibrary.currentCapture(containing: photo.sidecar))
                #expect(lookup.files.map(\.revision) == photo.files.map(\.revision))
                #expect(lookup.sidecar.lastPathComponent == photo.sidecar.lastPathComponent)
            }
            #expect(try PhotoLibrary.currentCompanions(of: result) == result)
        }
    }

    @Test(arguments: [false, true])
    func ambiguousFileIDsStayDistinctFromNestedStem(recursive: Bool) async throws {
        try await withLibrary { root in
            let jpeg = root.appendingPathComponent("shot.jpg")
            let otherJPEG = root.appendingPathComponent("shot.jpeg")
            let raw = root.appendingPathComponent("shot.jpg.arw")
            for file in [jpeg, otherJPEG, raw] { try Data().write(to: file) }

            let caseSensitive = PhotoLibrary.caseSensitiveNames(at: root)
            let normalID = PhotoLibrary.captureID(for: raw, caseSensitive: caseSensitive)
            #expect(normalID == (caseSensitive ? jpeg.path : jpeg.path.lowercased()))
            let ambiguousIDs = Set(["ambiguous-file:\(jpeg.path)", "ambiguous-file:\(otherJPEG.path)"])
            let expectedIDs = ambiguousIDs.union([normalID])

            let initial = try await readAll(root, recursive: recursive)
            #expect(initial.count == 3)
            #expect(Set(initial.map(\.id)) == expectedIDs)
            let ambiguous = initial.filter(\.hasAmbiguousCompanions)
            #expect(Set(ambiguous.map(\.id)) == ambiguousIDs)
            #expect(ambiguous.allSatisfy { $0.files.count == 1 })
            #expect(ambiguous.allSatisfy { $0.reviewSidecar == nil })
            #expect(initial.first { $0.id == normalID }?.primary.url == raw)
            #expect(initial.first { $0.id == normalID }?.reviewSidecar == nil)

            try FileManager.default.removeItem(at: raw)
            let withoutRAW = try await readAll(root, recursive: recursive)
            #expect(Set(withoutRAW.map(\.id)) == ambiguousIDs)

            try Data().write(to: raw)
            let restored = try await readAll(root, recursive: recursive)
            #expect(Set(restored.map(\.id)) == expectedIDs)
        }
    }

    @Test func sourceReplacementPreventsStaleMetadataWrite() async throws {
        try await withLibrary { root in
            let original = root.appendingPathComponent("Frame.ARW")
            try Data([0]).write(to: original)
            let capture = try #require(try await readAll(root, recursive: false).first)
            let store = XMPStore()
            let snapshot = try await store.read(capture.sidecar)
            try Data([1, 2]).write(to: original, options: .atomic)
            await #expect(throws: XMPStoreError.sourceChanged) {
                try await store.apply(
                    XMPPatch(rating: .set(5)), to: capture.sidecar, expected: snapshot.version,
                    sourceFiles: [capture.primary]
                )
            }
            #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        }
    }

    @Test(arguments: [false, true])
    func exactEarlyPrefixAndIntermediateBatchesWithMixedEntries(skippedEarlyImages: Bool) async throws {
        try await withLibrary { root in
            for number in (1...330).reversed() {
                try Data([0]).write(to: root.appendingPathComponent("Frame_\(number).JPG"))
            }
            for name in [
                "Frame_2.ARW", "Frame_2.XMP", "Frame_2.ACR", "Frame_2.WAV",
                "Frame_5.ARW", "Frame_5.HEIC", "Frame_5.XMP", ".Hidden.JPG",
                "Frame_260.ARW", "Frame_260.XMP",
            ] {
                try Data([0]).write(to: root.appendingPathComponent(name))
            }
            for number in 1...80 {
                try Data([0]).write(to: root.appendingPathComponent("AAA_Orphan_\(number).xmp"))
            }
            if skippedEarlyImages {
                for number in 1...7 {
                    try FileManager.default.createSymbolicLink(
                        at: root.appendingPathComponent("AAA_Link_\(number).JPG"),
                        withDestinationURL: root.appendingPathComponent("Frame_1.JPG")
                    )
                }
                try FileManager.default.createDirectory(
                    at: root.appendingPathComponent("AAA_Directory.ARW"), withIntermediateDirectories: false
                )
            } else {
                try FileManager.default.createSymbolicLink(
                    at: root.appendingPathComponent("Z_Link.JPG"),
                    withDestinationURL: root.appendingPathComponent("Frame_1.JPG")
                )
            }

            var progress: [FolderScan] = []
            for try await batch in PhotoLibrary.scan(root) { progress.append(batch) }
            let completed = try #require(progress.last)
            #expect(completed.isComplete)
            let recursive = try await readAll(root, recursive: true)
            #expect(completed.captures == recursive)
            #expect(completed.captures.count == 331)
            let early = try #require(progress.first { !$0.isComplete })
            // The stream may drop the oldest buffered batch if the consumer is delayed.
            #expect([64, 256].contains(early.captures.count))
            #expect(progress.contains { !$0.isComplete && $0.captures.count == 256 })
            for batch in progress {
                #expect(batch.captures == Array(completed.captures.prefix(batch.captures.count)))
            }
            let pair = try #require(early.captures.first { $0.filename == "Frame_2.ARW" })
            #expect(pair.isPair)
            #expect(pair.files.count == 5)
            let collisions = early.captures.filter { $0.storageStem == "Frame_5" }
            #expect(collisions.count == 2)
            #expect(collisions.first { $0.isPair }?.files.count == 3)
            #expect(collisions.first { !$0.isPair }?.filename == "Frame_5.HEIC")
            let laterPair = try #require(completed.captures.first { $0.filename == "Frame_260.ARW" })
            #expect(laterPair.isPair)
            #expect(laterPair.files.count == 3)
        }
    }

    private func readAll(_ root: URL, recursive: Bool) async throws -> [PhotoCapture] {
        for try await result in PhotoLibrary.scan(root, recursive: recursive) where result.isComplete {
            return result.captures
        }
        return []
    }

    private func readCompleteScan(
        _ root: URL, previous: [PhotoCapture]? = nil, includingSubfolders: Bool = false, changedNames: Set<String>? = nil,
        expectedRoot: FolderScanRootIdentity? = nil
    ) async throws -> FolderScan {
        for try await result in PhotoLibrary.scan(root, previousCaptures: previous, includingSubfolders: includingSubfolders,
                                                  changedNames: changedNames,
                                                  expectedRoot: expectedRoot) where result.isComplete {
            return result
        }
        throw CocoaError(.fileReadUnknown)
    }

    private func withLibrary(_ work: (URL) async throws -> Void) async throws {
        let root = testPrivateDirectory.appendingPathComponent("framereview-scan-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await work(root)
    }
}
