import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct HEIFCaptureMetadataTests {
    @Test func sonyPreviewCorrectsOnlyTheUniqueCodedSizeInAPrivateHeader() throws {
        let active = box("ispe", be(0) + be(1440) + be(1080))
        let coded = box("ispe", be(0) + be(1472) + be(1088))
        let small = box("ispe", be(0) + be(320) + be(240))
        func header(_ properties: Data) -> Data {
            box("meta", be(0) + box("iprp", box("ipco", properties)))
        }
        let original = header(small + active) + box("mdat", active)
        let input = MetadataBuffer(bytes: original)
        #expect(try HEIFCaptureMetadata.sonyPreviewHeader(in: input) == header(small + coded))
        #expect(try input.read(0..<input.length) == original)
        for other in [small, active + active, active + coded, coded] {
            let sample = MetadataBuffer(bytes: header(other) + box("mdat", active))
            #expect(try HEIFCaptureMetadata.sonyPreviewHeader(in: sample) == nil)
        }
    }

    @Test func onlyTheLinkedSonyJPEGInheritsThePrimaryTurn() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let linked = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "SlugWorkerTests/Fixtures/LinkedPreview.HIF")
        let exif = be(0) + (try #require(exifTIFF(in: linked)))
        let pixels = try #require(CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let jpeg = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try #require(pixels.makeImage()), nil)
        try #require(CGImageDestinationFinalize(encoder))
        let payload = exif + (jpeg as Data) + Data([255, 0, 13])
        let image = directory.appendingPathComponent("A.HIF")
        let media = MediaPipeline()
        let brand = box("ftyp", Data("mif1".utf8) + be(0))
        let handler = box("hdlr", be(0) + be(0) + Data("pict".utf8) + Data(count: 13))
        let primary = box("pitm", be(0) + be(1, width: 2))
        let entries = itemInfo(1, type: "grid") + itemInfo(2, type: "jpeg") + itemInfo(3, type: "Exif")
        let info = box("iinf", be(0x01000000) + be(3) + entries)
        let locations = box("iloc", be(0x02000000) + be(0x4480, width: 2) + be(2)
            + location(3, extents: [(0, UInt64(exif.count))])
            + location(2, extents: [(UInt64(exif.count), UInt64(jpeg.length + 3))]))
        for (turn, target) in [(1, 1), (3, 1), (3, 3), (4, 1)] {
            let refs = box("iref", be(0x01000000) + reference(3, to: 1)
                + box("thmb", be(2) + be(1, width: 2) + be(UInt64(target))))
            let sizes = box("ispe", be(0) + be(8448) + be(6336)) + box("ispe", be(0) + be(160) + be(120))
            let props = box("ipco", sizes + box("irot", Data([UInt8(turn)])) + box("pixi", be(0) + Data([3,10,10,10])))
            let map = box("ipma", be(0) + be(2) + Data([0,1,3,3,4,1, 0,2,1,2]))
            let tables = be(0) + handler + primary + info + refs + locations
            let input = brand + box("meta", tables + box("iprp", props + map) + box("idat", payload))
            try input.write(to: image, options: .atomic)
            let file = try #require(PhotoFile(url: image, kind: .raster))
            let request = ReviewImageRequest(url: file.url, revision: file.revision, isRAW: false,
                                             representation: .thumbnail, maximumPixelSize: 384)
            let result = await media.embeddedGridThumbnail(for: request)
            if target == 1 && turn < 4 {
                let tiny = try #require(try CameraThumbnail.read(MetadataBuffer(bytes: input), suffix: "hif"))
                #expect(tiny.jpeg == jpeg as Data)
                #expect(tiny.orientation == (turn == 1 ? 8 : 6))
                #expect(result?.pixelWidth == 120 && result?.pixelHeight == 160)
            } else {
                #expect(result == nil)
            }
            #expect(media.peekCachedImage(for: request) == nil)
        }
    }

    @Test func pairedHIFDoesNotSubstituteALighterThumbnailForAnUnreadablePrimary() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "SlugWorkerTests/Fixtures/LinkedPreview.HIF")
        let original = try Data(contentsOf: fixture)
        let url = directory.appending(path: "Pair.HIF")
        try original.write(to: url)
        try Data("Unreadable".utf8).write(to: directory.appending(path: "Pair.ARW"))
        let group = try #require(try PhotoLibrary.currentCapture(containing: url))
        let file = try #require(group.raster)
        #expect(group.isPair && file.url == url)
        let media = MediaPipeline()
        for size in [192, 384, 512, 1280] {
            let request = ReviewImageRequest(url: url, revision: file.revision, isRAW: false,
                representation: size == 1280 ? .browsingFit : .thumbnail, maximumPixelSize: size)
            await #expect(throws: ReviewMediaError.self) {
                try await media.image(for: request, priority: .preview)
            }
            #expect(media.peekCachedImage(for: request) == nil)
        }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func pairedHIFReadsBothImagesAndSavesOneSharedSidecar() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = directory.appendingPathComponent("Camera.ARW")
        let hif = directory.appendingPathComponent("Camera.HIF")
        let sidecar = directory.appendingPathComponent("Camera.xmp")
        try SonyARWFixture().file(packet: SonyARWFixture.packet).write(to: raw)
        try FileManager.default.moveItem(at: nativeHEIC(in: directory), to: hif)
        let originalHIF = try Data(contentsOf: hif)
        let pair = try #require(try PhotoLibrary.currentCapture(containing: hif))
        try #require(pair.primary.url == raw && pair.raster?.url == hif)
        #expect(pair.pairedJPEGMetadataSource == nil)
        let store = XMPStore()
        let before = try await store.readReviewMetadata(for: pair)
        #expect(before.values.label == "Blue")
        #expect(before.values.iptc[.dateCreated] == .text("2024-02-29T23:02:57"))
        let edit = XMPPatch(rating: .set(4), caption: .set("One photograph"))
        let plan = try await store.planCaptureWrite(edit, to: pair, policy: .default)
        #expect(plan.destinationURLs == [sidecar])
        let writer = CaptureMetadataWriter(store: store, images: store, folder: directory)
        let (_, pending) = try await writer.commit(plan, for: pair, jobID: UUID())
        #expect(pending == nil)
        let reopened = try #require(try PhotoLibrary.currentCapture(containing: raw))
        #expect(reopened.isPair && reopened.sidecar == sidecar)
        let values = try await store.readReviewMetadata(for: reopened).values
        #expect(values.rating == 4 && values.caption == "One photograph")
        #expect(pair.primary.isCurrent())
        #expect(try Data(contentsOf: hif) == originalHIF)
        #expect(!FileManager.default.fileExists(atPath: hif.appendingPathExtension("xmp").path))
    }

    @Test func readsPhysicalExifAndEditorialFromNativeHEIC() throws {
        try withTemporaryDirectory { directory in
            let image = try nativeHEIC(in: directory)
            let before = try Data(contentsOf: image)
            let facts = try CameraHeader.read(MetadataBuffer(bytes: before), suffix: "heic")
            #expect(PhotoLibrary.originalCaptureText(for: facts) == "2024-02-29T23:02:57.0070+05:45")
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2024-02-29T23:02:57.0070+05:45")

            let packet = try #require(BMFFCaptureMetadata(image: image)?.editorialPacket(from: image))
            #expect(String(decoding: packet, as: UTF8.self).contains("photoshop:DateCreated"))
            #expect(try Data(contentsOf: image) == before)
        }
    }

    @Test func readsOnlyThePrimaryImagesMetadataAcrossItemDataExtents() throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("ItemData.hif")
            try fixture(.valid, exif: tiff).write(to: image)
            #expect(exifTIFF(in: image) == tiff)
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2024-02-29T23:02:57.0070+05:45")
            #expect(BMFFCaptureMetadata(image: image)?.editorialPacket(from: image) == editorial)
        }
    }

    @Test func validatesOnlyPrimaryRelatedDescriptionsWhilePreservingEarlierReplay() throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("Primary.heif")
            try fixture(.valid, exif: tiff, auxiliaryName: String(repeating: "a", count: 4097)).write(to: image)
            #expect(exifTIFF(in: image) == tiff)
            #expect(editorialPacket(in: image) == editorial)
            #expect(exifTIFF(in: image, primaryDescriptionsOnly: false) == nil)
            #expect(editorialPacket(in: image, primaryDescriptionsOnly: false) == nil)

            try fixture(.valid, exif: tiff, primaryDescriptionIncludesName: false).write(to: image)
            #expect(exifTIFF(in: image) == nil)
            #expect(editorialPacket(in: image) == nil)

            try fixture(.ambiguous, exif: tiff).write(to: image)
            #expect(exifTIFF(in: image) == nil)
            #expect(editorialPacket(in: image) == nil)
        }
    }

    @Test func limitsBufferedInformationAndReferenceTables() throws {
        try withTemporaryDirectory { directory in
            let tiff = try #require(exifTIFF(in: nativeHEIC(in: directory)))
            let image = directory.appendingPathComponent("TableLimits.heif")
            let cap = 1024 * 1024

            try fixture(.valid, exif: tiff, auxiliaryName: String(repeating: "a", count: cap / 2 - 1024),
                        referencePadding: cap - 1024).write(to: image)
            #expect(exifTIFF(in: image) == tiff)
            #expect(editorialPacket(in: image) == editorial)

            try fixture(.valid, exif: tiff, auxiliaryName: String(repeating: "a", count: cap / 2)).write(to: image)
            #expect(exifTIFF(in: image) == nil)
            #expect(editorialPacket(in: image) == nil)

            try fixture(.valid, exif: tiff, referencePadding: cap).write(to: image)
            #expect(exifTIFF(in: image) == nil)
            #expect(editorialPacket(in: image) == nil)
        }
    }

    @Test func frameDetailsDistinguishesEmbeddedEditorialDateFromCaptureTime() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try nativeHEIC(in: directory)
        let source = try #require(BMFFCaptureMetadata(image: image))
        let packet = try #require(source.editorialPacket(from: image))
        let packetDate = try #require(packet.range(of: Data("2024-02-29T23:02:57".utf8)))
        let editorialDate = "2002-01-30T01:02:03"
        var withEditorial = packet
        withEditorial.replaceSubrange(packetDate, with: editorialDate.utf8)

        var contents = try Data(contentsOf: image)
        let packetRange = try #require(contents.range(of: packet))
        contents.replaceSubrange(packetRange, with: withEditorial)
        try contents.write(to: image)
        let store = XMPStore()
        let embeddedEditorial = try await store.readEmbedded(image)
        #expect(embeddedEditorial.iptc[.dateCreated] == .text(editorialDate))
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2024-02-29T23:02:57.0070+05:45")

        let mime = try #require(contents.range(of: Data("mime\0application/rdf+xml\0".utf8)))
        contents.replaceSubrange(mime, with: "mime\0application/x-empty\0".utf8)
        contents.replaceSubrange(packetRange, with: Data(repeating: 0, count: packetRange.count))
        try contents.write(to: image)
        let exifOnly = try await store.readEmbedded(image)
        #expect(exifOnly.iptc[.dateCreated] == nil)
        #expect(source.editorialPacket(from: image) == nil)
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2024-02-29T23:02:57.0070+05:45")
    }

    @Test func qualifiedPrimaryHEIFIdentityCannotBeShadowedByAnAppend() throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("Qualified.heif")
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            try fixture(.valid, exif: tiff, xmp: PhotoMechanicCreatorIdentityTemplateTests.qualifiedIdentityPacket).write(to: image)
            try PhotoMechanicCreatorIdentityTemplateTests.checkEmbeddedIdentityProtection(image, sidecar: sidecar)
        }
    }

    @Test func qualifiedPrimaryHEIFPeopleShownCannotBeShadowedByAnAppend() throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("QualifiedPeople.heif")
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let xmp = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
                xmlns:desk="urn:test:metadata">
                <ext:PersonInImage><rdf:Bag><rdf:li desk:key="keep">Old Person</rdf:li></rdf:Bag></ext:PersonInImage>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
            let original = fixture(.valid, exif: tiff, xmp: xmp)
            try original.write(to: image)
            let append = XMPPatch(iptcAppends: [.personsShown: .list(["New Person"])])
            #expect(throws: XMPStoreError.unsupportedProperty("Iptc4xmpExt:PersonInImage")) {
                try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image)
            }
            let duplicate = XMPPatch(iptcAppends: [.personsShown: .list(["Old Person"])])
            #expect(try XMPStore.renderCopySidecar(duplicate, sourceSidecar: sidecar, sourceImage: image) == nil)
            #expect(try Data(contentsOf: image) == original)
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        }
    }

    @Test(arguments: ["heif", "avif"])
    func positionalCategoriesDistinguishMissingFromCompetingOrUnreadablePrimaryXMP(_ suffix: String) throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("Positional.\(suffix)")
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let brand = suffix == "avif" ? "avif" : "mif1"
            let change = XMPPatch(supplementalCategoryEdits: [.third: .set("Photo desk")])
            try fixture(.valid, exif: tiff, xmpAttachedToPrimary: false, stillBrand: brand).write(to: image)
            let absent = try #require(try XMPStore.renderCopySidecar(change, sourceSidecar: sidecar, sourceImage: image))
            #expect(try XMPPacket(absent).metadata().iptc[.supplementalCategories] == .list([" ", " ", "Photo desk"]))

            let competing = fixture(.ambiguous, exif: tiff, stillBrand: brand)
            let malformed = fixture(.valid, exif: tiff, xmp: Data([0xff]), stillBrand: brand)
            let unavailable = fixture(.valid, exif: tiff, xmpLocationReadable: false, stillBrand: brand)
            for bytes in [competing, malformed, unavailable] {
                try bytes.write(to: image)
                #expect(throws: XMPStoreError.invalidPacket) {
                    try XMPStore.renderCopySidecar(change, sourceSidecar: sidecar, sourceImage: image)
                }
                let append = XMPPatch(iptcAppends: [.creatorIdentity: .list(["New identity"])])
                #expect(throws: XMPStoreError.invalidPacket) {
                    try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image)
                }
                #expect(try Data(contentsOf: image) == bytes)
                #expect(!FileManager.default.fileExists(atPath: sidecar.path))
                let unrelated = XMPPatch(caption: .set("Desk caption"), captionPlacement: .append)
                let rendered = try #require(try XMPStore.renderCopySidecar(unrelated, sourceSidecar: sidecar, sourceImage: image))
                #expect(try XMPPacket(rendered).metadata().caption == "Desk caption")
            }
        }
    }

    @Test func stripsOneTrailingNULFromUTF8EditorialXMP() throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("Terminated.hif")
            let utf8 = editorial + Data([0])
            try fixture(.valid, exif: tiff, xmp: utf8).write(to: image)
            #expect(editorialPacket(in: image) == editorial)
            #expect(editorialPacket(in: image, stripsPacketTerminator: false) == utf8)

            let text = String(decoding: editorial, as: UTF8.self)
            for encoding in [String.Encoding.utf16LittleEndian, .utf32LittleEndian] {
                let wideXML = try #require(text.data(using: encoding))
                #expect(wideXML.last == 0)
                try fixture(.valid, exif: tiff, xmp: wideXML).write(to: image)
                #expect(editorialPacket(in: image) == wideXML)
            }

            for invalid in [Data([0]), editorial + Data([0, 0])] {
                try fixture(.valid, exif: tiff, xmp: invalid).write(to: image)
                #expect(editorialPacket(in: image) == invalid)
                #expect(throws: XMPStoreError.invalidPacket) { try XMPPacket(invalid) }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_IPHONE_HEIC"] != nil))
    func readsBothClocksFromThePublicIPhone15ProFixture() async throws {
        // Original IMG_1159.HEIC attached to https://github.com/strukturag/libheif/issues/1190.
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_IPHONE_HEIC"])
        let image = URL(fileURLWithPath: path)
        let recorded = try await XMPStore().readEmbedded(image)
        #expect(recorded.iptc[.dateCreated] == .text("2024-06-16T06:02:33"))
        #expect(PhotoLibrary.captureDateCreatedText(for: image) == "2024-06-16T06:02:33.409+08:00")
        let facts = try #require(try CaptureMetadataFile.withFile(image) { try CameraHeader.read($0, suffix: "heic") })
        #expect(PhotoLibrary.originalCaptureText(for: facts) == "2024-06-16T06:02:33.409+08:00")
    }

    enum Layout: CaseIterable {
        case valid
        case unrelated
        case ambiguous
        case outsideItemData
        case overflow
        case duplicateLocation
        case externalReference
        case wrongBrand
    }

    @Test(arguments: Layout.allCases.filter { $0 != .valid })
    func refusesInapplicableOrInvalidHEIFMetadata(_ layout: Layout) throws {
        try withTemporaryDirectory { directory in
            let native = try nativeHEIC(in: directory)
            let tiff = try #require(exifTIFF(in: native))
            let image = directory.appendingPathComponent("Rejected.heif")
            try fixture(layout, exif: tiff).write(to: image)
            #expect(exifTIFF(in: image) == nil)
            #expect(PhotoLibrary.captureDateCreatedText(for: image) == nil)
        }
    }

    private let editorial = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" photoshop:DateCreated="2006-05-04"/>
        </rdf:RDF>
        """.utf8)

    private func temporaryDirectory() throws -> URL {
        let directory = testTemporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func withTemporaryDirectory(_ use: (URL) throws -> Void) throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try use(directory)
    }

    private func nativeHEIC(in directory: URL) throws -> URL {
        let image = directory.appendingPathComponent("Camera.heic")
        let context = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let source = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(image as CFURL, UTType.heic.identifier as CFString, 1, nil))
        let exif: [CFString: String] = [
            kCGImagePropertyExifDateTimeOriginal: "2024:02:29 23:02:57",
            kCGImagePropertyExifSubsecTimeOriginal: "0070",
            kCGImagePropertyExifOffsetTimeOriginal: "+05:45",
        ]
        CGImageDestinationAddImage(encoder, source, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        try #require(CGImageDestinationFinalize(encoder))
        return image
    }

    private func exifTIFF(in image: URL, primaryDescriptionsOnly: Bool = true) -> Data? {
        BMFFCaptureReader.readFile(image) { reader in
            try HEIFCaptureMetadata.exifTIFF(in: reader, boxes: reader.boxes(in: 0..<reader.length),
                                             primaryDescriptionsOnly: primaryDescriptionsOnly)
        }
    }

    private func editorialPacket(
        in image: URL, stripsPacketTerminator: Bool = true, primaryDescriptionsOnly: Bool = true
    ) -> Data? {
        BMFFCaptureReader.readFile(image) { reader in
            try HEIFCaptureMetadata.editorialPacket(in: reader, boxes: reader.boxes(in: 0..<reader.length),
                                                    stripsPacketTerminator: stripsPacketTerminator,
                                                    primaryDescriptionsOnly: primaryDescriptionsOnly)
        }
    }

    private func fixture(
        _ layout: Layout, exif: Data, xmp: Data? = nil, auxiliaryName: String = "",
        primaryDescriptionIncludesName: Bool = true, referencePadding: Int = 0,
        xmpAttachedToPrimary: Bool = true, xmpLocationReadable: Bool = true, stillBrand: String = "mif1"
    ) -> Data {
        // Use the extended item-ID forms and put the first Exif extent after the second.
        let imageID: UInt64 = 70_000
        let auxiliaryID: UInt64 = 70_001
        let exifID: UInt64 = 70_002
        let auxiliaryExifID: UInt64 = 70_003
        let xmpID: UInt64 = 70_004
        let auxiliaryXMPID: UInt64 = 70_005
        let exifItem = be(6) + Data("Exif\0\0".utf8) + exif
        let remaining = Data(exifItem.dropFirst(2))
        let firstOffset = UInt64(remaining.count + 10)
        let editorialOffset = firstOffset + 2
        let packet = xmp ?? editorial
        let itemData = remaining + Data(repeating: 0xff, count: 10) + Data(exifItem.prefix(2)) + packet

        let brand = layout == .wrongBrand ? "qt  " : stillBrand
        let fileType = box("ftyp", Data(brand.utf8) + be(0) + Data(brand.utf8))
        let handler = box("hdlr", be(0) + be(0) + Data("pict".utf8) + Data(repeating: 0, count: 13))
        let primary = box("pitm", be(0x01000000) + be(imageID))
        let primaryName: String? = primaryDescriptionIncludesName ? "" : nil
        let info = box("iinf", be(0x01000000) + be(6)
            + itemInfo(auxiliaryExifID, type: "Exif", name: auxiliaryName)
            + itemInfo(imageID, type: "hvc1")
            + itemInfo(auxiliaryID, type: "hvc1")
            + itemInfo(exifID, type: "Exif", name: primaryName)
            + itemInfo(xmpID, type: "mime", name: primaryName, additional: "application/rdf+xml\0")
            + itemInfo(auxiliaryXMPID, type: "mime", name: auxiliaryName, additional: "application/rdf+xml\0"))
        let referencePaddingBox = referencePadding > 0 ? box("free", Data(count: referencePadding)) : Data()
        let refs = box("iref", be(0x01000000) + referencePaddingBox
            + reference(auxiliaryExifID, to: layout == .ambiguous ? imageID : auxiliaryID)
            + reference(auxiliaryXMPID, to: layout == .ambiguous ? imageID : auxiliaryID)
            + reference(exifID, to: layout == .unrelated ? auxiliaryID : imageID)
            + reference(xmpID, to: xmpAttachedToPrimary ? imageID : auxiliaryID))

        let first = layout == .outsideItemData ? UInt64(itemData.count) : firstOffset
        let base = layout == .overflow ? UInt64.max : 0
        let exifLocation = location(exifID,
            method: layout == .externalReference ? 0 : 1,
            dataReference: layout == .externalReference ? 1 : 0,
            base: base, extents: [(first, 2), (0, UInt64(remaining.count))])
        let xmpLocation = location(xmpID, method: xmpLocationReadable ? 1 : 0, dataReference: xmpLocationReadable ? 0 : 1,
                                   extents: [(editorialOffset, UInt64(packet.count))])
        let duplicate = layout == .duplicateLocation ? exifLocation : Data()
        let count: UInt64 = layout == .duplicateLocation ? 3 : 2
        let locations = box("iloc", be(0x02000000) + be(0x4480, width: 2) + be(count)
            + exifLocation + xmpLocation + duplicate)
        let externalURL = box("url ", be(0) + Data("file:///tmp/external-exif\0".utf8))
        let dataReferences = box("dinf", box("dref", be(0) + be(1) + externalURL))
        let meta = box("meta", be(0) + handler + primary + info + refs + locations + dataReferences + box("idat", itemData))
        return fileType + meta
    }

    private func itemInfo(_ id: UInt64, type: String, name: String? = "", additional: String = "") -> Data {
        let strings = name.map { $0 + "\0" + additional } ?? ""
        return box("infe", be(0x03000000) + be(id) + be(0, width: 2) + Data((type + strings).utf8))
    }

    private func reference(_ source: UInt64, to target: UInt64) -> Data {
        box("cdsc", be(source) + be(1, width: 2) + be(target))
    }

    private func location(
        _ id: UInt64, method: UInt64 = 1, dataReference: UInt64 = 0, base: UInt64 = 0,
        extents: [(offset: UInt64, length: UInt64)]
    ) -> Data {
        var entry = be(id) + be(method, width: 2) + be(dataReference, width: 2)
        entry.append(be(base, width: 8))
        entry.append(be(UInt64(extents.count), width: 2))
        for extent in extents {
            entry.append(be(extent.offset))
            entry.append(be(extent.length))
        }
        return entry
    }

    private func box(_ type: String, _ payload: Data) -> Data {
        be(UInt64(payload.count + 8)) + Data(type.utf8) + payload
    }

    private func be(_ value: UInt64, width: Int = 4) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}
