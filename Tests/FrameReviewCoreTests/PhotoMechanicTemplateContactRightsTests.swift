import Foundation
import FrameReviewCore
import XCTest

final class PhotoMechanicTemplateContactRightsTests: XCTestCase {
    func testNativeContactFlagsApplyOnlyTheEnabledLiteral() throws {
        let email = "desk@example.test, photos+wire@example.test"
        let phone = "+1 202 555 0100 ext. 2, +1 202 555 0101"
        let contact = """
        <core:CreatorContactInfo core:CiEmailWork="\(email)" core:CiTelWork="\(phone)"
          core:CiUrlWork="https://unchecked.example.test/"/>
        """
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(applying: ["0x800a"], body: contact)),
                       XMPPatch(iptc: [.contactEmail: .set(.text(email))]))
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(applying: ["0x800b"], body: contact)),
                       XMPPatch(iptc: [.contactPhone: .set(.text(phone))]))
    }

    func testNativePLUSFlagsApplyOnlyTheEnabledOrderedRecords() throws {
        let body = """
        <plus:ImageCreator><rdf:Seq>
          <rdf:li plus:ImageCreatorName="Studio, East" plus:ImageCreatorID="desk-17"/>
          <rdf:li plus:ImageCreatorID="https://example.test/creators/4"/>
        </rdf:Seq></plus:ImageCreator>
        <plus:CopyrightOwner><rdf:Seq>
          <rdf:li plus:CopyrightOwnerName="Archive, Inc."/>
          <rdf:li plus:CopyrightOwnerID="rights-23"/>
        </rdf:Seq></plus:CopyrightOwner>
        """
        let creators = XMPPatch(iptc: [.imageCreators: .set(.records([
            IPTCRecord(fields: [.imageCreatorName: .text("Studio, East"), .imageCreatorID: .text("desk-17")]),
            IPTCRecord(fields: [.imageCreatorID: .text("https://example.test/creators/4")])
        ]))])
        let owners = XMPPatch(iptc: [.copyrightOwners: .set(.records([
            IPTCRecord(fields: [.copyrightOwnerName: .text("Archive, Inc.")]),
            IPTCRecord(fields: [.copyrightOwnerID: .text("rights-23")])
        ]))])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(applying: ["0x8019"], body: body)), creators)
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(applying: ["0x801a"], body: body)), owners)
    }

    func testNativeExplicitBlanksClearAndExportWithAllFourFlags() throws {
        let body = """
        <core:CreatorContactInfo core:CiEmailWork="" core:CiTelWork=""/>
        <plus:ImageCreator><rdf:Seq><rdf:li plus:ImageCreatorName="" plus:ImageCreatorID=""/></rdf:Seq></plus:ImageCreator>
        <plus:CopyrightOwner><rdf:Seq><rdf:li rdf:parseType="Resource"/></rdf:Seq></plus:CopyrightOwner>
        """
        let ids = ["0x800a", "0x800b", "0x8019", "0x801a"]
        let patch = XMPPatch(iptc: [
            .contactEmail: .clear, .contactPhone: .clear, .imageCreators: .clear, .copyrightOwners: .clear
        ])
        XCTAssertEqual(try PhotoMechanicTemplate.decode(makePacket(applying: ids, body: body)), patch)

        let exported = try PhotoMechanicTemplate.encode(patch)
        let document = try XMLDocument(data: exported)
        let flags = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        XCTAssertEqual(flags.compactMap(\.stringValue), ["0x00"] + ids)
        let emptyOwner = try XCTUnwrap(document.nodes(forXPath:
            "//*[local-name()='CopyrightOwner']/*[local-name()='Seq']/*[local-name()='li']").first as? XMLElement)
        XCTAssertEqual(emptyOwner.attribute(forName: "rdf:parseType")?.stringValue, "Resource")
        XCTAssertEqual(try PhotoMechanicTemplate.decode(exported), patch)
    }

    func testExportKeepsPLUSOrderAndTreatsURLShapedIDsAsLiterals() throws {
        let patch = XMPPatch(iptc: [
            .imageCreators: .set(.records([
                IPTCRecord(fields: [.imageCreatorID: .text("https://example.test/creators/5")]),
                IPTCRecord(fields: [.imageCreatorID: .text("desk-18")])
            ]))
        ])
        let exported = try PhotoMechanicTemplate.encode(patch)
        let document = try XMLDocument(data: exported)
        let identifiers = try document.nodes(forXPath: "//*[local-name()='ImageCreator']/*[local-name()='Seq']/*/*[local-name()='ImageCreatorID']")
        XCTAssertEqual(identifiers.compactMap(\.stringValue), ["https://example.test/creators/5", "desk-18"])
        XCTAssertTrue(identifiers.allSatisfy { ($0 as? XMLElement)?.attributes?.isEmpty ?? true })
        XCTAssertEqual(try PhotoMechanicTemplate.decode(exported), patch)
    }

    func testActiveMissingPayloadAndOpaquePLUSRecordsAreRejected() throws {
        XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(applying: ["0x800a"], body: ""))) {
            XCTAssertEqual($0 as? PhotoMechanicTemplateError, .invalidValue(IPTCField.contactEmail.title))
        }
        for item in [
            #"<rdf:li plus:ImageCreatorID="desk-17" vendor:class="internal"/>"#,
            #"<rdf:li rdf:parseType="Resource"><plus:ImageCreatorID rdf:resource="https://example.test/17"/></rdf:li>"#
        ] {
            let body = "<plus:ImageCreator><rdf:Seq>\(item)</rdf:Seq></plus:ImageCreator>"
            XCTAssertThrowsError(try PhotoMechanicTemplate.decode(makePacket(applying: ["0x8019"], body: body)))
        }
    }

    private func makePacket(applying flags: [String], body: String) -> Data {
        let mask = flags.map { "<rdf:li>\($0)</rdf:li>" }.joined()
        return Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
          xmlns:p="http://ns.camerabits.com/photomechanic/1.0/"
          xmlns:core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:plus="http://ns.useplus.org/ldf/xmp/1.0/"
          xmlns:vendor="urn:example:vendor">
          <rdf:Description rdf:about="">
            <p:FieldsToApply><rdf:Bag>\(mask)</rdf:Bag></p:FieldsToApply>
            \(body)
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
    }
}
