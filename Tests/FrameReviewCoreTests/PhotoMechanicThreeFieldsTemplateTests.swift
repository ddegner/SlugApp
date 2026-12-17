import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct PhotoMechanicThreeFieldsTemplateTests {
    @Test func nativeApplyAndMergeMasksRoundTrip() throws {
        for mode in Mode.allCases {
            let decoded = try PhotoMechanicTemplate.decode(Self.nativePacket(mode))
            #expect(decoded == mode.patch)
            let output = try PhotoMechanicTemplate.encode(decoded)
            #expect(try PhotoMechanicTemplate.decode(output) == mode.patch)

            let document = try XMLDocument(data: output)
            let apply = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
            let merge = try document.nodes(forXPath: "//*[local-name()='FieldsToMerge']//*[local-name()='li']")
            #expect(apply.compactMap(\.stringValue) == mode.apply)
            #expect(merge.compactMap(\.stringValue) == mode.merge)
            let rows = try document.nodes(forXPath: "//*[local-name()='ArtworkOrObject']/*[local-name()='Bag']/*[local-name()='li']")
            #expect(rows.count == 1)
            let dates = try document.nodes(forXPath: "//*[local-name()='ArtworkOrObject']//*[local-name()='Description']/@*[local-name()='AODateCreated']")
            #expect(dates.compactMap(\.stringValue) == (mode == .clear ? [] : [mode.artworkDate]))
            let creatorItem = try document.nodes(forXPath: "//*[local-name()='AOCreatorId']/*[local-name()='Seq']/*[local-name()='li']")
            #expect(creatorItem.compactMap(\.stringValue) == (mode == .clear ? [] : ["Default"]))
            let mining = try document.nodes(forXPath: "//*[local-name()='Description']/@*[local-name()='DataMining']")
            #expect(mining.compactMap(\.stringValue) == (mode == .append ? [] : [mode.miningURI]))
            if mode == .clear {
                let emptyResource = try document.nodes(forXPath: "//*[local-name()='ArtworkOrObject']//*[local-name()='li']/@*[local-name()='parseType']")
                #expect(emptyResource.compactMap(\.stringValue) == ["Resource"])
            }

            if let directory = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_THREE_FIELD_TEMPLATES"] {
                let source = URL(fileURLWithPath: directory).appending(path: mode.filename)
                let native = try PhotoMechanicTemplate.read(from: source)
                #expect(native == mode.patch)
                #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(native)) == mode.patch)
            }
        }
    }

    @Test func checkedUnspecifiedRemainsDistinctFromRemovingDataMining() throws {
        let unchecked = try PhotoMechanicTemplate.decode(Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description xmlns:plus="http://ns.useplus.org/ldf/xmp/1.0/"
                xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/" plus:DataMining="\(Mode.clear.miningURI)">
                <pm:FieldsToApply><rdf:Bag><rdf:li>0x00</rdf:li></rdf:Bag></pm:FieldsToApply>
              </rdf:Description>
            </rdf:RDF>
            """.utf8))
        #expect(unchecked == XMPPatch())
        #expect(Mode.clear.patch.iptc[.dataMining] == .set(.text(Mode.clear.miningURI)))
        #expect(throws: PhotoMechanicTemplateError.unsupported(["Data Mining removal"])) {
            try PhotoMechanicTemplate.encode(XMPPatch(iptc: [.dataMining: .clear]))
        }
        #expect(throws: PhotoMechanicTemplateError.invalidValue(IPTCField.dataMining.title)) {
            try PhotoMechanicTemplate.decode(Data(String(decoding: Self.nativePacket(.clear), as: UTF8.self)
                .replacingOccurrences(of: Mode.clear.miningURI, with: "").utf8))
        }
    }

    @Test func appliedTemplatesPreserveExistingFieldsAndReachJPEG() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = root.appending(path: "Frame.jpg")
        let sidecar = root.appending(path: "Frame.xmp")
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let frame = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, frame, nil)
        try #require(CGImageDestinationFinalize(destination))
        let originalJPEG = try Data(contentsOf: jpeg)
        let original = try #require(PhotoFile(url: jpeg, kind: .raster))

        let store = XMPStore()
        var metadata = try await store.read(sidecar)
        let seed = XMPPatch(caption: .set("Keep this caption"), iptc: [
            .subjectCodes: .set(.list(["01000000"])),
            .dataMining: .set(.text(Self.miningBase + "DMI-PROHIBITED"))
        ])
        metadata = try await store.apply(seed, to: sidecar, expected: metadata.version)

        let set = try PhotoMechanicTemplate.decode(Self.nativePacket(.set))
        metadata = try await store.apply(set, to: sidecar, expected: metadata.version)
        let applied = try #require(metadata.metadata.iptc[.artworkOrObjects])
        #expect(applied == .records([Mode.set.artwork]))
        #expect(metadata.metadata.iptc[.subjectCodes] == .list(["15000000", "04000000"]))
        #expect(metadata.metadata.iptc[.dataMining] == .text(Mode.set.miningURI))

        let append = try PhotoMechanicTemplate.decode(Self.nativePacket(.append))
        metadata = try await store.apply(append, to: sidecar, expected: metadata.version)
        #expect(metadata.metadata.iptc[.artworkOrObjects] == .records([Mode.set.artwork, Mode.append.artwork]))
        #expect(metadata.metadata.iptc[.subjectCodes] == .list(["15000000", "04000000"]))
        #expect(metadata.metadata.iptc[.dataMining] == .text(Mode.set.miningURI))
        #expect(try Data(contentsOf: jpeg) == originalJPEG)

        let copied = try await store.embedSavedMetadata(from: sidecar, in: original)
        let embedded = try await store.readJPEG(copied)
        #expect(embedded.metadata.iptc[.subjectCodes] == .list(["15000000", "04000000"]))
        #expect(embedded.metadata.iptc[.artworkOrObjects] == .records([Mode.set.artwork, Mode.append.artwork]))
        #expect(embedded.metadata.iptc[.dataMining] == .text(Mode.set.miningURI))
        #expect(embedded.metadata.caption == "Keep this caption")

        let inheritedJPEG = root.appending(path: "Inherited.jpg")
        let inheritedSidecar = root.appending(path: "Inherited.xmp")
        try FileManager.default.copyItem(at: jpeg, to: inheritedJPEG)
        let rendered = try #require(try XMPStore.renderCopySidecar(
            append, sourceSidecar: inheritedSidecar, sourceImage: inheritedJPEG
        ))
        let copiedFields = try XMPPacket(rendered).metadata().iptc
        #expect(copiedFields[.artworkOrObjects] == .records([Mode.set.artwork, Mode.append.artwork, Mode.append.artwork]))
        #expect(copiedFields[.subjectCodes] == nil)
        #expect(copiedFields[.dataMining] == nil)
        #expect(!FileManager.default.fileExists(atPath: inheritedSidecar.path))

        let qualifiedJPEG = root.appending(path: "Qualified.jpg")
        let qualifiedSidecar = root.appending(path: "Qualified.xmp")
        let qualifiedPacket = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmlns:local="https://example.test/">
                <ext:ArtworkOrObject><rdf:Bag><rdf:li rdf:parseType="Resource">
                  <ext:AOSource>Archive</ext:AOSource><local:Tracking>Keep</local:Tracking>
                </rdf:li></rdf:Bag></ext:ArtworkOrObject>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        try JPEGTestFixture.inserting([JPEGTestFixture.xmpSegment(qualifiedPacket)], in: originalJPEG).write(to: qualifiedJPEG)
        #expect(throws: XMPStoreError.unsupportedProperty("Iptc4xmpExt:ArtworkOrObject")) {
            try XMPStore.renderCopySidecar(append, sourceSidecar: qualifiedSidecar, sourceImage: qualifiedJPEG)
        }
        #expect(!FileManager.default.fileExists(atPath: qualifiedSidecar.path))

        let clear = try PhotoMechanicTemplate.decode(Self.nativePacket(.clear))
        metadata = try await store.apply(clear, to: sidecar, expected: metadata.version)
        #expect(metadata.metadata.iptc[.subjectCodes] == .list([]))
        #expect(metadata.metadata.iptc[.artworkOrObjects] == .records([]))
        #expect(metadata.metadata.iptc[.dataMining] == .text(Mode.clear.miningURI))
        let clearedJPEG = try await store.embedSavedMetadata(from: sidecar, in: copied)
        let checked = try await store.readJPEG(clearedJPEG)
        #expect(checked.metadata.iptc[.subjectCodes] == .list([]))
        #expect(checked.metadata.iptc[.artworkOrObjects] == .records([]))
        #expect(checked.metadata.iptc[.dataMining] == .text(Mode.clear.miningURI))
        #expect(checked.metadata.caption == "Keep this caption")
    }

    private static let miningBase = "http://ns.useplus.org/ldf/vocab/"

    private enum Mode: CaseIterable {
        case set, clear, append

        var filename: String {
            switch self {
            case .set: "Probe-Three-Fields-Set-Final.XMP"
            case .clear: "Probe-Three-Fields-Clear.XMP"
            case .append: "Probe-Three-Fields-Append.XMP"
            }
        }

        var apply: [String] { self == .append ? ["0x00", "0x8024"] : ["0x00", "0x8002", "0x8024", "0x8033"] }
        var merge: [String] { self == .append ? ["0x00", "0x8024"] : ["0x00"] }
        var artworkDate: String { self == .append ? "2001-02-03" : "Default" }
        var miningURI: String { miningBase + (self == .clear ? "DMI-UNSPECIFIED" : "DMI-PROHIBITED-AIMLTRAINING") }

        var artwork: IPTCRecord {
            IPTCRecord(fields: [
                .artworkTitle: .text("Marble study specimen"), .artworkDateCreated: .text(artworkDate),
                .artworkCopyrightNotice: .text("Default"), .artworkCurrentCopyrightOwnerName: .text("Default"),
                .artworkCurrentCopyrightOwnerID: .text("Default"), .artworkCurrentLicensorName: .text("Default"),
                .artworkCurrentLicensorID: .text("Default"), .artworkCircaDateCreated: .text("Default"),
                .artworkSource: .text("Default"), .artworkInventoryNumber: .text("Default"),
                .artworkInventoryURL: .text("Default"), .artworkCreators: .list(["Default"]),
                .artworkCreatorIDs: .list(["Default"]), .artworkStylePeriods: .list(["Default"]),
                .artworkContentDescription: .text("Default"), .artworkContributionDescription: .text("Default"),
                .artworkPhysicalDescription: .text("Default")
            ])
        }

        var patch: XMPPatch {
            switch self {
            case .set:
                XMPPatch(iptc: [.subjectCodes: .set(.list(["15000000", "04000000"])),
                                .artworkOrObjects: .set(.records([artwork])), .dataMining: .set(.text(miningURI))])
            case .clear:
                XMPPatch(iptc: [.subjectCodes: .clear, .artworkOrObjects: .clear, .dataMining: .set(.text(miningURI))])
            case .append:
                XMPPatch(iptcAppends: [.artworkOrObjects: .records([artwork])])
            }
        }
    }

    private static func nativePacket(_ mode: Mode) -> Data {
        func items(_ values: [String]) -> String { values.map { "<rdf:li>\($0)</rdf:li>" }.joined() }
        let artwork = mode == .clear ? #"<rdf:li rdf:parseType="Resource"/>"# : """
            <rdf:li><rdf:Description ext:AOCopyrightNotice="Default" ext:AOCurrentCopyrightOwnerName="Default"
                ext:AOCurrentCopyrightOwnerId="Default" ext:AOCurrentLicensorName="Default"
                ext:AOCurrentLicensorId="Default" ext:AODateCreated="\(mode.artworkDate)" ext:AOCircaDateCreated="Default"
                ext:AOSource="Default" ext:AOSourceInvNo="Default" ext:AOSourceInvURL="Default">
              <ext:AOCreator><rdf:Seq><rdf:li>Default</rdf:li></rdf:Seq></ext:AOCreator>
              <ext:AOCreatorId><rdf:Seq><rdf:li>Default</rdf:li></rdf:Seq></ext:AOCreatorId>
              <ext:AOStylePeriod><rdf:Bag><rdf:li>Default</rdf:li></rdf:Bag></ext:AOStylePeriod>
              <ext:AOContentDescription><rdf:Alt><rdf:li xml:lang="x-default">Default</rdf:li></rdf:Alt></ext:AOContentDescription>
              <ext:AOContributionDescription><rdf:Alt><rdf:li xml:lang="x-default">Default</rdf:li></rdf:Alt></ext:AOContributionDescription>
              <ext:AOPhysicalDescription><rdf:Alt><rdf:li xml:lang="x-default">Default</rdf:li></rdf:Alt></ext:AOPhysicalDescription>
              <ext:AOTitle><rdf:Alt><rdf:li xml:lang="x-default">Marble study specimen</rdf:li></rdf:Alt></ext:AOTitle>
            </rdf:Description></rdf:li>
            """
        let subjects = mode == .clear ? "<rdf:li/>" : items(["15000000", "04000000"])
        // Append leaves both carried fields inactive even if the template has draft values for them.
        return Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description xmlns:core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
                xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmlns:plus="http://ns.useplus.org/ldf/xmp/1.0/"
                xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/" plus:DataMining="\(mode.miningURI)">
                <core:SubjectCode><rdf:Bag>\(subjects)</rdf:Bag></core:SubjectCode>
                <ext:ArtworkOrObject><rdf:Bag>\(artwork)</rdf:Bag></ext:ArtworkOrObject>
                <pm:FieldsToApply><rdf:Bag>\(items(mode.apply))</rdf:Bag></pm:FieldsToApply>
                <pm:FieldsToMerge><rdf:Bag>\(items(mode.merge))</rdf:Bag></pm:FieldsToMerge>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
    }
}
