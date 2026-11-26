import Foundation
import XCTest
@testable import FrameReviewCore

@MainActor
final class IPTCControlledValueTests: XCTestCase {
    func testMenusOfferCurrentIPTCAndPLUSIdentifiers() {
        let plus = "http://ns.useplus.org/ldf/vocab/"
        let digital = "http://cv.iptc.org/newscodes/digitalsourcetype/"
        let expected: [IPTCField: (String, [String])] = [
            .minorModelAgeDisclosure: (plus, [
                "AG-UNK", "AG-A25", "AG-A24", "AG-A23", "AG-A22", "AG-A21", "AG-A20",
                "AG-A19", "AG-A18", "AG-A17", "AG-A16", "AG-A15", "AG-U14"
            ]),
            .modelReleaseStatus: (plus, ["MR-NON", "MR-NAP", "MR-UMR", "MR-LMR"]),
            .propertyReleaseStatus: (plus, ["PR-NON", "PR-NAP", "PR-UPR", "PR-LPR"]),
            .dataMining: (plus, [
                "DMI-UNSPECIFIED", "DMI-ALLOWED", "DMI-PROHIBITED-AIMLTRAINING",
                "DMI-PROHIBITED-GENAIMLTRAINING", "DMI-PROHIBITED-EXCEPTSEARCHENGINEINDEXING",
                "DMI-PROHIBITED", "DMI-PROHIBITED-SEECONSTRAINT", "DMI-PROHIBITED-SEEEMBEDDEDRIGHTSEXPR",
                "DMI-PROHIBITED-SEELINKEDRIGHTSEXPR"
            ]),
            .digitalSourceType: (digital, [
                "digitalCapture", "computationalCapture", "negativeFilm", "positiveFilm", "print", "humanEdits",
                "compositeWithTrainedAlgorithmicMedia", "algorithmicallyEnhanced", "digitalCreation", "dataDrivenMedia",
                "trainedAlgorithmicMedia", "algorithmicMedia", "screenCapture", "virtualRecording", "composite",
                "compositeCapture", "compositeSynthetic"
            ])
        ]
        XCTAssertEqual(Set(IPTCField.allCases.filter { !$0.controlledValues.isEmpty }), Set(expected.keys))
        for (field, (prefix, codes)) in expected {
            XCTAssertEqual(field.kind, .resource)
            XCTAssertEqual(field.controlledValues.map(\.uri), codes.map { prefix + $0 })
            XCTAssertEqual(Set(field.controlledValues.map(\.label)).count, codes.count)
        }
    }

    func testControlledAndUnknownURIsRoundTripWithoutRewritingTheirValues() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sidecar = folder.appendingPathComponent("ControlledValues.xmp")
        let store = XMPStore()
        let start = try await store.read(sidecar)
        var values: [IPTCField: IPTCValue] = [:]
        for field in IPTCField.allCases where !field.controlledValues.isEmpty {
            let last = try XCTUnwrap(field.controlledValues.last)
            values[field] = .text(last.uri)
        }
        let saved = try await store.apply(XMPPatch(iptc: values.mapValues(XMPChange.set)),
                                          to: sidecar, expected: start.version)
        XCTAssertEqual(saved.metadata.iptc, values)
        let unknown: [IPTCField: IPTCValue] = [
            .modelReleaseStatus: .text("urn:example:release:Future_v2"),
            .digitalSourceType: .text("http://cv.iptc.org/newscodes/digitalsourcetype/softwareImage")
        ]
        let imported = try await store.apply(XMPPatch(iptc: unknown.mapValues(XMPChange.set)),
                                             to: sidecar, expected: saved.version)
        values.merge(unknown) { _, newValue in newValue }
        XCTAssertEqual(imported.metadata.iptc, values)
        let edited = try await store.apply(XMPPatch(caption: .set("Only the caption changed")),
                                           to: sidecar, expected: imported.version)
        XCTAssertEqual(edited.metadata.iptc, values)

        let document = try XMLDocument(contentsOf: sidecar, options: [.nodeLoadExternalEntitiesNever])
        let resources = try document.nodes(forXPath: "//@*[local-name()='resource']").compactMap(\.stringValue)
        XCTAssertEqual(Set(resources), Set(values.values.compactMap { value in
            if case .text(let uri) = value { return uri }
            return nil
        }))
    }
}
