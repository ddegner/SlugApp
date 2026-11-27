import Foundation
import Testing
@testable import FrameReviewCore

struct PhotoMechanicTemplateInstructionVariablesTests {
    @Test func activeInstructionsKeepNativeVariablesThroughExportAndReimport() throws {
        let text = "Digital original {filenamebase:-4,4}\n{state:0,3:UC} {iptcmonthname} {iyr4}"
        let template = packet(active: ["0x228"], body: "<photoshop:Instructions>\(text)</photoshop:Instructions>")
        let expected = XMPPatch(iptc: [.instructions: .set(.text(text))], templateVariableStyle: .photoMechanic)
        let imported = try PhotoMechanicTemplate.decode(template)
        #expect(imported == expected)

        let exported = try PhotoMechanicTemplate.encode(imported)
        let document = try XMLDocument(data: exported)
        let fields = try document.nodes(forXPath: "//*[local-name()='FieldsToApply']//*[local-name()='li']")
        #expect(fields.compactMap(\.stringValue) == ["0x00", "0x228"])
        #expect(try PhotoMechanicTemplate.decode(exported) == expected)
    }

    @Test func inactiveInstructionsDoNotRequireVariableSupport() throws {
        let body = "<photoshop:Instructions>{unknown}</photoshop:Instructions><photoshop:Headline>{city}</photoshop:Headline>"
        let imported = try PhotoMechanicTemplate.decode(packet(active: ["0x269"], body: body))
        #expect(imported == XMPPatch(headline: .set("{city}"), templateVariableStyle: .photoMechanic))
    }

    @Test func unsupportedInstructionsSyntaxStillReportsItsDestination() {
        for text in ["{unknown}", #"\match\"#, "{city:0,:UC}"] {
            let template = packet(active: ["0x228"], body: "<photoshop:Instructions>\(text)</photoshop:Instructions>")
            #expect(throws: PhotoMechanicTemplateError.unsupported(["Instructions variables or code replacements"])) {
                try PhotoMechanicTemplate.decode(template)
            }
        }
    }

    @Test func exportingInstructionsVariablesRequiresExplicitPhotoMechanicStyle() throws {
        let plain = XMPPatch(iptc: [.instructions: .set(.text("{filenamebase}"))])
        #expect(throws: PhotoMechanicTemplateError.unsupported(["Instructions variables or code replacements"])) {
            try PhotoMechanicTemplate.encode(plain)
        }

        let unsupportedDestination = XMPPatch(iptc: [.city: .set(.text("{filenamebase}"))],
                                             templateVariableStyle: .photoMechanic)
        #expect(throws: PhotoMechanicTemplateError.unsupported(["City variables or code replacements"])) {
            try PhotoMechanicTemplate.encode(unsupportedDestination)
        }

        let literal = XMPPatch(iptc: [.instructions: .set(.text("For publication"))])
        #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(literal)) == literal)
    }

    private func packet(active: [String], body: String) -> Data {
        let fields = active.map { "<rdf:li>\($0)</rdf:li>" }.joined()
        return Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/"
                 xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
          <rdf:Description rdf:about="">
            <pm:FieldsToApply><rdf:Bag>\(fields)</rdf:Bag></pm:FieldsToApply>
            \(body)
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
    }
}
