import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

struct CustomReviewSortTests {
    @Test func allTenDefaultSlotsCompileAndOnlyRequestTheirSources() throws {
        let presets = ReviewCustomSortPreset.defaults
        #expect(presets.map(\.slot) == Array(1...10))
        let compiled = try presets.map { try $0.compiled() }
        #expect(zip(presets, compiled).filter { $0.1.needsCameraFacts }.map { $0.0.slot } == [2, 7, 8, 9, 10])
        #expect(zip(presets, compiled).filter { $0.1.needsMarks }.map { $0.0.slot } == [3])
        #expect(zip(presets, compiled).filter { $0.1.needsCrop }.map { $0.0.slot } == [6])
        #expect(compiled.allSatisfy { !$0.needsEditorialMetadata && !$0.needsCaptureDate })
    }

    @Test func invalidExpressionsFailBeforeReplacingThePreset() throws {
        var preset = ReviewCustomSortPreset.defaults[0]
        preset.primary = "Literal without a variable"
        #expect(throws: ReviewCustomSortError.invalidPattern) { try preset.compiled() }
        preset.primary = "{filename"
        #expect(throws: ReviewCustomSortError.invalidPattern) { try preset.compiled() }
        preset.primary = "{nonexistent}"
        #expect(throws: ReviewCustomSortError.unknownVariable("nonexistent")) { try preset.compiled() }
        preset.primary = "{filename:0:rx}"
        #expect(throws: ReviewCustomSortError.unsupportedModifier(":0:rx")) { try preset.compiled() }
        preset.primary = "{filename}"
        preset.name = " \n"
        #expect(throws: ReviewCustomSortError.invalidName) { try preset.compiled() }
    }

    @Test func numericPrimaryAndReverseSecondaryKeepFilenameTiesDeterministic() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, count) in [("A.JPG", 210), ("Z.JPG", 100), ("B10.JPG", 10), ("B2.JPG", 10), ("C.JPG", 10)] {
            try Data(count: count).write(to: folder.appending(path: name))
        }
        let captures = try await readCaptures(folder)
        let sizeOnly = try ReviewCustomSortPreset.defaults[3].compiled()
        let sizeRows = captures.map { ReviewCustomSort.Row(capture: $0, keys: sizeOnly.keys(for: $0)) }
        #expect(names(sizeOnly.ordered(sizeRows), captures) == ["B2.JPG", "B10.JPG", "C.JPG", "Z.JPG", "A.JPG"])

        let preset = ReviewCustomSortPreset(slot: 1, name: "Sizes and ratings", primary: "{size}", secondary: "{numstars}",
                                            reverseSecondary: true)
        let secondary = try preset.compiled()
        let rows = captures.map {
            ReviewCustomSort.Row(capture: $0, keys: secondary.keys(for: $0, rating: $0.filename == "C.JPG" ? 5 : 2))
        }
        #expect(names(secondary.ordered(rows), captures) == ["C.JPG", "B2.JPG", "B10.JPG", "Z.JPG", "A.JPG"])
    }

    @Test func compositeMetadataUsesOverlayValuesAndLeavesMissingValuesDistinct() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A.JPG", "B.JPG", "C.JPG", "D.JPG"] {
            try Data(count: 1).write(to: folder.appending(path: name))
        }
        let captures = try await readCaptures(folder)
        let preset = ReviewCustomSortPreset(slot: 2, name: "Assignment", primary: "{city:0:UC} - {headline}",
                                            secondary: "{colorclassval}", reverseSecondary: true)
        let sort = try preset.compiled()
        #expect(sort.needsEditorialMetadata)
        #expect(sort.needsMarks)
        let rows = captures.map { capture in
            let metadata = switch capture.filename {
            case "A.JPG": XMPMetadata(headline: "Story 10", iptc: [.city: .text("Cambridge")])
            case "B.JPG", "C.JPG": XMPMetadata(headline: "Story 2", iptc: [.city: .text("cambridge")])
            default: XMPMetadata()
            }
            let keys = sort.keys(for: capture, metadata: metadata, label: capture.filename == "C.JPG" ? .blue : .red)
            return ReviewCustomSort.Row(capture: capture, keys: keys)
        }
        #expect(names(sort.ordered(rows), captures) == ["D.JPG", "C.JPG", "B.JPG", "A.JPG"])
    }

    @Test func substringCriteriaCanGroupByAnExtractedFilenamePart() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A_B12.JPG", "B_A12.JPG", "C_A10.JPG", "D_B10.JPG"] {
            try Data(count: 1).write(to: folder.appending(path: name))
        }
        let captures = try await readCaptures(folder)
        let sort = try ReviewCustomSortPreset(
            slot: 1, name: "Filename tail", primary: "{fbas:-3,-2:lc}", secondary: "{fbas:-2}"
        ).compiled()
        let rows = captures.map { ReviewCustomSort.Row(capture: $0, keys: sort.keys(for: $0)) }
        #expect(names(sort.ordered(rows), captures) == ["C_A10.JPG", "B_A12.JPG", "D_B10.JPG", "A_B12.JPG"])
    }

    @Test func cameraDimensionsAreUnrotatedAndSoundUsesTheGroupedCompanion() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeJPEG(folder.appending(path: "A.JPG"), width: 20, height: 9, iso: 100, orientation: 6)
        try writeJPEG(folder.appending(path: "B.JPG"), width: 12, height: 18, iso: 1600, orientation: 1)
        try Data(count: 1).write(to: folder.appending(path: "B.WAV"))
        let captures = try await readCaptures(folder)
        let facts = Dictionary(uniqueKeysWithValues: captures.compactMap { capture in
            ReviewSortCameraFacts.read(from: capture.primary.url).map { (capture.id, $0) }
        })
        #expect(facts.count == 2)

        for (slot, expected) in [(5, ["A.JPG", "B.JPG"]), (7, ["B.JPG", "A.JPG"]),
                                 (8, ["A.JPG", "B.JPG"]), (10, ["A.JPG", "B.JPG"])] {
            let sort = try ReviewCustomSortPreset.defaults[slot - 1].compiled()
            let rows = captures.map { ReviewCustomSort.Row(capture: $0, keys: sort.keys(for: $0, camera: facts[$0.id])) }
            #expect(names(sort.ordered(rows), captures) == expected)
        }
    }

    @Test func cropCriteriaDistinguishKnownCropFromUnknownMetadata() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A.JPG", "B.JPG", "C.JPG"] {
            try Data(count: 1).write(to: folder.appending(path: name))
        }
        let captures = try await readCaptures(folder)
        let crop = try ReviewCustomSortPreset.defaults[5].compiled()
        let rows = captures.map { capture in
            let state: Bool? = switch capture.filename {
            case "A.JPG": true
            case "B.JPG": nil
            default: false
            }
            return ReviewCustomSort.Row(capture: capture, keys: crop.keys(for: capture, hasCrop: state))
        }
        #expect(names(crop.ordered(rows), captures) == ["B.JPG", "C.JPG", "A.JPG"])
    }

    @Test func cropReaderUsesTheNamespaceAndRespectsAnExplicitSidecarClear() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appending(path: "Crop.JPG")
        let plain = folder.appending(path: "Plain.JPG")
        try writeJPEG(image, width: 20, height: 18, iso: 100, orientation: 1)
        try writeJPEG(plain, width: 20, height: 18, iso: 100, orientation: 1)
        let crop = cropPacket(#"c:HasCrop="True" c:CropLeft="0.1" c:CropTop="0.2" c:CropRight="0.8" c:CropBottom="0.7""#)
        try embed(crop, in: image)
        let captures = try await readCaptures(folder)
        let cropped = try #require(captures.first { $0.filename == "Crop.JPG" })
        let uncropped = try #require(captures.first { $0.filename == "Plain.JPG" })
        #expect(PhotoCropMetadata.hasCrop(for: cropped) == true)
        #expect(PhotoCropMetadata.hasCrop(for: uncropped) == false)

        try cropPacket(#"c:HasCrop="False""#).write(to: cropped.sidecar)
        #expect(PhotoCropMetadata.hasCrop(for: cropped) == false)
        try cropPacket(#"c:HasCrop="True" c:CropLeft="0.8" c:CropTop="0.1" c:CropRight="0.2" c:CropBottom="0.9""#)
            .write(to: cropped.sidecar, options: .atomic)
        #expect(PhotoCropMetadata.hasCrop(for: cropped) == nil)
    }

    @Test(arguments: [ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_PHOTO_MECHANIC_CROP"]].compactMap { $0 })
    func readsCropWrittenByCurrentPhotoMechanic(_ path: String) async throws {
        let image = URL(fileURLWithPath: path)
        let captures = try await readCaptures(image.deletingLastPathComponent())
        let capture = try #require(captures.first { $0.filename == image.lastPathComponent })
        #expect(PhotoCropMetadata.hasCrop(for: capture) == true)
    }

    private func cropPacket(_ attributes: String) -> Data {
        Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" \(attributes)/>
            </rdf:RDF>
            """.utf8)
    }

    private func embed(_ packet: Data, in url: URL) throws {
        let jpeg = try Data(contentsOf: url)
        let xmp = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + packet
        let length = xmp.count + 2
        let header = Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)])
        try (jpeg.prefix(2) + header + xmp + jpeg.dropFirst(2)).write(to: url)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func readCaptures(_ folder: URL) async throws -> [PhotoCapture] {
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { return scan.captures }
        Issue.record("Expected the generated folder to finish scanning.")
        return []
    }

    private func names(_ ids: [String], _ captures: [PhotoCapture]) -> [String] {
        let byID = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, $0.filename) })
        return ids.compactMap { byID[$0] }
    }

    private func writeJPEG(_ url: URL, width: Int, height: Int, iso: Int, orientation: Int) throws {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let target = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [iso]]
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(target))
    }
}
