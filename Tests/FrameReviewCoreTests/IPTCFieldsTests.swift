import Foundation
import ImageIO
import XCTest
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@MainActor
final class IPTCFieldsTests: XCTestCase {
    func testWholeDecimalRatingFromTheIPTCReferenceDoesNotBlockEditorialEdits() async throws {
        let subject = """
        <xmp:Rating xmlns:xmp="http://ns.adobe.com/xap/1.0/">1.0</xmp:Rating>
        <core:AltTextAccessibility>Original description</core:AltTextAccessibility>
        """
        try await withSidecar(subject) { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertEqual(start.metadata.rating, 1)
            XCTAssertEqual(start.metadata.iptc[.altText], .text("Original description"))
            let saved = try await store.apply(XMPPatch(iptc: [.altText: .set(.text("New description"))]),
                                              to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.rating, 1)
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            try assertText("1.0", at: "//*[local-name()='Rating']", in: document)
        }
    }

    func testTemplateLocationsReadNativeResourceFormsAndRoundTripEmptyRecords() throws {
        let packet = try XMPPacket(Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                     xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
              <rdf:Description rdf:about="">
                <ext:LocationCreated>
                  <rdf:Bag>
                    <rdf:li rdf:parseType="Resource"/>
                    <rdf:li>
                      <rdf:Description ext:City="Boston" ext:WorldRegion="">
                        <ext:LocationId><rdf:Bag><rdf:li/><rdf:li rdf:resource="urn:example:boston"/></rdf:Bag></ext:LocationId>
                      </rdf:Description>
                    </rdf:li>
                  </rdf:Bag>
                </ext:LocationCreated>
                <ext:LocationShown>
                  <rdf:Bag>
                    <rdf:li ext:City="Cambridge"/>
                    <rdf:li rdf:parseType="Resource"><ext:City>Somerville</ext:City></rdf:li>
                  </rdf:Bag>
                </ext:LocationShown>
              </rdf:Description>
            </rdf:RDF>
            """.utf8))
        let created = try XCTUnwrap(packet.templateRecords(.locationCreated))
        let shown = try XCTUnwrap(packet.templateRecords(.locationsShown))
        XCTAssertEqual(created, [IPTCRecord(fields: [.locationCity: .text("Boston"),
                                                     .locationIDs: .list(["urn:example:boston"])])])
        XCTAssertEqual(shown, [IPTCRecord(fields: [.locationCity: .text("Cambridge")]),
                               IPTCRecord(fields: [.locationCity: .text("Somerville")])])
        let exported = try XMPPacket(nil)
        XCTAssertNil(try exported.templateRecords(.locationCreated))
        try exported.setTemplateRecords(.locationCreated, records: [])
        try exported.setTemplateRecords(.locationsShown, records: shown)
        let restored = try XMPPacket(exported.document.xmlData(options: [.nodePreserveAll]))
        XCTAssertEqual(try restored.templateRecords(.locationCreated), [])
        XCTAssertEqual(try restored.templateRecords(.locationsShown), shown)
        let placeholder = try XCTUnwrap(restored.document.nodes(forXPath: "//*[local-name()='LocationCreated']/*/*").first as? XMLElement)
        XCTAssertEqual(placeholder.attribute(forName: "rdf:parseType")?.stringValue, "Resource")
    }

    func testTemplateLocationRejectsUnmodeledPropertiesAndLanguagesBeforeWriting() throws {
        for payload in [
            #"<rdf:li rdf:parseType="Resource"><custom:Routing>Hold</custom:Routing></rdf:li>"#,
            #"<rdf:li><rdf:Description ext:City="Boston" custom:Routing="Hold"/></rdf:li>"#,
            #"<rdf:li rdf:parseType="Resource"><ext:LocationName><rdf:Alt><rdf:li xml:lang="fr">Boston</rdf:li></rdf:Alt></ext:LocationName></rdf:li>"#,
            #"<rdf:li rdf:parseType="Resource">Unmodeled content<ext:City>Boston</ext:City></rdf:li>"#
        ] {
            let packet = try XMPPacket(Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                         xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmlns:custom="urn:example:custom">
                  <rdf:Description rdf:about="">
                    <ext:LocationCreated><rdf:Bag>\(payload)</rdf:Bag></ext:LocationCreated>
                  </rdf:Description>
                </rdf:RDF>
                """.utf8))
            let original = packet.document.xmlData(options: [.nodePreserveAll])
            XCTAssertThrowsError(try packet.templateRecords(.locationCreated))
            XCTAssertThrowsError(try packet.setTemplateRecords(.locationCreated, records: []))
            XCTAssertEqual(packet.document.xmlData(options: [.nodePreserveAll]), original)
        }
    }

    func testSavesScalarsOrderedNamesUnorderedFieldsAndResources() async throws {
        try await withSidecar { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            let values: [IPTCField: IPTCValue] = [
                .source: .text("Agence de Québec & partners"),
                .instructions: .text("Hold for the morning edition.\nCredit both creators."),
                .creatorIdentity: .list(["First creator", "Second creator"]),
                .personsShown: .list(["Àngela Mars", "Morgan Chen"]),
                .dateCreated: .text("2026-11-25T06:45:00-05:00"),
                .maxAvailableWidth: .text("6048"),
                .digitalSourceType: .text("http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture"),
                .routingDestinations: .list(["News", "Sport"]),
                .exclusiveCoverage: .text("Exclusive")
            ]
            let saved = try await store.apply(XMPPatch(iptc: values.mapValues { .set($0) }),
                                              to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.iptc, values)
            let reopened = try await XMPStore().read(sidecar)
            XCTAssertEqual(reopened, saved)

            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            try assertText("Agence de Québec & partners", at: "//*[local-name()='Source']", in: document)
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name()='CreatorIdentity']/*[local-name()='Seq']/*")
                .compactMap(\.stringValue), ["First creator", "Second creator"])
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name()='PersonInImage']/*[local-name()='Bag']/*")
                .compactMap(\.stringValue), ["Àngela Mars", "Morgan Chen"])
            try assertText("6048", at: "//*[local-name()='MaxAvailWidth']", in: document)
            let sourceType = try XCTUnwrap((try document.nodes(forXPath: "//*[local-name()='DigitalSourceType']")).first)
            XCTAssertEqual(sourceType.uri, "http://iptc.org/std/Iptc4xmpExt/2008-02-29/")
            let getty = try XCTUnwrap((try document.nodes(forXPath: "//*[local-name()='ExclusiveCoverage']")).first)
            XCTAssertEqual(getty.uri, "http://xmp.gettyimages.com/gift/1.0/")
        }
    }

    func testReplacingAndClearingDefaultAltTextPreservesTranslations() async throws {
        let subject = """
        <core:AltTextAccessibility>
          <rdf:Alt>
            <rdf:li xml:lang="x-default">Old English</rdf:li>
            <rdf:li xml:lang="fr">Version française</rdf:li>
          </rdf:Alt>
        </core:AltTextAccessibility>
        <photoshop:Headline>Unchanged headline</photoshop:Headline>
        """
        try await withSidecar(subject) { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertEqual(start.metadata.iptc[.altText], .text("Old English"))
            let saved = try await store.apply(XMPPatch(iptc: [.altText: .set(.text("New English"))]),
                                              to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.iptc[.altText], .text("New English"))
            let cleared = try await store.apply(XMPPatch(iptc: [.altText: .clear]),
                                                to: sidecar, expected: saved.version)
            XCTAssertEqual(cleared.metadata.iptc[.altText], .text(""))
            XCTAssertEqual(cleared.metadata.headline, "Unchanged headline")

            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            try assertText("Version française", at: "//*[local-name()='li'][@xml:lang='fr']", in: document)
            let defaults = try document.nodes(forXPath: "//*[local-name()='li'][@xml:lang='x-default']")
            XCTAssertEqual(defaults.count, 1)
            XCTAssertEqual(defaults.first?.stringValue ?? "", "")
        }
    }

    func testEditingContactKeepsKnownAndUnknownPropertiesInTheSameResource() async throws {
        let subject = """
        <core:CreatorContactInfo rdf:parseType="Resource">
          <core:CiAdrCity>Before</core:CiAdrCity>
          <core:CiEmailWork>old@example.test</core:CiEmailWork>
          <core:CiAdrPcode>02115</core:CiAdrPcode>
          <custom:OfficeHours>Weekdays only</custom:OfficeHours>
        </core:CreatorContactInfo>
        """
        try await withSidecar(subject) { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertEqual(start.metadata.iptc[.contactCity], .text("Before"))
            let saved = try await store.apply(XMPPatch(iptc: [
                .contactCity: .set(.text("After")), .contactEmail: .clear,
                .contactWebsite: .set(.text("https://example.test"))
            ]), to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.iptc[.contactCity], .text("After"))
            XCTAssertEqual(saved.metadata.iptc[.contactPostalCode], .text("02115"))
            XCTAssertEqual(saved.metadata.iptc[.contactEmail], .text(""))
            XCTAssertEqual(saved.metadata.iptc[.contactWebsite], .text("https://example.test"))

            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            let prefix = "//*[local-name()='CreatorContactInfo']"
            XCTAssertEqual(try document.nodes(forXPath: prefix).count, 1)
            try assertText("Weekdays only", at: "\(prefix)/*[local-name()='OfficeHours']", in: document)
            try assertText("02115", at: "\(prefix)/*[local-name()='CiAdrPcode']", in: document)
        }
    }

    func testReadsAndEditsBothXMPResourceRecordForms() async throws {
        let subject = """
        <ext:LocationShown>
          <rdf:Bag>
            <rdf:li rdf:parseType="Resource">
              <ext:City>Cambridge</ext:City>
              <ext:CountryCode>US</ext:CountryCode>
              <custom:PlaceKey>cam-001</custom:PlaceKey>
            </rdf:li>
            <rdf:li>
              <rdf:Description ext:City="Paris">
                <ext:CountryCode>FR</ext:CountryCode>
              </rdf:Description>
            </rdf:li>
          </rdf:Bag>
        </ext:LocationShown>
        """
        try await withSidecar(subject) { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            let france = IPTCRecord(fields: [.locationCity: .text("Paris"), .locationCountryCode: .text("FR")])
            let before = IPTCRecord(fields: [.locationCity: .text("Cambridge"), .locationCountryCode: .text("US")])
            XCTAssertEqual(start.metadata.iptc[.locationsShown], .records([before, france]))

            let after = IPTCRecord(fields: [.locationCity: .text("Boston"), .locationCountryCode: .text("US")])
            let updated = IPTCValue.records([after, france])
            let saved = try await store.apply(XMPPatch(iptc: [.locationsShown: .set(updated)]),
                                              to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.iptc[.locationsShown], updated)
            let reopened = try await XMPStore().read(sidecar)
            XCTAssertEqual(reopened, saved)

            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            XCTAssertEqual(try document.nodes(forXPath: "//*[local-name()='LocationShown']/*[local-name()='Bag']/*").count, 2)
            try assertText("cam-001", at: "//*[local-name()='PlaceKey']", in: document)
        }
    }

    func testCanAddPropertiesToAttributeOnlyContactAndLocationRecords() async throws {
        let subject = """
        <core:CreatorContactInfo core:CiAdrCity="Paris" custom:OfficeHours="Weekdays only"/>
        <ext:LocationShown>
          <rdf:Bag>
            <rdf:li ext:City="Cambridge" ext:CountryCode="US" custom:PlaceKey="cam-001"/>
          </rdf:Bag>
        </ext:LocationShown>
        """
        try await withSidecar(subject) { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            XCTAssertEqual(start.metadata.iptc[.contactCity], .text("Paris"))
            let updatedLocation = IPTCRecord(fields: [
                .locationCity: .text("Cambridge"), .locationCountryCode: .text("US"), .locationCountry: .text("United States")
            ])
            let saved = try await store.apply(XMPPatch(iptc: [
                .contactEmail: .set(.text("desk@example.test")), .locationsShown: .set(.records([updatedLocation]))
            ]), to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.iptc[.contactCity], .text("Paris"))
            XCTAssertEqual(saved.metadata.iptc[.contactEmail], .text("desk@example.test"))
            XCTAssertEqual(saved.metadata.iptc[.locationsShown], .records([updatedLocation]))

            let data = try Data(contentsOf: sidecar)
            let independent = try XCTUnwrap(CGImageMetadataCreateFromXMPData(data as CFData))
            let tags = try XCTUnwrap(CGImageMetadataCopyTags(independent) as? [CGImageMetadataTag])
            let names = Set(tags.compactMap { CGImageMetadataTagCopyName($0) as String? })
            XCTAssertTrue(names.isSuperset(of: ["CreatorContactInfo", "LocationShown"]))
            let document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
            try assertText("Weekdays only", at: "//*[local-name()='CreatorContactInfo']/*[local-name()='Description']/@*[local-name()='OfficeHours']", in: document)
            try assertText("cam-001", at: "//*[local-name()='li']/*[local-name()='Description']/@*[local-name()='PlaceKey']", in: document)
        }
    }

    func testEditingFirstOfTwoModeledDuplicatesKeepsOpaqueDataOnItsOwnRow() async throws {
        let subject = """
        <ext:LocationShown><rdf:Bag>
          <rdf:li rdf:parseType="Resource"><ext:City>Cambridge</ext:City><ext:CountryCode>US</ext:CountryCode>
            <custom:PlaceKey>first</custom:PlaceKey></rdf:li>
          <rdf:li rdf:parseType="Resource"><ext:City>Cambridge</ext:City><ext:CountryCode>US</ext:CountryCode>
            <custom:PlaceKey>second</custom:PlaceKey></rdf:li>
        </rdf:Bag></ext:LocationShown>
        """
        try await withSidecar(subject) { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            let updated = IPTCValue.records([
                IPTCRecord(fields: [.locationCity: .text("Boston"), .locationCountryCode: .text("US")]),
                IPTCRecord(fields: [.locationCity: .text("Cambridge"), .locationCountryCode: .text("US")])
            ])
            let saved = try await store.apply(XMPPatch(iptc: [.locationsShown: .set(updated)]),
                                              to: sidecar, expected: start.version)
            XCTAssertEqual(saved.metadata.iptc[.locationsShown], updated)
            let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
            let rows = "//*[local-name()='LocationShown']/*[local-name()='Bag']/*[local-name()='li']"
            try assertText("first", at: "\(rows)[1]/*[local-name()='PlaceKey']", in: document)
            try assertText("second", at: "\(rows)[2]/*[local-name()='PlaceKey']", in: document)
        }
    }

    func testReplacingUnrelatedRecordCannotMoveUnmodeledProperties() async throws {
        let subject = """
        <ext:LocationShown><rdf:Bag>
          <rdf:li rdf:parseType="Resource"><ext:City>Cambridge</ext:City><ext:CountryCode>US</ext:CountryCode>
            <custom:PlaceKey>original owner</custom:PlaceKey></rdf:li>
        </rdf:Bag></ext:LocationShown>
        """
        let replacement = IPTCValue.records([
            IPTCRecord(fields: [.locationCity: .text("Paris"), .locationCountryCode: .text("FR")])
        ])
        try await withSidecar(subject) { sidecar in
            try await assertLocationsWriteRefused(.set(replacement), at: sidecar)
        }
    }

    func testRemovingAnIndistinguishableDuplicateCannotKeepTheWrongQualifier() async throws {
        let subject = """
        <ext:LocationShown><rdf:Bag>
          <rdf:li rdf:parseType="Resource"><ext:City>Cambridge</ext:City>
            <custom:PlaceKey>ambiguous owner</custom:PlaceKey></rdf:li>
          <rdf:li rdf:parseType="Resource"><ext:City>Cambridge</ext:City></rdf:li>
        </rdf:Bag></ext:LocationShown>
        """
        let remaining = IPTCValue.records([IPTCRecord(fields: [.locationCity: .text("Cambridge")])])
        try await withSidecar(subject) { sidecar in
            try await assertLocationsWriteRefused(.set(remaining), at: sidecar)
        }
    }

    func testRemovingRecordOrMemberProtectsOuterAndChildQualifiers() async throws {
        let outerQualifier = """
        <ext:LocationShown><rdf:Bag><rdf:li xml:base="https://example.test/">
          <rdf:Description ext:City="Cambridge" ext:CountryCode="US"/>
        </rdf:li></rdf:Bag></ext:LocationShown>
        """
        try await withSidecar(outerQualifier) { sidecar in
            try await assertLocationsWriteRefused(.clear, at: sidecar)
        }
        let childQualifier = """
        <ext:LocationShown><rdf:Bag><rdf:li rdf:parseType="Resource">
          <ext:City xml:lang="en">Cambridge</ext:City><ext:CountryCode>US</ext:CountryCode>
        </rdf:li></rdf:Bag></ext:LocationShown>
        """
        try await withSidecar(childQualifier) { sidecar in
            let replacement = IPTCValue.records([IPTCRecord(fields: [.locationCountryCode: .text("US")])])
            try await assertLocationsWriteRefused(.set(replacement), at: sidecar)
        }
    }

    private func assertLocationsWriteRefused(_ change: XMPChange<IPTCValue>, at sidecar: URL) async throws {
        let store = XMPStore()
        let before = try await store.read(sidecar)
        let bytes = try Data(contentsOf: sidecar)
        do {
            _ = try await store.apply(XMPPatch(iptc: [.locationsShown: change]), to: sidecar, expected: before.version)
            XCTFail("A record edit with opaque RDF cannot be published without matching its row.")
        } catch XMPStoreError.unsupportedProperty {
            XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
        }
    }

    func testOlderSavedMetadataAndPatchDecodeWithNoExtendedFields() throws {
        let metadataJSON = Data(#"{"rating":4,"caption":"Older caption","keywords":["editorial"]}"#.utf8)
        let patchJSON = Data("""
        {
          "rating":{"unchanged":{}},"label":{"unchanged":{}},
          "caption":{"set":{"_0":"Updated caption"}},"headline":{"unchanged":{}},
          "keywords":{"unchanged":{}},"creator":{"unchanged":{}},
          "credit":{"unchanged":{}},"copyright":{"unchanged":{}}
        }
        """.utf8)
        let decoder = JSONDecoder()
        let metadata = try decoder.decode(XMPMetadata.self, from: metadataJSON)
        let patch = try decoder.decode(XMPPatch.self, from: patchJSON)
        XCTAssertEqual(metadata, XMPMetadata(rating: 4, caption: "Older caption", keywords: ["editorial"]))
        XCTAssertEqual(patch, XMPPatch(caption: .set("Updated caption")))
        XCTAssertTrue(metadata.iptc.isEmpty)
        XCTAssertTrue(patch.iptc.isEmpty)
    }

    func testEveryRegisteredFieldAndStructureChildSurvivesASidecarRoundTrip() async throws {
        try await withSidecar { sidecar in
            let store = XMPStore()
            let start = try await store.read(sidecar)
            var values: [IPTCField: IPTCValue] = [:]
            for field in IPTCField.allCases {
                switch field {
                case .category: values[field] = .text("ART")
                case .countryCode: values[field] = .text("US")
                case .sceneCodes: values[field] = .list(["010100"])
                case .subjectCodes: values[field] = .list(["01000000"])
                case .modelAges: values[field] = .list(["25", "37"])
                default:
                    if field.recordFields.isEmpty {
                        values[field] = field == .photoMechanicTag ? .text("True") : sampleValue(field.kind, title: field.title)
                    } else {
                        let children = Dictionary(uniqueKeysWithValues: field.recordFields.map { child in
                            let value: IPTCValue
                            if child == .locationCountryCode {
                                value = .text("US")
                            } else if child.listContainsResources {
                                value = .list(["https://example.test/id/1", "https://example.test/id/2"])
                            } else {
                                value = sampleValue(child.kind, title: child.title)
                            }
                            return (child, value)
                        })
                        values[field] = .records([IPTCRecord(fields: children)])
                    }
                }
            }

            _ = try await store.apply(XMPPatch(iptc: values.mapValues { .set($0) }),
                                      to: sidecar, expected: start.version)
            let reopened = try await XMPStore().read(sidecar)
            for field in IPTCField.allCases {
                XCTAssertEqual(reopened.metadata.iptc[field], values[field], field.rawValue)
            }

            let clear = XMPPatch(iptc: values.mapValues { _ in .clear })
            let cleared = try await store.apply(clear, to: sidecar, expected: reopened.version)
            let reread = try await XMPStore().read(sidecar)
            XCTAssertEqual(cleared, reread)
            for field in IPTCField.allCases {
                let empty: IPTCValue = switch field.kind {
                case .orderedList, .unorderedList: .list([])
                case .orderedRecords, .unorderedRecords: .records([])
                default: .text("")
                }
                XCTAssertEqual(reread.metadata.iptc[field], empty, field.rawValue)
            }
            let clearedAgain = try await store.apply(clear, to: sidecar, expected: reread.version)
            XCTAssertEqual(clearedAgain.version, reread.version)
        }
    }

    private func sampleValue(_ kind: IPTCFieldKind, title: String) -> IPTCValue {
        switch kind {
        case .dateTime: .text("2026-11-25T06:45:00-05:00")
        case .integer: .text("5")
        case .resource: .text("https://example.test/resource")
        case .orderedList, .unorderedList: .list(["\(title) A", "\(title) B"])
        case .orderedRecords, .unorderedRecords: .records([])
        case .text, .multilineText, .localizedText: .text("Sample \(title)")
        }
    }

    private func assertText(_ expected: String, at xpath: String, in document: XMLDocument,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try document.nodes(forXPath: xpath).first?.stringValue, expected, file: file, line: line)
    }

    private func withSidecar(_ subject: String? = nil, _ test: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameReview-IPTC-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sidecar = folder.appendingPathComponent("Fixture.xmp")
        if let subject {
            try Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
                  xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                  xmlns:custom="https://example.test/xmp/">
                  \(subject)
                </rdf:Description>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8).write(to: sidecar)
        }
        try await test(sidecar)
    }
}
