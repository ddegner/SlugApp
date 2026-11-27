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

    @MainActor @Test func allTenStockSortsResolveFilesAndReverseEveryResult() async throws {
        try await verifyStockSortOrders()
    }

    @MainActor @Test(arguments: [ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_STOCK_SORT_ARW"]].compactMap { $0 })
    func allTenStockSortsKeepARealRAWAndItsJPEGInOneCapture(_ path: String) async throws {
        // The public Sony ILCE-7M3 _DSC0009.ARW is 6000 × 4000, 32 mm, and ISO 400.
        try await verifyStockSortOrders(pairedRAW: URL(filePath: path))
    }

    @MainActor
    private func verifyStockSortOrders(pairedRAW: URL? = nil) async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        try writeImage(photos.appending(path: "A.JPG"), width: 300, height: 180, iso: 100, orientation: 6,
                       serial: "Body 10", focalLength: 70, byteCount: 12_288)
        let tie = photos.appending(path: "B2.JPG")
        try writeImage(tie, width: 160, height: 200, iso: 1600, orientation: 1,
                       serial: "Body 2", focalLength: 200, byteCount: 8_192)
        try FileManager.default.copyItem(at: tie, to: photos.appending(path: "B10.JPG"))
        try writeImage(photos.appending(path: "C.PNG"), format: .png, width: 32, height: 32)
        try writeImage(photos.appending(path: "D.JPG"), width: 100, height: 300, iso: 800, orientation: 1,
                       serial: "Body 20", focalLength: 24, byteCount: 4_096)
        try Data([0]).write(to: photos.appending(path: "A.WAV"))
        try cropPacket(#"c:HasCrop="True" c:CropLeft="0.1" c:CropTop="0.2" c:CropRight="0.8" c:CropBottom="0.7""#)
            .write(to: photos.appending(path: "A.xmp"))
        try cropPacket(#"c:HasCrop="True""#).write(to: photos.appending(path: "C.xmp"))
        if let pairedRAW {
            try FileManager.default.copyItem(at: pairedRAW, to: photos.appending(path: "E.ARW"))
            try writeImage(photos.appending(path: "E.JPG"), width: 24, height: 64, iso: 3200, orientation: 1,
                           serial: "Body 30", focalLength: 12, byteCount: 2_048)
            try cropPacket(#"c:HasCrop="False""#).write(to: photos.appending(path: "E.xmp"))
        }

        let workspace = Workspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.preferPairedJPEG = false
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        let stems = pairedRAW == nil ? ["A", "B2", "B10", "C", "D"] : ["A", "B2", "B10", "C", "D", "E"]
        try #require(tab.captures.count == stems.count && Set(tab.captures.map(\.storageStem)) == Set(stems))
        let byStem = Dictionary(uniqueKeysWithValues: tab.captures.map { ($0.storageStem, $0) })
        if pairedRAW != nil {
            let pair = try #require(byStem["E"])
            #expect(pair.isPair)
            #expect(pair.filename == "E.ARW")
            #expect(pair.raster?.url.lastPathComponent == "E.JPG")
            #expect(pair.formatLabel == "ARW + JPG")
        }

        let selected = try #require(byStem["A"])
        let focused = try #require(byStem["B2"])
        let selection = Set([selected.id, focused.id])
        workspace.select(selected.id)
        workspace.select(focused.id, modifiers: .command)
        try #require(tab.selection == selection && tab.focus == focused.id)
        for (stem, isTagged, color) in [("A", true, LocalLabel.red), ("B2", false, .blue),
                                       ("B10", false, .blue), ("D", true, .green)] {
            let capture = try #require(byStem[stem])
            workspace.saved.marks[capture.id] = LocalMark(picked: isTagged, label: color)
        }

        // The second value is the paired RAW's position when the public fixture is enabled.
        let orders: [(stems: [String], pairedIndex: Int)] = [
            (["A", "B2", "B10", "D", "C"], 4), // File Type
            (["C", "B2", "B10", "A", "D"], 5), // Camera Serial Number
            (["C", "B2", "B10", "D", "A"], 1), // Tag and Color Class
            (["C", "D", "B2", "B10", "A"], 1), // File Size
            (["B2", "B10", "C", "D", "A"], 4), // Sound
            (["C", "B2", "B10", "D", "A"], 4), // Crop
            (["C", "D", "B2", "B10", "A"], 0), // Width
            (["C", "B2", "B10", "A", "D"], 1), // Height
            (["C", "D", "A", "B2", "B10"], 1), // Lens (focal length)
            (["C", "A", "D", "B2", "B10"], 5), // ISO
        ]
        for (preset, order) in zip(ReviewCustomSortPreset.defaults, orders) {
            var expected = order.stems
            if pairedRAW != nil { expected.insert("E", at: order.pairedIndex) }
            workspace.selectCustomSort(preset, in: tab)
            await tab.customSortTask?.value
            #expect(tab.customSortResult?.preset == preset, "\(preset.name)")
            #expect(tab.visible.map(\.storageStem) == expected, "\(preset.name)")

            tab.reverse = true
            workspace.changeFilters()
            #expect(tab.visible.map(\.storageStem) == Array(expected.reversed()), "\(preset.name) reversed")
            #expect(tab.selection == selection && tab.focus == focused.id, "\(preset.name)")
            tab.reverse = false
            workspace.changeFilters()
        }
    }

    @Test func stockFileTypeGroupsJPEGAliasesAndPairsByFilename() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["B.JPG", "C.PNG", "M.ARW", "M.JPEG", "Z.JPEG"] {
            // Indexing and File Type only need recognized filenames.
            try Data([0]).write(to: folder.appending(path: name))
        }
        let captures = try await readCaptures(folder)
        #expect(captures.count == 4)
        let pair = try #require(captures.first { $0.isPair })
        #expect(pair.filename == "M.ARW" && pair.formatLabel == "ARW + JPEG")

        var renamedStock = ReviewCustomSortPreset.defaults[0]
        renamedStock.name = "My File Type"
        let customType = ReviewCustomSortPreset(slot: 2, name: "My Type Expression", primary: "{type}")
        for (preset, expected) in [(renamedStock, ["B.JPG", "M.ARW", "Z.JPEG", "C.PNG"]),
                                   (customType, ["M.ARW", "Z.JPEG", "B.JPG", "C.PNG"])] {
            let sort = try preset.compiled()
            let rows = captures.map { ReviewCustomSort.Row(capture: $0, keys: sort.keys(for: $0)) }
            #expect(names(sort.ordered(rows), captures) == expected)
        }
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

    @MainActor @Test func stockDimensionsUseEXIFOrientationAndCustomDimensionsStayStored() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photos = folder.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        try writeImage(photos.appending(path: "A.JPG"), width: 20, height: 9, orientation: 6)
        try writeImage(photos.appending(path: "B.JPG"), width: 12, height: 18)
        let workspace = Workspace(supportDirectory: folder.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.preferPairedJPEG = false
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value

        var presets = ReviewCustomSortPreset.defaults
        presets[0].primary = "{width}"
        presets[1].primary = "{height}"
        try workspace.saveCustomSorts(presets)
        for (preset, expected) in [(presets[6], ["A.JPG", "B.JPG"]), (presets[7], ["B.JPG", "A.JPG"]),
                                   (presets[0], ["B.JPG", "A.JPG"]), (presets[1], ["A.JPG", "B.JPG"])] {
            workspace.selectCustomSort(preset, in: tab)
            await tab.customSortTask?.value
            #expect(tab.visible.map(\.filename) == expected)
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
        try writeImage(image, width: 20, height: 18, iso: 100, orientation: 1)
        try writeImage(plain, width: 20, height: 18, iso: 100, orientation: 1)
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

    private func writeImage(
        _ url: URL, format: UTType = .jpeg, width: Int, height: Int, iso: Int? = nil, orientation: Int = 1,
        serial: String? = nil, focalLength: Int? = nil, byteCount: Int? = nil
    ) throws {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let target = try #require(CGImageDestinationCreateWithURL(url as CFURL, format.identifier as CFString, 1, nil))
        var exif: [CFString: Any] = [:]
        if let iso { exif[kCGImagePropertyExifISOSpeedRatings] = [iso] }
        if let serial { exif[kCGImagePropertyExifBodySerialNumber] = serial }
        if let focalLength { exif[kCGImagePropertyExifFocalLength] = focalLength }
        let properties: [CFString: Any] = [kCGImagePropertyOrientation: orientation, kCGImagePropertyExifDictionary: exif]
        CGImageDestinationAddImage(target, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(target))
        if let byteCount {
            let data = try Data(contentsOf: url)
            try #require(data.count <= byteCount)
            // Trailing bytes preserve the JPEG image and make the size order independent of the encoder.
            try (data + Data(count: byteCount - data.count)).write(to: url)
        }
    }
}
