import Foundation
import Testing
@testable import FrameReviewCore

struct PhotoMechanicLicensorTemplateTests {
    enum Mode: CaseIterable {
        case replace, append, clear

        var nativeFilename: String {
            switch self {
            case .replace: "LicensorAuditReplace.XMP"
            case .append: "LicensorAuditAppend.XMP"
            case .clear: "LicensorAuditClearReplace.XMP"
            }
        }
    }

    @Test(arguments: Mode.allCases)
    func roundTripsNativeLicensorModes(_ mode: Mode) throws {
        let expected = switch mode {
        case .replace: XMPPatch(iptc: [.licensors: .set(.records(Self.incomingLicensors))])
        case .append: XMPPatch(iptcAppends: [.licensors: .records(Self.incomingLicensors)])
        case .clear: XMPPatch(iptc: [.licensors: .clear])
        }
        let imported = try PhotoMechanicTemplate.decode(Self.nativePacket(mode))
        #expect(imported == expected)
        let exported = try PhotoMechanicTemplate.encode(imported)
        let document = try XMLDocument(data: exported)
        let applied = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        let merged = try document.nodes(forXPath: "//*[local-name()='FieldsToMerge']//*[local-name()='li']")
        #expect(applied.compactMap(\.stringValue) == ["0x00", "0x801b"])
        #expect(merged.compactMap(\.stringValue) == (mode == .append ? ["0x00", "0x801b"] : ["0x00"]))
        let rows = try document.nodes(forXPath: "//*[local-name()='Licensor']/*[local-name()='Seq']/*[local-name()='li']")
        #expect(rows.count == (mode == .clear ? 1 : 2))
        #expect(try PhotoMechanicTemplate.decode(exported) == expected)

        if let fixtures = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NATIVE_LICENSOR_TEMPLATES"] {
            let fixture = URL(fileURLWithPath: fixtures).appendingPathComponent(mode.nativeFilename)
            var expectedNative = expected
            expectedNative.keywords = .append(["Added flat", "Place|Example|City"])
            expectedNative.iptcAppends[.hierarchicalKeywords] = .list(["Place|Example|City"])
            let native = try PhotoMechanicTemplate.read(from: fixture)
            #expect(native == expectedNative)
            #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(native)) == expectedNative)
        }
    }

    @Test func appendPreservesOrderedRecordsAndOpaqueSourceFields() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Original.xmp")
        let copied = root.appendingPathComponent("Copy.xmp")
        let original = Self.sidecar("""
            <rdf:li plus:LicensorID="SOURCE" plus:LicensorName="Source desk" local:tracking="preserve"/>
            """)
        try original.write(to: source)
        let patch = try PhotoMechanicTemplate.decode(Self.nativePacket(.append))
        let output = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: source, sourceImage: root.appendingPathComponent("Original.jpg")
        ))
        try output.write(to: copied)
        let store = XMPStore()
        let initialRecord = IPTCRecord(fields: [.licensorID: .text("SOURCE"), .licensorName: .text("Source desk")])
        let expected = IPTCValue.records([initialRecord] + Self.incomingLicensors)
        let readback = try await store.read(copied)
        #expect(readback.metadata.iptc[.licensors] == expected)
        #expect(readback.metadata.iptc[.rightsUsageTerms] == .text("Keep these rights"))
        #expect(try Data(contentsOf: source) == original)

        let document = try XMLDocument(data: output)
        let opaque = try document.nodes(forXPath: "//*[local-name()='Licensor']//*[local-name()='li']/@*[local-name()='tracking']")
        #expect(opaque.compactMap(\.stringValue) == ["preserve"])
        let starting = try await store.read(source)
        let applied = try await store.apply(patch, to: source, expected: starting.version)
        #expect(applied.metadata.iptc[.licensors] == expected)
        let rowLimitOriginal = try Data(contentsOf: source)
        await #expect(throws: XMPStoreError.self) {
            _ = try await store.apply(patch, to: source, expected: applied.version)
        }
        #expect(try Data(contentsOf: source) == rowLimitOriginal)
    }

    @Test func replaceAndClearLicensorsLeaveOtherRightsUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let sidecar = root.appendingPathComponent("Original.xmp")
        try Self.sidecar(#"<rdf:li plus:LicensorID="SOURCE"/>"#).write(to: sidecar)
        let store = XMPStore()
        var snapshot = try await store.read(sidecar)
        let replace = try PhotoMechanicTemplate.decode(Self.nativePacket(.replace))
        snapshot = try await store.apply(replace, to: sidecar, expected: snapshot.version)
        #expect(snapshot.metadata.iptc[.licensors] == .records(Self.incomingLicensors))
        let clear = try PhotoMechanicTemplate.decode(Self.nativePacket(.clear))
        snapshot = try await store.apply(clear, to: sidecar, expected: snapshot.version)
        #expect(snapshot.metadata.iptc[.licensors] == .records([]))
        #expect(snapshot.metadata.iptc[.rightsUsageTerms] == .text("Keep these rights"))
        #expect(try await store.read(sidecar) == snapshot)
    }

    private static let incomingLicensors = [
        IPTCRecord(fields: [
            .licensorID: .text("LIC-R01"), .licensorName: .text("Example Licensing Desk"),
            .licensorWebsite: .text("https://example.org/license")
        ]),
        IPTCRecord(fields: [
            .licensorID: .text("LIC-R02"), .licensorName: .text("Example Archive"),
            .licensorAlternatePhone: .text("+1 617 555 0100")
        ])
    ]

    private static func nativePacket(_ mode: Mode) -> Data {
        let rows = mode == .clear ? #"<rdf:li rdf:parseType="Resource"/>"# : """
          <rdf:li plus:LicensorID="LIC-R01" plus:LicensorName="Example Licensing Desk"
            plus:LicensorURL="https://example.org/license"/>
          <rdf:li plus:LicensorID="LIC-R02" plus:LicensorName="Example Archive"
            plus:LicensorTelephone2="+1 617 555 0100"/>
        """
        let appended = mode == .append ? "<rdf:li>0x801b</rdf:li>" : ""
        return packet("""
            <plus:Licensor><rdf:Seq>\(rows)</rdf:Seq></plus:Licensor>
            <pm:FieldsToApply><rdf:Bag><rdf:li>0x00</rdf:li><rdf:li>0x801b</rdf:li></rdf:Bag></pm:FieldsToApply>
            <pm:FieldsToMerge><rdf:Bag><rdf:li>0x00</rdf:li>\(appended)</rdf:Bag></pm:FieldsToMerge>
            """)
    }

    private static func sidecar(_ licensorRows: String) -> Data {
        packet("""
            <plus:Licensor><rdf:Seq>\(licensorRows)</rdf:Seq></plus:Licensor>
            <xmpRights:UsageTerms><rdf:Alt><rdf:li xml:lang="x-default">Keep these rights</rdf:li></rdf:Alt></xmpRights:UsageTerms>
            """)
    }

    private static func packet(_ body: String) -> Data {
        Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
          xmlns:plus="http://ns.useplus.org/ldf/xmp/1.0/" xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/"
          xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/" xmlns:local="urn:example:local">
          <rdf:Description rdf:about="">\(body)</rdf:Description>
        </rdf:RDF>
        """.utf8)
    }
}
