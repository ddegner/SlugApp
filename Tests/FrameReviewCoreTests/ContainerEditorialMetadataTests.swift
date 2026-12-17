import Foundation
import ImageIO
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct ContainerEditorialMetadataTests {
    @Test func metadataOnlyCR3RecoversAuthoredEditorialFields() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("MetadataOnly.CR3")
        try canonRAW(xmp: Self.editorial).write(to: image)
        assertNoImageIOMetadata(image)

        let metadata = try await XMPStore().readEmbedded(image)
        #expect(metadata.caption == "Camera caption")
        #expect(metadata.headline == "Camera headline")
        #expect(metadata.creator == "XMP creator")
        #expect(metadata.keywords == ["Cambridge", "MA"])
        #expect(metadata.label == "")
        #expect(metadata.rating == 4)
        #expect(metadata.iptc[.dateCreated] == .text("2010-08-19T12:04:02-06:00"))
        #expect(metadata.iptc[.personsShown] == .list(["First subject"]))
        #expect(metadata.iptc[.locationsShown] == .records([
            IPTCRecord(fields: [.locationCity: .text("Cambridge"), .locationCountryCode: .text("US")])
        ]))
    }

    @Test func canonArtistAndCopyrightUseCMT1WhenPrimaryXMPLeavesThemAbsent() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("CameraTags.CR3")
        let fields = cameraDirectory(artist: "Canon artist", copyright: "Canon copyright")
        try canonRAW(cameraFields: fields).write(to: image)
        assertNoImageIOMetadata(image)

        let store = XMPStore()
        let cameraOnly = try await store.readEmbedded(image)
        #expect(cameraOnly.creator == "Canon artist")
        #expect(cameraOnly.copyright == "Canon copyright")

        try canonRAW(xmp: Self.editorial, cameraFields: fields).write(to: image)
        let withXMP = try await store.readEmbedded(image)
        #expect(withXMP.creator == "XMP creator")
        #expect(withXMP.copyright == "Canon copyright")

        let emptyAttribution = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:creator><rdf:Seq/></dc:creator>
                <dc:rights><rdf:Alt><rdf:li xml:lang="x-default"/></rdf:Alt></dc:rights>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        try canonRAW(xmp: emptyAttribution, cameraFields: fields).write(to: image)
        let clearedAttribution = try await store.readEmbedded(image)
        #expect(clearedAttribution.creator == nil)
        #expect(clearedAttribution.copyright == "")
    }

    @Test func freshCR3TransfersInheritPhysicalXMPWhileEarlierReadersReplayTheirOutput() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Camera.CR3")
        let sidecar = root.appendingPathComponent("Camera.xmp")
        let output = root.appendingPathComponent("Transfer.xmp")
        try canonRAW(xmp: Self.editorial).write(to: image)
        assertNoImageIOMetadata(image)

        let store = XMPStore()
        let variable = XMPPatch(headline: .set("Location: {city}"), templateVariableStyle: .photoMechanic)
        let previous = try XMPStore.renderCopySidecar(variable, sourceSidecar: sidecar, sourceImage: image,
                                                      metadataReaderVersion: .physicalEditorialDates)
        let previousBytes = try #require(previous)
        try previousBytes.write(to: output)
        let earlier = try await store.read(output)
        #expect(earlier.metadata.headline == "Location: ")

        let append = XMPPatch(caption: .set(" / desk"), captionPlacement: .append,
                              headline: .set("Location: {city}"), keywords: .append(["Desk"]),
                              iptcAppends: [.personsShown: .list(["Second subject"])],
                              templateVariableStyle: .photoMechanic)
        let fresh = try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image)
        let freshBytes = try #require(fresh)
        try freshBytes.write(to: output)
        let current = try await store.read(output)
        #expect(current.metadata.caption == "Camera caption / desk")
        #expect(current.metadata.headline == "Location: Cambridge")
        #expect(current.metadata.keywords == ["Cambridge", "MA", "Desk"])
        #expect(current.metadata.iptc[.personsShown] == .list(["First subject", "Second subject"]))
        #expect(try XMPStore.renderCopySidecar(variable, sourceSidecar: sidecar, sourceImage: image,
                                              metadataReaderVersion: .physicalEditorialDates) == previousBytes)
    }

    @Test func freshCR3TransfersKeepTheSidecarCaptionLanguageWhilePriorReadersReplayTheirCaption() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Camera.CR3")
        let sidecar = root.appendingPathComponent("Camera.xmp")
        try canonRAW(xmp: Self.editorial).write(to: image)
        let source = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:description><rdf:Alt><rdf:li xml:lang="fr">Légende</rdf:li></rdf:Alt></dc:description>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        try source.write(to: sidecar)

        let patch = XMPPatch(caption: .set("Desk caption"), captionPlacement: .append, keywords: .append(["Desk"]))
        let previousReader = try #require(ImageMetadataReaderVersion(rawValue: 9))
        let previous = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: sidecar, sourceImage: image, metadataReaderVersion: previousReader
        ))
        #expect(try XMPPacket(previous).metadata().caption == "Camera captionDesk caption")

        let fresh = try #require(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image))
        let packet = try XMPPacket(fresh)
        let metadata = try packet.metadata()
        #expect(metadata.caption == "Desk caption")
        #expect(metadata.keywords == ["Cambridge", "MA", "Desk"])
        let french = try packet.document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[@xml:lang='fr']")
        #expect(french.compactMap(\.stringValue) == ["Légende"])
        #expect(try Data(contentsOf: sidecar) == source)
    }

    @Test func malformedSidecarDateCannotReviveTheEmbeddedEditorialDateInFreshCR3Transfers() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Camera.CR3")
        let sidecar = root.appendingPathComponent("Camera.xmp")
        try canonRAW(xmp: Self.editorial).write(to: image)
        let source = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
            <photoshop:DateCreated><rdf:Bag><rdf:li>Malformed date</rdf:li></rdf:Bag></photoshop:DateCreated>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        try source.write(to: sidecar)

        let patch = XMPPatch(headline: .set("Editorial year {iptcyear4}"), templateVariableStyle: .photoMechanic)
        let previousReader = try #require(ImageMetadataReaderVersion(rawValue: 9))
        let previous = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: sidecar, sourceImage: image, variableCaptureDayFallback: "2001-01-02",
            metadataReaderVersion: previousReader
        ))
        let previousHeadline = try XMPPacket(previous).metadata().headline
        #expect(previousHeadline == "Editorial year 2010")

        let fresh = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: sidecar, sourceImage: image, variableCaptureDayFallback: "2001-01-02"
        ))
        let freshHeadline = try XMPPacket(fresh).metadata().headline
        #expect(freshHeadline == "Editorial year 2001")
        #expect(throws: XMPStoreError.unsupportedProperty("photoshop:DateCreated")) {
            try XMPStore.renderCopySidecar(XMPPatch(dateCreatedSource: .fixedDay("2040-01-02")),
                                          sourceSidecar: sidecar, sourceImage: image)
        }
        #expect(try Data(contentsOf: sidecar) == source)
    }

    @Test func qualifiedEmbeddedCR3CannotBeShadowedByAnAppend() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Qualified.CR3")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        try canonRAW(xmp: PhotoMechanicCreatorIdentityTemplateTests.qualifiedIdentityPacket).write(to: image)
        try PhotoMechanicCreatorIdentityTemplateTests.checkEmbeddedIdentityProtection(image, sidecar: sidecar)
    }

    @Test func cr3LicensorAppendUsesTheStoredRecordAndRejectsUnknownMembers() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Licensor.CR3")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let incoming = IPTCRecord(fields: [.licensorID: .text("NEW")])
        let append = XMPPatch(iptcAppends: [.licensors: .records([incoming])])
        let clean = """
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:plus="http://ns.useplus.org/ldf/xmp/1.0/" xmlns:local="urn:test:metadata">
            <plus:Licensor><rdf:Seq><rdf:li plus:LicensorID="OLD"/></rdf:Seq></plus:Licensor>
          </rdf:Description>
        </rdf:RDF>
        """
        try canonRAW(xmp: Data(clean.utf8)).write(to: image)
        let safe = try #require(try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image))
        let old = IPTCRecord(fields: [.licensorID: .text("OLD")])
        #expect(try XMPPacket(safe).metadata().iptc[.licensors] == .records([old, incoming]))

        let qualified = clean.replacingOccurrences(of: #"plus:LicensorID="OLD""#, with: #"plus:LicensorID="OLD" local:key="preserve""#)
        let original = canonRAW(xmp: Data(qualified.utf8))
        try original.write(to: image)
        #expect(throws: XMPStoreError.unsupportedProperty("plus:Licensor")) {
            try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image)
        }
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test func positionalCategoriesDistinguishMissingFromCompetingOrUnreadableCanonPackets() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Fixture.CR3")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let slotEdit = XMPPatch(supplementalCategoryEdits: [.second: .set("Desk")])
        let allowed = canonRAW() + box("uuid", Data(repeating: 0x22, count: 16) + Data("Unrelated".utf8))
        try allowed.write(to: image)
        let copy = try #require(try XMPStore.renderCopySidecar(slotEdit, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(copy).metadata().iptc[.supplementalCategories] == .list([" ", "Desk"]))

        let competing = canonRAW(xmp: Self.editorial) + box("uuid", BMFFCaptureMetadata.adobeXMPID + Self.editorial)
        let malformed = canonRAW(xmp: Data([0xff]))
        let empty = canonRAW() + box("uuid", BMFFCaptureMetadata.adobeXMPID)
        let store = XMPStore()
        for (name, bytes) in [("Competing", competing), ("Malformed", malformed), ("Empty", empty)] {
            let image = folder.appendingPathComponent("\(name).CR3")
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            try bytes.write(to: image)
            #expect(throws: XMPStoreError.invalidPacket) {
                try XMPStore.renderCopySidecar(slotEdit, sourceSidecar: sidecar, sourceImage: image)
            }
            let append = XMPPatch(iptcAppends: [.creatorIdentity: .list(["New identity"])])
            #expect(throws: XMPStoreError.invalidPacket) {
                try XMPStore.renderCopySidecar(append, sourceSidecar: sidecar, sourceImage: image)
            }
            let prior = try await store.read(sidecar)
            let file = try #require(PhotoFile(url: image, kind: .raw))
            await #expect(throws: XMPStoreError.invalidPacket) {
                try await store.apply(slotEdit, to: sidecar, expected: prior.version, inheritingKeywordsFrom: file)
            }
            #expect(try Data(contentsOf: image) == bytes)
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            let unrelated = XMPPatch(caption: .set("Desk caption"), captionPlacement: .append)
            let unchangedRoute = try #require(try XMPStore.renderCopySidecar(unrelated, sourceSidecar: sidecar, sourceImage: image))
            #expect(try XMPPacket(unchangedRoute).metadata().caption == "Desk caption")
        }

        try malformed.write(to: image)
        let authored = XMPPatch(iptc: [.supplementalCategories: .set(.list(["Assignment", "Sports", "News", "Tail"]))])
        let prior = try await store.read(sidecar)
        _ = try await store.apply(authored, to: sidecar, expected: prior.version)
        let inherited = try #require(try XMPStore.renderCopySidecar(slotEdit, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(inherited).metadata().iptc[.supplementalCategories] == .list(["Assignment", "Desk", "News", "Tail"]))
    }

    private func assertNoImageIOMetadata(_ image: URL) {
        let source = CGImageSourceCreateWithURL(image as CFURL, nil)
        let index = source.map(CGImageSourceGetPrimaryImageIndex) ?? 0
        #expect(source.flatMap { CGImageSourceCopyMetadataAtIndex($0, index, nil) } == nil)
        #expect(source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, index, nil) } == nil)
    }

    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func canonRAW(xmp: Data? = nil, cameraFields: Data? = nil) -> Data {
        var image = box("ftyp", Data("crx \0\0\0\u{01}crx isom".utf8))
        if let cameraFields {
            let canonID = Data([0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0,
                                0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48])
            image += box("moov", box("uuid", canonID + box("CMT1", cameraFields)))
        }
        if let xmp {
            let adobeID = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                                 0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])
            image += box("uuid", adobeID + xmp)
        }
        return image
    }

    private func box(_ type: String, _ payload: Data) -> Data {
        Data(TIFFByteOrder.big.bytes(UInt32(payload.count + 8)) + Array(type.utf8)) + payload
    }

    private func cameraDirectory(artist: String, copyright: String) -> Data {
        let order = TIFFByteOrder.little
        var header = Data([0x49, 0x49])
        header.append(contentsOf: order.bytes(UInt16(42)) + order.bytes(UInt32(8)) + order.bytes(UInt16(2)))
        var values = Data()
        let offset = 8 + 2 + 2 * 12 + 4
        for (tag, value) in [(UInt16(315), artist), (UInt16(33432), copyright)] {
            let text = Data(value.utf8) + Data([0])
            header.append(contentsOf: order.bytes(tag) + order.bytes(UInt16(2)) + order.bytes(UInt32(text.count))
                + order.bytes(UInt32(offset + values.count)))
            values.append(text)
            if !values.count.isMultiple(of: 2) { values.append(0) }
        }
        return header + Data(order.bytes(UInt32(0))) + values
    }

    private static let editorial = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" photoshop:Headline="Camera headline"
            photoshop:City="Cambridge" photoshop:DateCreated="2010-08-19T12:04:02-06:00"
            xmp:Label="" xmp:Rating="4">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Camera caption</rdf:li></rdf:Alt></dc:description>
            <dc:creator><rdf:Seq><rdf:li>XMP creator</rdf:li></rdf:Seq></dc:creator>
            <dc:subject><rdf:Bag><rdf:li>Cambridge</rdf:li><rdf:li>MA</rdf:li></rdf:Bag></dc:subject>
            <ext:PersonInImage><rdf:Bag><rdf:li>First subject</rdf:li></rdf:Bag></ext:PersonInImage>
            <ext:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
              <ext:City>Cambridge</ext:City><ext:CountryCode>US</ext:CountryCode>
            </rdf:li></rdf:Bag></ext:LocationShown>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
}
