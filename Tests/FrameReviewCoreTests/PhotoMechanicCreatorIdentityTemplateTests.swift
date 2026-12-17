import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct PhotoMechanicCreatorIdentityTemplateTests {
    enum Operation: String, CaseIterable {
        case set = "Set", clear = "Clear", append = "Append"

        var values: [String] {
            switch self {
            case .set: [Self.a, Self.b]
            case .clear: [""]
            case .append: [Self.b, Self.c]
            }
        }

        var patch: XMPPatch {
            switch self {
            case .set: XMPPatch(iptc: [.creatorIdentity: .set(.list(values))])
            case .clear: XMPPatch(iptc: [.creatorIdentity: .clear])
            case .append: XMPPatch(iptcAppends: [.creatorIdentity: .list(values)])
            }
        }

        static let a = "https://example.test/frame-review/creator-a"
        static let b = "https://example.test/frame-review/creator-b"
        static let c = "https://example.test/frame-review/creator-c"
    }

    @Test(arguments: Operation.allCases)
    func roundTripsNativeCreatorIdentity(_ operation: Operation) throws {
        let template = Self.template(operation)
        let patch = try PhotoMechanicTemplate.decode(template)
        #expect(patch == operation.patch)
        let exported = try PhotoMechanicTemplate.encode(patch)
        let xml = try XMLDocument(data: exported)
        let apply = try xml.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        let merge = try xml.nodes(forXPath: "//*[local-name()='FieldsToMerge']//*[local-name()='li']")
        let values = try xml.nodes(forXPath: "//*[local-name()='CreatorIdentity']/*[local-name()='Seq']/*[local-name()='li']")
        #expect(apply.compactMap(\.stringValue) == ["0x00", "0x802f"])
        #expect(merge.compactMap(\.stringValue) == (operation == .append ? ["0x00", "0x802f"] : ["0x00"]))
        #expect(values.map { $0.stringValue ?? "" } == operation.values)
        #expect(try PhotoMechanicTemplate.decode(exported) == operation.patch)

        if let folder = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"] {
            let fixture = URL(filePath: folder).appendingPathComponent("Creator-Identity-\(operation.rawValue).XMP")
            let captured = try PhotoMechanicTemplate.read(from: fixture)
            #expect(captured == operation.patch)
            #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(captured)) == captured)
        }
    }

    @Test(arguments: Operation.allCases)
    func applyingCreatorIdentityPreservesUnrelatedValues(_ operation: Operation) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Frame.xmp")
        let original = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/"
                 xmlns:dc="http://purl.org/dc/elements/1.1/"
                 xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                 xmlns:local="https://example.test/metadata/">
          <rdf:Description rdf:about="" photoshop:Headline="Keep this headline" local:state="keep">
            <dc:creator><rdf:Seq><rdf:li>Existing byline</rdf:li></rdf:Seq></dc:creator>
            <pm:CreatorIdentity><rdf:Seq><rdf:li>\(Operation.a)</rdf:li><rdf:li>\(Operation.b)</rdf:li><rdf:li>\(Operation.b)</rdf:li></rdf:Seq></pm:CreatorIdentity>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        try original.write(to: source)
        let patch = try PhotoMechanicTemplate.decode(Self.template(operation))
        let expected: [String] = switch operation {
        case .set: operation.values
        case .clear: []
        case .append: [Operation.a, Operation.b, Operation.c]
        }
        let copy = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: source, sourceImage: root.appendingPathComponent("Frame.jpg")
        ))
        #expect(try Data(contentsOf: source) == original)
        let store = XMPStore()
        let before = try await store.read(source)
        let applied = try await store.apply(patch, to: source, expected: before.version)
        #expect(applied.metadata.iptc[.creatorIdentity] == .list(expected))
        #expect(applied.metadata.headline == "Keep this headline")
        #expect(applied.metadata.creator == "Existing byline")
        #expect(try XMPPacket(copy).metadata() == applied.metadata)
        for bytes in [copy, try Data(contentsOf: source)] {
            let document = try XMLDocument(data: bytes)
            let descriptions = try document.nodes(forXPath: "//*[local-name()='Description']")
            let preserved = descriptions.compactMap {
                ($0 as? XMLElement)?.attribute(forLocalName: "state", uri: "https://example.test/metadata/")?.stringValue
            }
            #expect(preserved == ["keep"])
        }
        if operation == .append {
            try original.write(to: source)
            let legacy = try #require(try XMPStore.renderCopySidecar(
                patch, sourceSidecar: source, sourceImage: root.appendingPathComponent("Frame.jpg"),
                metadataReaderVersion: .authoritativeSidecarFields
            ))
            #expect(try XMPPacket(legacy).metadata().iptc[.creatorIdentity] ==
                    .list([Operation.a, Operation.b, Operation.b, Operation.b, Operation.c]))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"] != nil))
    func copyRenderingMatchesTheCapturedNativeAppend() throws {
        let folder = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"])
        let fixtures = URL(filePath: folder)
        let source = fixtures.appendingPathComponent("Creator-Seed.xmp")
        let original = try Data(contentsOf: source)
        let expected = fixtures.appendingPathComponent("Exports/Creator-Native-Applied.xmp")
        let native = try XMPPacket(Data(contentsOf: expected)).metadata()
        let patch = try PhotoMechanicTemplate.read(from: fixtures.appendingPathComponent("Creator-Identity-Append.XMP"))
        let output = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: source, sourceImage: fixtures.appendingPathComponent("Photos/00 Creator Apply.jpg")
        ))
        let result = try XMPPacket(output).metadata()
        #expect(result.iptc[.creatorIdentity] == native.iptc[.creatorIdentity])
        #expect(result.copyright == native.copyright)
        #expect(try Data(contentsOf: source) == original)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"] != nil))
    func copyInheritsTheCapturedCreatorIdentitiesFromAnEmbeddedPacket() throws {
        let folder = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"])
        let fixtures = URL(filePath: folder)
        let image = fixtures.appendingPathComponent("Creator-Embedded-Before.jpg")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let original = try Data(contentsOf: image)
        try #require(!FileManager.default.fileExists(atPath: sidecar.path))
        let patch = try PhotoMechanicTemplate.read(from: fixtures.appendingPathComponent("Creator-Identity-Append.XMP"))
        let copy = try #require(try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image))
        let output = try XMPPacket(copy).metadata()
        #expect(output.iptc[.creatorIdentity] == .list([Operation.a, Operation.b, Operation.c]))
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test func qualifiedEmbeddedJPEGAvoidsLossWithoutBlockingNoOpOrSidecarPrecedence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Qualified.JPG")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        try writeJPEG(Self.qualifiedIdentityPacket, to: image)
        try Self.checkEmbeddedIdentityProtection(image, sidecar: sidecar)

        let older = try #require(try XMPStore.renderCopySidecar(
            Operation.append.patch, sourceSidecar: sidecar, sourceImage: image,
            metadataReaderVersion: .authoritativeSidecarFields
        ))
        #expect(try XMPPacket(older).metadata().iptc[.creatorIdentity] == .list([
            Operation.a, Operation.b, Operation.b, Operation.c
        ]))

        // A physically present empty array wins over the JPEG and only the appended IDs are saved.
        let empty = Self.identityPacket(entries: "")
        try empty.write(to: sidecar)
        let output = try #require(try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(output).metadata().iptc[.creatorIdentity] == .list([Operation.b, Operation.c]))
        #expect(try Data(contentsOf: sidecar) == empty)
    }

    @Test func creatorIdentityAppendInheritsValidatedExtendedXMPAndRefusesAmbiguousJPEGXMP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Authority.JPG")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let extended = Self.identityPacket(entries: "<rdf:li>\(Operation.a)</rdf:li>")
        let guid = Insecure.MD5.hash(data: extended).map { String(format: "%02X", $0) }.joined()
        let standard = Data("""
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                   xmlns:xmpNote="http://ns.adobe.com/xmp/note/">
            <rdf:Description rdf:about="" xmpNote:HasExtendedXMP="\(guid)"/>
          </rdf:RDF>
          """.utf8)
        try writeJPEG(standard, to: image)
        var extensionPayload = Data("http://ns.adobe.com/xmp/extension/\0".utf8) + Data(guid.utf8)
        withUnsafeBytes(of: UInt32(extended.count).bigEndian) { extensionPayload.append(contentsOf: $0) }
        extensionPayload.append(Data(repeating: 0, count: 4)) // Segment offset.
        extensionPayload.append(extended)
        let extensionSegment = try JPEGTestFixture.segment(0xe1, payload: extensionPayload)
        let withExtendedAuthority = try JPEGTestFixture.inserting([extensionSegment], in: Data(contentsOf: image))
        try writeJPEG(Data([0xff]), to: image)
        let withUnreadablePacket = try Data(contentsOf: image)

        let ordinaryID = "https://example.test/frame-review/creator-z"
        try writeJPEG(Self.identityPacket(entries: "<rdf:li>\(ordinaryID)</rdf:li>"), to: image)
        var photoshopPayload = Data("Photoshop 3.0\0".utf8) + Data("8BIM".utf8) + Data([0x04, 0x24, 0, 0])
        withUnsafeBytes(of: UInt32(extended.count).bigEndian) { photoshopPayload.append(contentsOf: $0) }
        photoshopPayload.append(extended)
        if !extended.count.isMultiple(of: 2) { photoshopPayload.append(0) }
        let photoshopSegment = try JPEGTestFixture.segment(0xed, payload: photoshopPayload)
        let withPhotoshopAuthority = try JPEGTestFixture.inserting([photoshopSegment], in: Data(contentsOf: image))

        let fixtures: [(Data, [String]?, Bool)] = [
            (withExtendedAuthority, nil, true), // Older ImageIO may return the extended IDs.
            (withUnreadablePacket, [Operation.b, Operation.c], false),
            (withPhotoshopAuthority, [ordinaryID, Operation.b, Operation.c], false),
        ]
        let store = XMPStore()
        for (original, priorIDs, readsExtendedXMP) in fixtures {
            try original.write(to: image)
            let source = try #require(PhotoFile(url: image, kind: .raster))
            let before = try await store.read(sidecar)
            if readsExtendedXMP {
                let expected = IPTCValue.list([Operation.a, Operation.b, Operation.c])
                let rendered = try #require(try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image))
                #expect(try XMPPacket(rendered).metadata().iptc[.creatorIdentity] == expected)
                let snapshot = try await store.apply(Operation.append.patch, to: sidecar, expected: before.version,
                                                     inheritingKeywordsFrom: source)
                #expect(snapshot.metadata.iptc[.creatorIdentity] == expected)
                try FileManager.default.removeItem(at: sidecar)
            } else {
                #expect(throws: XMPStoreError.unsupportedJPEG) {
                    try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image)
                }
                await #expect(throws: XMPStoreError.unsupportedJPEG) {
                    try await store.apply(Operation.append.patch, to: sidecar, expected: before.version, inheritingKeywordsFrom: source)
                }
            }
            let priorReaders: [ImageMetadataReaderVersion] = [
                .creatorIdentityTemplateAppend, .supplementalCategoryPositions, .qualifiedEditorialInheritance,
            ]
            let originalReplay = try #require(try XMPStore.renderCopySidecar(
                Operation.append.patch, sourceSidecar: sidecar, sourceImage: image, metadataReaderVersion: priorReaders[0]
            ))
            let originalIdentities = try XMPPacket(originalReplay).metadata().iptc[.creatorIdentity]
            if let priorIDs { #expect(originalIdentities == .list(priorIDs)) }
            for prior in priorReaders.dropFirst() {
                let replay = try #require(try XMPStore.renderCopySidecar(
                    Operation.append.patch, sourceSidecar: sidecar, sourceImage: image, metadataReaderVersion: prior
                ))
                #expect(try XMPPacket(replay).metadata().iptc[.creatorIdentity] == originalIdentities)
            }
            #expect(try Data(contentsOf: image) == original)
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        }

        // An explicitly owned Creator Identity doesn't inherit from the JPEG.
        try withExtendedAuthority.write(to: image)
        let owned = Self.identityPacket(entries: "<rdf:li>\(Operation.a)</rdf:li>")
        try owned.write(to: sidecar)
        let output = try #require(try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image))
        #expect(try XMPPacket(output).metadata().iptc[.creatorIdentity] == .list([Operation.a, Operation.b, Operation.c]))
        #expect(try Data(contentsOf: sidecar) == owned)
    }

    @Test func embeddedCreatorIdentityBlankCanStayInPlaceButCannotBeDroppedByAnAppend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Blank.JPG")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let packet = Self.identityPacket(entries: "<rdf:li>\(Operation.b)</rdf:li><rdf:li/>")
        try writeJPEG(packet, to: image)
        let original = try Data(contentsOf: image)
        #expect(throws: XMPStoreError.unsupportedProperty("photomechanic:CreatorIdentity")) {
            try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image)
        }
        let noOp = XMPPatch(iptcAppends: [.creatorIdentity: .list([Operation.b])])
        #expect(try XMPStore.renderCopySidecar(noOp, sourceSidecar: sidecar, sourceImage: image) == nil)
        let replay = try #require(try XMPStore.renderCopySidecar(
            Operation.append.patch, sourceSidecar: sidecar, sourceImage: image, metadataReaderVersion: .qualifiedEditorialInheritance
        ))
        #expect(try XMPPacket(replay).metadata().iptc[.creatorIdentity] == .list([Operation.b, Operation.c]))
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test func qualifiedEmbeddedDNGCannotBeShadowedByAnAppend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Qualified.DNG")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let original = DNGFixture(order: .big).file(packet: Self.qualifiedIdentityPacket)
        try original.write(to: image)
        #expect(throws: XMPStoreError.unsupportedProperty("photomechanic:CreatorIdentity")) {
            try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image)
        }
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"] != nil))
    func qualifiedCameraDNGPreservesNoOpAndRejectsShadowing() throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Qualified.DNG")
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let original = try Data(contentsOf: URL(filePath: path))
        let disposable = try DNGXMPLayout(original).replacingPacket(Self.qualifiedIdentityPacket, in: original)
        try disposable.write(to: image)
        let source = try #require(CGImageSourceCreateWithURL(image as CFURL, nil))
        try #require(CGImageSourceGetCount(source) > 0)
        try Self.checkEmbeddedIdentityProtection(image, sidecar: sidecar)
        #expect(try Data(contentsOf: URL(filePath: path)) == original)
    }

    static func checkEmbeddedIdentityProtection(_ image: URL, sidecar: URL) throws {
        let original = try Data(contentsOf: image)
        #expect(throws: XMPStoreError.unsupportedProperty("photomechanic:CreatorIdentity")) {
            try XMPStore.renderCopySidecar(Operation.append.patch, sourceSidecar: sidecar, sourceImage: image)
        }
        var repeatOnly = XMPPatch(iptcAppends: [.creatorIdentity: .list([Operation.b, Operation.a])])
        #expect(try XMPStore.renderCopySidecar(repeatOnly, sourceSidecar: sidecar, sourceImage: image) == nil)
        repeatOnly.headline = .set("Independent update")
        let output = try #require(try XMPStore.renderCopySidecar(repeatOnly, sourceSidecar: sidecar, sourceImage: image))
        let metadata = try XMPPacket(output).metadata()
        #expect(metadata.headline == "Independent update")
        #expect(metadata.iptc[.creatorIdentity] == nil)
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    static let qualifiedIdentityPacket = identityPacket(entries: """
        <rdf:li local:marker="first">\(Operation.a)</rdf:li><rdf:li>\(Operation.b)</rdf:li>
        """)

    private static func identityPacket(entries: String) -> Data {
        Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/"
                 xmlns:local="https://example.test/metadata/">
          <rdf:Description rdf:about="">
            <pm:CreatorIdentity><rdf:Seq>\(entries)</rdf:Seq></pm:CreatorIdentity>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
    }

    private func writeJPEG(_ packet: Data, to url: URL) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: url)
        try JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(packet)], in: original).write(to: url)
    }

    private static func template(_ operation: Operation) -> Data {
        let entries = operation.values.map { "<rdf:li>\($0)</rdf:li>" }.joined()
        let additionalMerge = operation == .append ? "<rdf:li>0x802f</rdf:li>" : ""
        return Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/"
                 xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
          <rdf:Description rdf:about="" photoshop:Headline="Unchecked headline">
            <pm:CreatorIdentity><rdf:Seq>\(entries)</rdf:Seq></pm:CreatorIdentity>
            <pm:FieldsToApply><rdf:Bag><rdf:li>0x00</rdf:li><rdf:li>0x802f</rdf:li></rdf:Bag></pm:FieldsToApply>
            <pm:FieldsToMerge><rdf:Bag><rdf:li>0x00</rdf:li>\(additionalMerge)</rdf:Bag></pm:FieldsToMerge>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
    }
}
