import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct FrameReviewTemplateVariablesTests {
    @Test func nativeCaseModifiersDoNotChangeImportedTemplateGrammar() throws {
        let format = "{city:UC} / {city:0:UC}"
        let values = [PhotoMechanicTemplateVariables.Variable.city: "Boston"]
        #expect(try PhotoMechanicTemplateVariables.expand(format, values: values, field: "Caption", style: .frameReview)
                    == "BOSTON / BOSTON")
        #expect(try PhotoMechanicTemplateVariables.expand(format, values: values, field: "Caption", style: .photoMechanic)
                    == "Boston / BOSTON")
    }

    @Test func fieldsExpandAfterReopeningAnAcceptedPatch() async throws {
        try await usingSidecar { sidecar in
            let store = XMPStore()
            let original = try await store.read(sidecar)
            let seeded = try await store.apply(
                XMPPatch(iptc: [.city: .set(.text("Boston")), .personsShown: .set(.list(["Existing"]))]),
                to: sidecar, expected: original.version
            )
            let template = XMPPatch(
                label: .set("{slug}"), caption: .set("{city} / {credit} ({iptcyear4})"),
                keywords: .replace(["{slug}", "{some other text}"]), creator: .set("{slug}"), credit: .set("{slug}"),
                iptc: [
                    .objectTitle: .set(.text("{slug}")),
                    .city: .set(.text("{city} area")),
                    .dateCreated: .set(.text("{date}")),
                    .maxAvailableWidth: .set(.text("{seqn}")),
                    .locationsShown: .set(.records([
                        IPTCRecord(fields: [.locationCity: .text("{city}"), .locationIDs: .list(["urn:example:{slug}"])])
                    ]))
                ],
                iptcAppends: [.personsShown: .list(["{slug}"])],
                supplementalCategoryEdits: [.first: .set("{slug}")],
                templateVariableStyle: .frameReview,
                templateVariableValues: ["slug": "DEMO", "date": "2026-12-09", "sequence": "42"]
            )
            let reopened = try JSONDecoder().decode(XMPPatch.self, from: JSONEncoder().encode(template))
            #expect(reopened.referencedTemplateVariables == ["slug", "date", "sequence"])
            #expect(reopened.requiredTemplateVariables == ["slug", "date", "sequence"])
            #expect(reopened.referencesTemplateVariable("seqn"))
            let saved = try await store.apply(reopened, to: sidecar, expected: seeded.version)
            #expect(saved.metadata.caption == "Boston area / DEMO (2026)")
            #expect(saved.metadata.label == "DEMO")
            #expect(saved.metadata.creator == "DEMO")
            #expect(saved.metadata.credit == "DEMO")
            #expect(saved.metadata.keywords == ["DEMO", "{some other text}"])
            #expect(saved.metadata.iptc[.objectTitle] == .text("DEMO"))
            #expect(saved.metadata.iptc[.city] == .text("Boston area"))
            #expect(saved.metadata.iptc[.dateCreated] == .text("2026-12-09"))
            #expect(saved.metadata.iptc[.maxAvailableWidth] == .text("42"))
            #expect(saved.metadata.iptc[.locationsShown] == .records([
                IPTCRecord(fields: [.locationCity: .text("Boston area"), .locationIDs: .list(["urn:example:DEMO"])])
            ]))
            #expect(saved.metadata.iptc[.personsShown] == .list(["Existing", "DEMO"]))
            #expect(saved.metadata.iptc[.supplementalCategories] == .list(["DEMO"]))
        }
    }

    @Test func extendingAnImportedTemplatePreservesItsCaptureDateVariable() async throws {
        try await usingSidecar { sidecar in
            let patch = XMPPatch(
                caption: .set("{date}"), iptc: [.objectTitle: .set(.text("{slug}"))],
                templateVariableStyle: .photoMechanicExtended,
                templateVariableValues: ["slug": "Keep {date} literal", "date": "2026-12-09"]
            )
            let date = "Dec 8, 2026"
            let rendered = try XMPStore.renderCopySidecar(
                patch, sourceSidecar: sidecar, sourceImage: sidecar.deletingPathExtension().appendingPathExtension("raw"),
                variableCaptureShortDate: date
            )
            let data = try #require(rendered)
            let metadata = try XMPPacket(data).metadata()
            #expect(metadata.caption == date)
            #expect(metadata.iptc[.objectTitle] == .text("Keep {date} literal"))
            #expect(patch.requiredTemplateVariables == ["slug"])
            #expect(throws: PhotoMechanicTemplateError.unsupported(["Slug: variable {slug}"])) {
                try PhotoMechanicTemplate.encode(patch)
            }
        }
    }

    @Test func missingOperationValuesAndDependencyLoopsLeaveTheSidecarUnchanged() async throws {
        try await usingSidecar { sidecar in
            let store = XMPStore()
            let original = try await store.read(sidecar)
            let missing = XMPPatch(iptc: [.objectTitle: .set(.text("{slug}"))], templateVariableStyle: .frameReview)
            await #expect(throws: XMPStoreError.missingTemplateVariable("slug")) {
                try await store.apply(missing, to: sidecar, expected: original.version)
            }
            let circular = XMPPatch(
                iptc: [.city: .set(.text("{state}")), .stateOrProvince: .set(.text("{city}"))],
                templateVariableStyle: .frameReview
            )
            await #expect(throws: XMPStoreError.recursiveTemplateVariable) {
                try await store.apply(circular, to: sidecar, expected: original.version)
            }
            #expect(try await store.read(sidecar).version == original.version)
        }
    }

    private func usingSidecar(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder.appendingPathComponent("frame.xmp"))
    }
}
