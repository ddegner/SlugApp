import Foundation
import XCTest
@testable import FrameReviewCore
@testable import FrameReviewMetadata

final class PhotoMechanicTemplateTests: XCTestCase {
    func testNativeTemplateKeepsEmptiesSeparateFromEmptyAppend() throws {
        let packet = makePacket(
            included: ["0x00", "0x219", "0x26e", "0x278", "0x8031"], merged: ["0x00", "0x219"], style: "2",
            attributes: #"photoshop:Credit="" p:ApplyDateType="2""#,
            body: """
            <d:subject><r:Bag><r:li/></r:Bag></d:subject>
            <d:description><r:Alt><r:li xml:lang="x-default"/></r:Alt></d:description>
            <lr:hierarchicalSubject><r:Bag><r:li/></r:Bag></lr:hierarchicalSubject>
            <c:AltTextAccessibility><r:Alt><r:li xml:lang="x-default"/></r:Alt></c:AltTextAccessibility>
            """
        )
        let patch = try PhotoMechanicTemplate.decode(packet)
        XCTAssertEqual(patch, XMPPatch(credit: .clear, iptc: [.altText: .clear]))
    }

    func testSnapshotKeepsCheckedBlanksAndReportsReverseGeocoding() throws {
        let packet = makePacket(
            included: ["0x25a", "0x25f", "0x264", "0x265", "0x219", "0x269", "0x802c"],
            attributes: #"photoshop:Country="Canada""#,
            body: """
            <p:ApplyReverseGeocoding><r:Bag>
              <r:li>0x0</r:li><r:li>0x1</r:li><r:li>0x2</r:li><r:li>0x3</r:li>
            </r:Bag></p:ApplyReverseGeocoding>
            """
        )
        let record = String(decoding: packet, as: UTF8.self)
        let snapshot = Data("<IPTCSettings><XMPRecord><![CDATA[\(record)]]></XMPRecord></IPTCSettings>".utf8)
        let result = try PhotoMechanicTemplate.decodeSnapshot(snapshot)
        XCTAssertTrue(result.reverseGeocodesGPS)
        XCTAssertEqual(result.patch, XMPPatch(headline: .clear, keywords: .clear, iptc: [
            .city: .clear, .stateOrProvince: .clear, .countryCode: .clear, .country: .set(.text("Canada")),
            .hierarchicalKeywords: .clear, .callForImage: .clear,
        ]))
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(packet)) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Reverse Geocoding"]))
        }
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(
            XMPPatch(iptc: [.callForImage: .clear])
        )), XMPPatch(iptc: [.callForImage: .clear]))
    }

    func testEnabledLiteralsIgnoreStaleUncheckedValuesAndPreservePunctuation() throws {
        let xml = makePacket(
            included: ["0x00", "0x219", "0x26E", "0x278"], merged: ["0x219", "0x27a"], style: "2",
            attributes: #"photoshop:Credit="" photoshop:Headline="Unchecked" photoshop:CaptionWriter="{unexpanded}""#,
            body: """
            <d:description><r:Alt><r:li xml:lang="x-default"> Appended.</r:li></r:Alt></d:description>
            <d:subject><r:Bag><r:li>Cambridge, MA</r:li><r:li>parade</r:li></r:Bag></d:subject>
            """
        )
        let result = try PhotoMechanicTemplate.decode(xml)
        XCTAssertEqual(result, XMPPatch(caption: .set(" Appended."), captionPlacement: .append,
                                       keywords: .append(["Cambridge, MA", "parade"]), credit: .clear))
    }

    func testContactAndRightsFlagsApplyEachNativeFieldIndependently() throws {
        let body = """
        <c:CreatorContactInfo c:CiAdrCity="Montréal" c:CiAdrRegion="Québec" c:CiAdrPcode="01234"/>
        <rights:UsageTerms><r:Alt><r:li xml:lang="x-default">Editorial only.</r:li></r:Alt></rights:UsageTerms>
        """
        let source = #"rights:WebStatement="example.test/rights" rights:Marked="True" photoshop:City="Photo city" photoshop:State="Photo state""#
        let bindings: [(String, IPTCField, String)] = [
            ("0x8004", .rightsUsageTerms, "Editorial only."),
            ("0x8006", .contactCity, "Montréal"),
            ("0x8007", .contactStateOrProvince, "Québec"),
            ("0x8008", .contactPostalCode, "01234"),
            ("0x800d", .copyrightURL, "example.test/rights"),
        ]
        for (flag, field, value) in bindings {
            let native = makePacket(included: [flag], attributes: source, body: body)
            XCTAssertEqual(try PhotoMechanicTemplate.decode(native), XMPPatch(iptc: [field: .set(.text(value))]))
            XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(
                included: [flag], merged: [flag], attributes: source, body: body
            ))) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Append \(field.title)"]))
            }
            XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: [flag]))) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue(field.title))
            }
        }
        XCTAssertEqual(try PhotoMechanicTemplate.decode(
            makePacket(included: ["0x00"], attributes: source, body: body)
        ), XMPPatch())
    }

    func testContactAndRightsExportKeepsNativeLiteralsAndExplicitClears() throws {
        let patch = XMPPatch(iptc: [
            .rightsUsageTerms: .set(.text("Editorial only.")),
            .contactCity: .set(.text("Montréal")),
            .contactStateOrProvince: .clear,
            .contactPostalCode: .set(.text("01234")),
            .copyrightURL: .set(.text("example.test/rights")),
        ])
        let encoded = try PhotoMechanicTemplate.encode(patch)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(encoded), patch)
        let xml = try XMLDocument(data: encoded)
        XCTAssertEqual(try xml.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']").compactMap(\.stringValue),
                       ["0x00", "0x8004", "0x8006", "0x8007", "0x8008", "0x800d"])
        let rightsURL = try XCTUnwrap(xml.nodes(forXPath: "//*[local-name()='WebStatement']").first as? XMLElement)
        XCTAssertEqual(rightsURL.stringValue, "example.test/rights")
        XCTAssertTrue(rightsURL.attributes?.isEmpty ?? true)
        let terms = try XCTUnwrap(xml.nodes(forXPath: "//*[local-name()='UsageTerms']//*[local-name()='li']").first as? XMLElement)
        XCTAssertEqual(terms.attribute(forName: "xml:lang")?.stringValue, "x-default")
        XCTAssertTrue(try xml.nodes(forXPath: "//*[local-name()='Marked'] | //@*[local-name()='Marked']").isEmpty)

        let clears = XMPPatch(iptc: [.rightsUsageTerms: .clear, .copyrightURL: .clear, .contactPostalCode: .clear])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(clears)), clears)
    }

    func testCopyrightURLAcceptsAStandardRDFResourceAndRejectsAmbiguousShapes() throws {
        let url = "https://example.test/rights"
        let resource = #"<rights:WebStatement r:resource="https://example.test/rights"/>"#
        let native = makePacket(included: ["0x800d"], body: resource)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(native), XMPPatch(iptc: [.copyrightURL: .set(.text(url))]))

        let invalid = [
            #"<rights:WebStatement r:resource="https://example.test/rights">Mixed</rights:WebStatement>"#,
            #"<rights:WebStatement r:resource="https://example.test/rights" xml:lang="en"/>"#,
            #"<rights:WebStatement r:resource="https://example.test/rights"><r:Description/></rights:WebStatement>"#,
            #"<rights:WebStatement xmlns:o="urn:other" o:resource="https://example.test/rights"/>"#,
            resource + resource,
        ]
        for body in invalid {
            XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x800d"], body: body))) {
                XCTAssertEqual($0 as? XMPStoreError, .unsupportedProperty("xmpRights:WebStatement"))
            }
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(
            included: ["0x800d"], attributes: #"rights:WebStatement="example.test/before""#, body: resource
        ))) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedProperty("xmpRights:WebStatement"))
        }
    }

    func testExportRoundTripsEverySupportedActionWithoutInventingValues() throws {
        let patch = XMPPatch(caption: .set("Prefix | "), captionPlacement: .prefix, headline: .clear,
                             keywords: .replace(["street, detail", "housing"]), creator: .set("Alex Example"),
                             credit: .clear, copyright: .set("© Alex Example"),
                             iptc: [.objectTitle: .set(.text("Light & rain")), .altText: .clear, .hierarchicalKeywords: .clear,
                                    .city: .set(.text("Montréal")), .captionWriter: .set(.text("Editor, Alex"))])
        let xml = try PhotoMechanicTemplate.encode(patch)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(xml), patch)
        let document = try XMLDocument(data: xml)
        let ids = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        XCTAssertEqual(ids.first?.stringValue, "0x00")
        XCTAssertTrue(ids.contains { $0.stringValue == "0x8031" })
        let caption = try document.nodes(forXPath: "//*[local-name()='description']//*[local-name()='li']").first
        XCTAssertEqual(caption?.stringValue, "Prefix | ")
        XCTAssertEqual((caption as? XMLElement)?.attribute(forName: "xml:lang")?.stringValue, "x-default")
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(XMPPatch())), XMPPatch())
    }

    func testRejectsUnsupportedActiveOperationsAndMissingProperties() throws {
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x8123"]))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["0x8123"]))
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x26e"], merged: ["0x26e"]))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Append Credit"]))
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x26e"]))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Credit"))
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x219"], body: """
            <d:subject><r:Bag><r:li>parade</r:li></r:Bag></d:subject>
            <lr:hierarchicalSubject><r:Seq><r:li>News|Local</r:li></r:Seq></lr:hierarchicalSubject>
            """))) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedProperty("lr:hierarchicalSubject"))
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(label: .clear, iptc: [.dateCreated: .clear]))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["XMP Label", "Date Created"]))
        }
    }

    func testRefusesOrdinaryXMPAlternativeLanguagesAndDynamicSourceText() throws {
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: nil))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .missingApplyMask)
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x278"], body: """
            <d:description><r:Alt><r:li xml:lang="x-default">English</r:li>
            <r:li xml:lang="fr">French</r:li></r:Alt></d:description>
            """)))
        for text in ["{filename}", #"\jersey\"#] {
            XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(headline: .set(text)))) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Headline variables or code replacements"]))
            }
        }
        let unsafe = Data("<!DOCTYPE x [<!ENTITY payload SYSTEM 'file:///etc/passwd'>]><x/>".utf8)
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(unsafe)) {
            XCTAssertEqual($0 as? XMPStoreError, .invalidPacket)
        }
    }

    func testActivePhotoMechanicVariablesRoundTripLiterallyInTheTemplate() throws {
        let xml = makePacket(
            included: ["0x278", "0x269", "0x274", "0x25a"], style: "2",
            attributes: #"photoshop:Headline="{evnt} {year4}{mn0}{day0}" photoshop:City="Montréal" photoshop:Credit="{unfamiliar}""#,
            body: """
            <d:description><r:Alt><r:li xml:lang="x-default"> {city}, {cnty} ({loc}).</r:li></r:Alt></d:description>
            <d:rights><r:Alt><r:li xml:lang="x-default">©{yr4} Desk</r:li></r:Alt></d:rights>
            """
        )
        let imported = try PhotoMechanicTemplate.decode(xml)
        XCTAssertEqual(imported, XMPPatch(
            caption: .set(" {city}, {cnty} ({loc})."), captionPlacement: .append,
            headline: .set("{evnt} {year4}{mn0}{day0}"), copyright: .set("©{yr4} Desk"),
            iptc: [.city: .set(.text("Montréal"))], templateVariableStyle: .photoMechanic
        ))
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(imported)), imported)
        let dormant = makePacket(included: ["0x00"], attributes: #"photoshop:Headline="{city}""#)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(dormant), XMPPatch())
        let literal = XMPPatch(headline: .set("Literal"), templateVariableStyle: .photoMechanic)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(literal)),
                       XMPPatch(headline: .set("Literal")))
    }

    func testVariableExportRequiresOptInAndKeepsUnsupportedActiveSyntaxRejected() throws {
        for value in ["{city}", #"\{city}\ "#] {
            XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(headline: .set(value)))) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Headline variables or code replacements"]))
            }
        }

        let unsupported = ["{city} {unknown}", "{{city}}", #"{city} \player\"#]
        for value in unsupported {
            let xml = makePacket(included: ["0x269"], attributes: #"photoshop:Headline="\#(value)""#)
            XCTAssertThrowsError(try PhotoMechanicTemplate.decode(xml)) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Headline variables or code replacements"]))
            }
        }
        let location = makePacket(included: ["0x25a"], attributes: #"photoshop:City="{city}""#)
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(location)) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["City variables or code replacements"]))
        }
    }

    func testVariableExpansionReadsAliasesAndLeavesReplacementTextLiteral() throws {
        let value = "{city}: {event}/{evnt} {country}/{cnty} {location}/{loc} {yr4}{month0}{day0}/{mn0}"
        let references = try PhotoMechanicTemplateVariables.references(in: value, field: "Caption")
        XCTAssertEqual(references, [.city, .event, .country, .sublocation, .captureYear, .captureMonth, .captureDay])
        XCTAssertEqual(try PhotoMechanicTemplateVariables.expand(value, values: [
            .city: "Québec {evnt}", .event: "Derby", .country: "Canada", .captureYear: "2030",
            .captureMonth: "07", .captureDay: "02",
        ], field: "Caption"), "Québec {evnt}: Derby/Derby Canada/Canada / 20300702/07")
    }

    func testRealPublicSportsTemplateCanBeReimportedAfterExport() throws {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SPORTS_TEMPLATE"] else {
            throw XCTSkip("Set FRAME_REVIEW_TEST_SPORTS_TEMPLATE to the published sports-ingest XMP fixture.")
        }
        let patch = try PhotoMechanicTemplate.read(from: URL(filePath: path))
        XCTAssertEqual(patch.templateVariableStyle, .photoMechanic)
        XCTAssertEqual(patch.dateCreatedSource, .captureTime)
        XCTAssertEqual(patch.iptc[.city], .set(.text("Brussels")))
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(patch)), patch)
    }

    func testReadsChosenRegularFileAndRejectsSymlinksAndNonFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let regular = directory.appending(path: "Regular.XMP")
        let link = directory.appending(path: "Link.xmp")
        let folder = directory.appending(path: "Folder.xmp")
        try makePacket(included: ["0x00"]).write(to: regular)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertEqual(try PhotoMechanicTemplate.read(from: regular), XMPPatch())
        for invalid in [link, folder] {
            XCTAssertThrowsError(try PhotoMechanicTemplate.read(from: invalid)) {
                XCTAssertEqual($0 as? XMPStoreError, .invalidLocation)
            }
        }
    }

    func testReadsNativeReviewMarksAndRoundTripsExplicitZeroes() throws {
        let packet = makePacket(
            included: ["0x00", "0x27a"], merged: ["0x00"],
            attributes: #"""
            photoshop:CaptionWriter="Synthetic Writer" p:ApplyDateType="2"
            p:ColorClassApply="True" p:ColorClassEval="3"
            p:RatingApply="True" p:RatingEval="4" p:TagApply="True" p:TagEval="1"
            """#
        )
        let native = try PhotoMechanicTemplate.decode(packet)
        XCTAssertEqual(native, XMPPatch(rating: .set(4), iptc: [.photoMechanicColorClass: .set(.text("3")),
                                                               .photoMechanicTag: .set(.text("True")),
                                                               .captionWriter: .set(.text("Synthetic Writer"))]))
        let zeroes = XMPPatch(rating: .set(0), iptc: [.photoMechanicColorClass: .set(.text("0")),
                                                    .photoMechanicTag: .set(.text("False"))])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(zeroes)), zeroes)
        let inactive = makePacket(included: ["0x00"], attributes: #"p:RatingApply="False" p:RatingEval="5""#)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(inactive), XMPPatch())
        let invalid = makePacket(included: ["0x00"], attributes: #"p:TagApply="True" p:TagEval="2""#)
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(invalid)) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Tag"))
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(rating: .clear))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Rating removal"]))
        }
    }

    func testRoundTripsLocationsContactPeopleAndWriterOperations() throws {
        let location = IPTCRecord(fields: [.locationCity: .text("Cambridge, MA"),
                                           .locationIDs: .list(["https://example.test/locations/1"])])
        let patch = XMPPatch(iptc: [.locationCreated: .clear, .locationsShown: .set(.records([location])),
                                    .contactCountry: .set(.text("United States")),
                                    .featuredOrganizationNames: .set(.list(["Example, Inc."])),
                                    .featuredOrganizationCodes: .clear,
                                    .event: .set(.text("Open day")), .extendedDescription: .clear],
                             iptcAppends: [.captionWriter: .text("Jones, Erin"),
                                           .personsShown: .list(["Chen, Taylor", "Sam Drew"])])
        let bytes = try PhotoMechanicTemplate.encode(patch)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(bytes), patch)
        let xmp = try XMLDocument(data: bytes)
        let merged = try xmp.nodes(forXPath: "//*[local-name()='FieldsToMerge']//*[local-name()='li']")
        XCTAssertEqual(merged.compactMap(\.stringValue), ["0x00", "0x27a", "0x800e"])
        let paths = try xmp.nodes(forXPath: "//*[local-name()='CreatorContactInfo']//*[local-name()='CiAdrCtry']")
        XCTAssertEqual(paths.first?.stringValue, "United States")
    }

    func testCreatorContactAddressAndWebsiteUseIndependentNativeApplyFlags() throws {
        let contact = """
        <core:CreatorContactInfo xmlns:core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
          core:CiAdrExtadr="Suite 2&#xA;100 Example Road" core:CiAdrCtry="Unchecked country"
          core:CiUrlWork="https://example.test/photo-desk"/>
        """
        let address = XMPPatch(iptc: [.contactAddress: .set(.text("Suite 2\n100 Example Road"))])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x8005"], body: contact)), address)
        let website = XMPPatch(iptc: [.contactWebsite: .set(.text("https://example.test/photo-desk"))])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x800c"], body: contact)), website)

        let patch = XMPPatch(iptc: [.contactAddress: .clear, .contactWebsite: .set(.text("https://example.test/"))])
        let exported = try PhotoMechanicTemplate.encode(patch)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(exported), patch)
        let document = try XMLDocument(data: exported)
        let flags = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        XCTAssertEqual(flags.compactMap(\.stringValue), ["0x00", "0x8005", "0x800c"])
    }

    func testCaptureTimeDateModeRoundTripsAndIgnoresCarriedDate() throws {
        let checked = #"p:ApplyDateType="2" photoshop:DateCreated="2031-05-14" photoshop:Headline="Example""#
        let dynamic = XMPPatch(headline: .set("Example"), dateCreatedSource: .captureTime)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237", "0x269"], attributes: checked)), dynamic)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x269"], attributes: checked)),
                       XMPPatch(headline: .set("Example")))
        let exported = try PhotoMechanicTemplate.encode(dynamic)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(exported), dynamic)
        let document = try XMLDocument(data: exported)
        let dateMode = try document.nodes(forXPath: "//*[local-name()='ApplyDateType']")
        let flags = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        XCTAssertEqual(dateMode.compactMap(\.stringValue), ["2"])
        XCTAssertEqual(flags.compactMap(\.stringValue), ["0x00", "0x237", "0x269"])
        XCTAssertTrue(try document.nodes(forXPath: "//*[local-name()='DateCreated']").isEmpty)
    }

    func testCaptureTimeDateModeRejectsConflictingDateActions() throws {
        let checked = #"p:ApplyDateType="2" photoshop:DateCreated="2031-05-14""#
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237"], merged: ["0x237"], attributes: checked))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Append Date Created"]))
        }
        let otherMode = #"p:ApplyDateType="3" photoshop:DateCreated="2030-04-05""#
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237"], attributes: otherMode))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Date Created"]))
        }
        let conflicting = XMPPatch(iptc: [.dateCreated: .clear], dateCreatedSource: .captureTime)
        XCTAssertThrowsError(try PhotoMechanicTemplate.encode(conflicting)) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Date Created"]))
        }
    }

    func testTodayDateModeRoundTripsWithoutFreezingTheCarriedNativeDate() throws {
        let attributes = #"""
        xmlns:xmp="http://ns.adobe.com/xap/1.0/"
        p:ApplyDateType="1" photoshop:DateCreated="2009-07-08" xmp:CreateDate="2009-07-08"
        """#
        let expected = XMPPatch(dateCreatedSource: .today)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x00", "0x237"], attributes: attributes)), expected)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x00"], attributes: attributes)), XMPPatch())

        let beforeExport = expected.resolvingToday().dateCreatedSource
        let exported = try PhotoMechanicTemplate.encode(expected)
        let afterExport = expected.resolvingToday().dateCreatedSource
        XCTAssertEqual(try PhotoMechanicTemplate.decode(exported), expected)
        let document = try XMLDocument(data: exported)
        let mode = try document.nodes(forXPath: "//*[local-name()='ApplyDateType']")
        let flags = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        let date = try document.nodes(forXPath: "//*[local-name()='DateCreated']").compactMap(\.stringValue)
        let alias = try document.nodes(forXPath: "//*[local-name()='CreateDate']").compactMap(\.stringValue)
        XCTAssertEqual(mode.compactMap(\.stringValue), ["1"])
        XCTAssertEqual(flags.compactMap(\.stringValue), ["0x00", "0x237"])
        let carriedDay = try XCTUnwrap(date.first)
        XCTAssertTrue(XMPDateCreatedSource.isValidFixedDay(carriedDay))
        XCTAssertTrue([beforeExport, afterExport].contains(.fixedDay(carriedDay)))
        XCTAssertEqual(date, [carriedDay])
        XCTAssertEqual(alias, date)
    }

    func testTodayDateModeRejectsMergeAndConflictingActions() throws {
        let mode = #"p:ApplyDateType="1""#
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237"], merged: ["0x237"], attributes: mode))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Append Date Created"]))
        }
        let conflicting = XMPPatch(iptc: [.dateCreated: .clear], dateCreatedSource: .today)
        XCTAssertThrowsError(try PhotoMechanicTemplate.encode(conflicting)) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Date Created"]))
        }
    }

    func testFixedDateModeUsesTheActivePhotoshopDayAndExportsTheNativeMask() throws {
        let attributes = #"""
        xmlns:xmp="http://ns.adobe.com/xap/1.0/"
        p:ApplyDateType="0" photoshop:DateCreated="2000-02-29" xmp:CreateDate="2001-03-01"
        """#
        let expected = XMPPatch(dateCreatedSource: .fixedDay("2000-02-29"))
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237"], attributes: attributes)), expected)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(included: ["0x00"], attributes: attributes)), XMPPatch())

        let exported = try PhotoMechanicTemplate.encode(expected)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(exported), expected)
        let document = try XMLDocument(data: exported)
        let dateMode = try document.nodes(forXPath: "//*[local-name()='ApplyDateType']")
        let date = try document.nodes(forXPath: "//*[local-name()='DateCreated']")
        let alias = try document.nodes(forXPath: "//*[local-name()='CreateDate']")
        let applied = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        let merged = try document.nodes(forXPath: "//*[local-name()='FieldsToMerge']//*[local-name()='li']")
        XCTAssertEqual(dateMode.compactMap(\.stringValue), ["0"])
        XCTAssertEqual(date.compactMap(\.stringValue), ["2000-02-29"])
        XCTAssertEqual(alias.compactMap(\.stringValue), ["2000-02-29"])
        XCTAssertEqual(applied.compactMap(\.stringValue), ["0x00", "0x237"])
        XCTAssertEqual(merged.compactMap(\.stringValue), ["0x00"])
    }

    func testFixedDateModeRejectsInvalidDaysMergeAndConflictingActions() throws {
        let mode = #"p:ApplyDateType="0""#
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237"], attributes: mode))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Date Created"))
        }
        for day in ["", "0000-01-01", "1900-02-29", "2009-7-08", "2009-07", "2009-07-08T03:04:05"] {
            let invalid = makePacket(included: ["0x237"], attributes: mode + " photoshop:DateCreated=\"\(day)\"")
            XCTAssertThrowsError(try PhotoMechanicTemplate.decode(invalid)) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Date Created"), day)
            }
            XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(dateCreatedSource: .fixedDay(day)))) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Date Created"), day)
            }
        }

        let checked = #"p:ApplyDateType="0" photoshop:DateCreated="2009-07-08""#
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x237"], merged: ["0x237"], attributes: checked))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Append Date Created"]))
        }
        let duplicate = makePacket(included: ["0x237"], attributes: checked,
                                   body: "<photoshop:DateCreated>2010-07-08</photoshop:DateCreated>")
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(duplicate)) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedProperty("photoshop:DateCreated"))
        }
        let conflicting = XMPPatch(iptc: [.dateCreated: .clear], dateCreatedSource: .fixedDay("2009-07-08"))
        XCTAssertThrowsError(try PhotoMechanicTemplate.encode(conflicting)) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Date Created"]))
        }
    }

    func testExportCanonicalizesBlankTypedItemsWithoutDiscardingInvalidText() throws {
        let names = ["News, International", "  Café  "]
        let ids = ["urn:example:room"]
        let location = IPTCRecord(fields: [.locationIDs: .list(ids)])
        let edited = IPTCRecord(fields: [.locationCity: .text(" \t"), .locationIDs: .list(ids + [""])])
        let patch = XMPPatch(iptc: [
            .featuredOrganizationNames: .set(.list(names + ["", " \n"])),
            .locationsShown: .set(.records([IPTCRecord(), edited])),
            .locationCreated: .set(.records([IPTCRecord(fields: [.locationIDs: .list([" "])])]))
        ], iptcAppends: [.personsShown: .list([" ", ""])])
        let expected = XMPPatch(iptc: [
            .featuredOrganizationNames: .set(.list(names)), .locationsShown: .set(.records([location])),
            .locationCreated: .clear
        ])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(patch)), expected)
        XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(iptc: [
            .featuredOrganizationNames: .set(.list(["\u{B}"]))
        ]))) {
            XCTAssertEqual($0 as? XMPStoreError, .invalidText)
        }
    }

    func testStructuredImportFiltersBlankMembersOnlyAfterRejectingOpaqueRDF() throws {
        func location(with qualifier: String) -> String {
            """
            <ext:LocationShown xmlns:ext="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" xmlns:vendor="urn:example:vendor">
              <r:Bag>
                <r:li r:parseType="Resource"><ext:City \(qualifier)> </ext:City></r:li>
                <r:li r:parseType="Resource"><ext:LocationId><r:Bag>
                  <r:li r:resource="urn:example:room"/><r:li> </r:li>
                </r:Bag></ext:LocationId></r:li>
              </r:Bag>
            </ext:LocationShown>
            """
        }
        let patch = try PhotoMechanicTemplate.decode(makePacket(included: ["0x8010"], body: location(with: "")))
        XCTAssertEqual(patch.iptc[.locationsShown], .set(.records([
            IPTCRecord(fields: [.locationIDs: .list(["urn:example:room"])])
        ])))
        let opaque = makePacket(included: ["0x8010"], body: location(with: #"vendor:id="important""#))
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(opaque)) {
            XCTAssertEqual($0 as? XMPStoreError, .unsupportedProperty("Iptc4xmpExt:City"))
        }
    }

    func testNativeReplaceClearsHierarchyWhenBlankOrOmitted() throws {
        let flat = "<d:subject><r:Bag><r:li>Flat override</r:li></r:Bag></d:subject>"
        let blank = "<lr:hierarchicalSubject><r:Bag><r:li/></r:Bag></lr:hierarchicalSubject>"
        let expected = XMPPatch(keywords: .replace(["Flat override"]), iptc: [.hierarchicalKeywords: .clear])
        for hierarchy in [blank, ""] {
            let template = makePacket(included: ["0x219"], body: flat + hierarchy)
            XCTAssertEqual(try PhotoMechanicTemplate.decode(template), expected)
        }
        XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(expected)), expected)
        for patch in [XMPPatch(keywords: .replace(["Flat override"])),
                      XMPPatch(keywords: .clear),
                      XMPPatch(keywords: .append(["Flat override"]), iptc: [.hierarchicalKeywords: .clear]),
                      XMPPatch(iptc: [.hierarchicalKeywords: .set(.list(["Place|Example"]))])] {
            XCTAssertThrowsError(try PhotoMechanicTemplate.encode(patch)) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .coupledKeywordReplacement)
            }
        }
    }

    func testAppendPreservesSeparateFlatAndHierarchicalLists() throws {
        let hierarchy = ["Place|Example|City"]
        let both = XMPPatch(keywords: .append(["Added flat"]), iptcAppends: [.hierarchicalKeywords: .list(hierarchy)])
        let hierarchicalOnly = XMPPatch(iptcAppends: [.hierarchicalKeywords: .list(hierarchy)])
        for patch in [both, hierarchicalOnly] {
            XCTAssertEqual(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(patch)), patch)
        }
        let inactive = makePacket(included: ["0x00"], body: """
            <lr:hierarchicalSubject><r:Bag><r:li>Don't apply</r:li></r:Bag></lr:hierarchicalSubject>
            """)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(inactive), XMPPatch())
    }

    func testSupplementalCategoryBagIsInactiveWithoutAPositionalApplyFlag() throws {
        let packet = makePacket(
            included: ["0x20f"], merged: ["0x1214"], attributes: #"photoshop:Category="SCI""#,
            body: """
            <photoshop:SupplementalCategories><r:Bag>
              <r:li>Unchecked</r:li><r:li/>
            </r:Bag></photoshop:SupplementalCategories>
            """
        )
        XCTAssertEqual(try PhotoMechanicTemplate.decode(packet), XMPPatch(iptc: [.category: .set(.text("SCI"))]))
    }

    func testNativeSupplementalCategorySlotsUseTheirPositionsAndIgnoreUncheckedText() throws {
        let first = makePacket(included: ["0x1214"], body: """
            <photoshop:SupplementalCategories><r:Bag>
              <r:li>FR-SLOT-ONE</r:li>
            </r:Bag></photoshop:SupplementalCategories>
            """)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(first),
                       XMPPatch(supplementalCategoryEdits: [.first: .set("FR-SLOT-ONE")]))

        let second = makePacket(included: ["0x2214"], body: """
            <photoshop:SupplementalCategories><r:Bag>
              <r:li>{ignored}</r:li><r:li>  Sports &amp; culture  </r:li><r:li>Unchecked third</r:li>
            </r:Bag></photoshop:SupplementalCategories>
            """)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(second),
                       XMPPatch(supplementalCategoryEdits: [.second: .set("  Sports & culture  ")]))

        let secondClear = makePacket(included: ["0x2214"], body: """
            <photoshop:SupplementalCategories><r:Bag>
              <r:li> </r:li><r:li/>
            </r:Bag></photoshop:SupplementalCategories>
            """)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(secondClear),
                       XMPPatch(supplementalCategoryEdits: [.second: .clear]))

        let third = makePacket(included: ["0x3214"], body: """
            <photoshop:SupplementalCategories><r:Bag>
              <r:li> </r:li><r:li> </r:li><r:li>FR-SLOT-THREE</r:li>
            </r:Bag></photoshop:SupplementalCategories>
            """)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(third),
                       XMPPatch(supplementalCategoryEdits: [.third: .set("FR-SLOT-THREE")]))

        let mixed = makePacket(included: ["0x3214", "0x1214", "0x269"],
                               attributes: #"photoshop:Headline="Other field""#, body: """
            <photoshop:SupplementalCategories><r:Bag>
              <r:li/><r:li>{ignored}</r:li><r:li>Third &amp; final</r:li>
            </r:Bag></photoshop:SupplementalCategories>
            """)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(mixed), XMPPatch(
            headline: .set("Other field"), supplementalCategoryEdits: [.first: .clear, .third: .set("Third & final")]
        ))
    }

    func testSupplementalCategoryExportUsesNativeMasksSpacesAndEmptyItems() throws {
        let examples: [(XMPPatch, [String], [String])] = [
            (XMPPatch(supplementalCategoryEdits: [.first: .set("One")]), ["0x1214"], ["One"]),
            (XMPPatch(supplementalCategoryEdits: [.second: .set("Two")]), ["0x2214"], [" ", "Two"]),
            (XMPPatch(supplementalCategoryEdits: [.second: .clear]), ["0x2214"], [" ", ""]),
            (XMPPatch(supplementalCategoryEdits: [.third: .set("Three")]), ["0x3214"], [" ", " ", "Three"]),
            (XMPPatch(supplementalCategoryEdits: [.third: .clear]), ["0x3214"], [" ", " ", ""]),
            (XMPPatch(supplementalCategoryEdits: [.first: .set("One"), .third: .clear]),
             ["0x1214", "0x3214"], ["One", " ", ""]),
            (XMPPatch(supplementalCategoryEdits: [.first: .clear, .second: .set("Two")]),
             ["0x1214", "0x2214"], ["", "Two"]),
            (XMPPatch(supplementalCategoryEdits: [.first: .clear, .third: .set("Three")]),
             ["0x1214", "0x3214"], ["", " ", "Three"]),
            (XMPPatch(supplementalCategoryEdits: [.first: .set("One"), .second: .clear, .third: .set("Three")]),
             ["0x1214", "0x2214", "0x3214"], ["One", "", "Three"])
        ]
        let items = try NSRegularExpression(pattern: #"<rdf:li\b[^>]*?(?:>([^<]*)</rdf:li>|/>)"#)
        for (patch, flags, entries) in examples {
            let data = try PhotoMechanicTemplate.encode(patch)
            let xml = try XMLDocument(data: data)
            XCTAssertEqual(try xml.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
                .compactMap(\.stringValue), ["0x00"] + flags)
            XCTAssertEqual(try xml.nodes(forXPath: "//*[local-name()='FieldsToMerge']//*[local-name()='li']")
                .compactMap(\.stringValue), ["0x00"])
            // XMLDocument normalizes the single-space padding to empty when parsing.
            let wire = String(decoding: data, as: UTF8.self)
            let start = try XCTUnwrap(wire.range(of: "<photoshop:SupplementalCategories"))
            let end = try XCTUnwrap(wire.range(of: "</photoshop:SupplementalCategories>"))
            let bag = String(wire[start.upperBound..<end.lowerBound])
            let literals = items.matches(in: bag, range: NSRange(bag.startIndex..., in: bag)).map {
                Range($0.range(at: 1), in: bag).map { String(bag[$0]) } ?? ""
            }
            XCTAssertEqual(literals, entries)
            XCTAssertEqual(try PhotoMechanicTemplate.decode(data), patch)
        }
    }

    func testSupplementalCategoryExportRejectsBlankSets() {
        for text in ["", " ", "  ", "\t\n"] {
            let patch = XMPPatch(supplementalCategoryEdits: [.second: .set(text)])
            XCTAssertThrowsError(try PhotoMechanicTemplate.encode(patch)) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Supplemental Category 2"))
            }
        }
    }

    func testSupplementalCategoryTemplateRejectsMissingPositionsAndUnsupportedMerge() {
        let unpadded = """
            <photoshop:SupplementalCategories><r:Bag><r:li>Unpadded</r:li></r:Bag></photoshop:SupplementalCategories>
            """
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x2214"], body: unpadded))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue("Supplemental Category 2"))
        }
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(included: ["0x1214"], merged: ["0x1214"], body: unpadded))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Append Supplemental Category 1"]))
        }
    }

    func testStandaloneTemplateCannotReplaceAnEntireSupplementalCategoryList() {
        let changes: [XMPChange<IPTCValue>] = [
            .clear, .set(.list(["One", "Two", "Three", "Four"]))
        ]
        for change in changes {
            XCTAssertThrowsError(try PhotoMechanicTemplate.encode(XMPPatch(iptc: [.supplementalCategories: change]))) {
                XCTAssertEqual($0 as? PhotoMechanicTemplateError, .unsupported(["Supplemental Categories"]))
            }
        }
    }

    private func makePacket(included: [String]?, merged: [String] = [], style: String = "1",
                            attributes: String = "", body: String = "") -> Data {
        func mask(_ name: String, _ entries: [String]) -> String {
            let items = entries.map { "<r:li>\($0)</r:li>" }.joined()
            return "<p:\(name)><r:Bag>\(items)</r:Bag></p:\(name)>"
        }
        return Data("""
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
          xmlns:p="http://ns.camerabits.com/photomechanic/1.0/"
          xmlns:d="http://purl.org/dc/elements/1.1/"
          xmlns:c="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
          xmlns:rights="http://ns.adobe.com/xap/1.0/rights/"
          xmlns:lr="http://ns.adobe.com/lightroom/1.0/"
          xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
          <r:Description r:about="" p:CaptionMergeStyle="\(style)" \(attributes)>
            \(included.map { mask("FieldsToApply", $0) } ?? "")
            \(mask("FieldsToMerge", merged))
            \(body)
          </r:Description>
        </r:RDF>
        """.utf8)
    }
}
