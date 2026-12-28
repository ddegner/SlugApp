import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

struct CaptureInfoTests {
    @Test func readsTheRecordedClockAndOrientationCorrectedCameraFacts() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Portrait.jpg")
        try writeJPEG(url, withCaptureClock: true)

        let info = await CaptureInfo.read(for: url)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let cameraDay = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29)))
        #expect(info[.captureDate] == cameraDay.formatted(Date.FormatStyle(
            date: .abbreviated, time: .omitted, calendar: calendar, timeZone: .gmt
        )))
        #expect(info[.captureTime] == "23:02:57.0070 +05:45")
        #expect(info[.dimensions] == "9 × 13")
        #expect(info[.shutterSpeed] == "1/250 s")
        #expect(info[.aperture] == "ƒ/" + decimal(2.8))
        #expect(info[.iso] == "400")
        #expect(info[.focalLength] == "85 mm")
        #expect(info[.camera] == "Nikon Z 6")
        #expect(info[.lens] == "Test Lens")
        #expect(info[.exposureCompensation] == "+" + decimal(0.3) + " EV")
        let bytes = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(info[.fileSize] == ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))

        let partial = await CaptureInfo.read(for: url, includeImageFacts: false)
        let clockAndSize: Set<CaptureInfoField> = [.captureDate, .captureTime, .fileSize]
        for field in CaptureInfoField.allCases {
            #expect(partial[field] == (clockAndSize.contains(field) ? info[field] : nil))
        }
    }

    @Test func leavesCaptureClockEmptyForJPEGWithOnlyAnEditorialDate() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Editorial.jpg")
        try writeJPEG(url, withCaptureClock: false)
        let original = try Data(contentsOf: url)
        let packet = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:DateCreated="2002-01-30T01:02:03"/>
            </rdf:RDF>
            """.utf8)
        let length = packet.count + 2
        let marker = Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)])
        try (original.prefix(2) + marker + packet + original.dropFirst(2)).write(to: url)

        let editorial = try await XMPStore().readEmbedded(url)
        let info = await CaptureInfo.read(for: url)
        #expect(editorial.iptc[.dateCreated] == .text("2002-01-30T01:02:03"))
        #expect(info[.captureDate] == nil)
        #expect(info[.captureTime] == nil)
        #expect(info[.dimensions] == "9 × 13")
    }

    @Test func readsRAFExifWithinTheDeclaredJPEGAndRejectsInvalidBounds() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpeg = folder.appending(path: "Camera preview.jpg")
        let raf = folder.appending(path: "Raw fixture.raf")
        try writeJPEG(jpeg, withCaptureClock: true)
        let preview = try Data(contentsOf: jpeg)
        var header = Data(repeating: 0, count: 0x94)
        let signature = "FUJIFILMCCD-RAW ".utf8
        header.replaceSubrange(0..<signature.count, with: signature)
        header.replaceSubrange(0x54..<0x58, with: bigEndian(UInt32(header.count)))
        header.replaceSubrange(0x58..<0x5c, with: bigEndian(UInt32(preview.count)))
        try (header + preview).write(to: raf)
        #expect(PhotoLibrary.originalCaptureText(for: raf) == "2024-02-29T23:02:57.0070+05:45")
        #expect(PhotoLibrary.captureDateCreatedText(for: raf) == "2024-02-29T23:02:57.0070+05:45")

        header.replaceSubrange(0x58..<0x5c, with: bigEndian(.max))
        try (header + preview).write(to: raf)
        #expect(PhotoLibrary.originalCaptureText(for: raf) == nil)
    }

    @Test func readsX3FExifWithinTheIndexedCameraJPEG() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpeg = folder.appending(path: "Camera preview.jpg")
        let x3f = folder.appending(path: "Raw fixture.x3f")
        try writeJPEG(jpeg, withCaptureClock: true)
        let preview = try Data(contentsOf: jpeg)
        func word(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        let header = Data("FOVb".utf8) + word(0x0004_0002) + Data(count: 32)
        let cameraJPEG = Data("SECi".utf8) + word(0x0002_0000) + word(2) + word(18) + word(13) + word(9) + word(0) + preview
        let directory = Data("SECd".utf8) + word(0x0002_0000) + word(1)
            + word(UInt32(header.count)) + word(UInt32(cameraJPEG.count)) + Data("IMA2".utf8)
        let contents = header + cameraJPEG + directory
        try (contents + word(UInt32(header.count + cameraJPEG.count))).write(to: x3f)
        #expect(PhotoLibrary.originalCaptureText(for: x3f) == "2024-02-29T23:02:57.0070+05:45")

        try (contents + word(0)).write(to: x3f)
        #expect(PhotoLibrary.originalCaptureText(for: x3f) == nil)
    }

    @Test func cancelledReadDoesNotProduceStaleFacts() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Cancelled.jpg")
        try writeJPEG(url, withCaptureClock: true)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await CaptureInfo.read(for: url)
        }
        #expect(await worker.value == .empty)
    }

    @Test(arguments: [ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_INSPECTOR_RAW_FOLDER"]].compactMap { $0 })
    func readsRealCameraFixtures(_ path: String) async throws {
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let raf = await CaptureInfo.read(for: folder.appending(path: "01_Start.RAF"))
        #expect(raf[.captureTime] == "11:19:04")
        #expect(raf[.captureDate] != nil)
        #expect(raf[.camera] == "FUJIFILM X-T4")
        #expect(raf[.shutterSpeed] == "1/125 s")
        #expect(raf[.dimensions] == "6240 × 4160")

        let nef = await CaptureInfo.read(for: folder.appending(path: "02_Nikon.NEF"))
        #expect(nef[.captureTime] == "17:14:04.68 +01:00")
        #expect(nef[.iso] == "100")
        #expect(nef[.dimensions] == "6048 × 4024")
        #expect(nef[.camera] == "NIKON Z 6")

        let cr3 = await CaptureInfo.read(for: folder.appending(path: "03_Canon.CR3"))
        #expect(cr3[.captureTime] == "16:58:14.40 +01:00")
        #expect(cr3[.shutterSpeed] == decimal(0.3) + " s")
        #expect(cr3[.iso] == "100")

        let arw = await CaptureInfo.read(for: folder.appending(path: "04_Sony.ARW"))
        #expect(arw[.captureTime] == "16:38:13 +01:00")
        #expect(arw[.shutterSpeed] == "1/50 s")
        #expect(arw[.dimensions] == "6000 × 4000")

        let dng = await CaptureInfo.read(for: folder.appending(path: "05_Ricoh.DNG"))
        #expect(dng[.captureTime] == "18:09:19")
        #expect(dng[.shutterSpeed] == "1/400 s")
        #expect(dng[.focalLength] == decimal(18.3) + " mm")
    }

    private func makeTemporaryFolder() throws -> URL {
        let folder = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func writeJPEG(_ url: URL, withCaptureClock: Bool, iso: Int = 400, fraction: String = "0070",
                   offset: String = "+05:45") throws {
        let context = try #require(CGContext(data: nil, width: 13, height: 9, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        var exif: [CFString: Any] = [
            kCGImagePropertyExifExposureTime: 0.004,
            kCGImagePropertyExifFNumber: 2.8,
            kCGImagePropertyExifISOSpeedRatings: [iso],
            kCGImagePropertyExifFocalLength: 85,
            kCGImagePropertyExifLensModel: "Test Lens",
            kCGImagePropertyExifExposureBiasValue: 0.3,
        ]
        if withCaptureClock {
            exif[kCGImagePropertyExifDateTimeOriginal] = "2024:02:29 23:02:57"
            exif[kCGImagePropertyExifSubsecTimeOriginal] = fraction
            exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "NIKON CORPORATION", kCGImagePropertyTIFFModel: "Nikon Z 6",
            ],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }

    private func decimal(_ number: Double) -> String {
        number.formatted(.number.grouping(.never).precision(.fractionLength(0...1)))
    }

    private func bigEndian(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }
}
