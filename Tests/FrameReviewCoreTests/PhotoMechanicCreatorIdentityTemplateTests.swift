import Foundation
import Testing
@testable import FrameReviewCore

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

    @Test func copyRenderingMatchesTheCapturedNativeAppend() throws {
        guard let folder = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"] else { return }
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

    @Test func copyInheritsTheCapturedCreatorIdentitiesFromAnEmbeddedPacket() throws {
        guard let folder = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_CREATOR_IDENTITY_TEMPLATES"] else { return }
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
