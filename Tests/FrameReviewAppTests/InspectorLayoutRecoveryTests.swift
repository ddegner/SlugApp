import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct InspectorLayoutRecoveryTests {
    @Test func duplicateSavedIdentitiesKeepTheFirstOccurrenceAndTheConfiguredOrder() throws {
        var original = InspectorLayout()
        original.move([.histogram], before: .marks)
        original.moveField(.metadata(.headline), before: .metadata(.caption), in: .metadata)
        original.moveField(.capture(.iso), before: .capture(.captureDate), in: .photoInfo)
        original.setShown(true, field: .metadata(.creator), section: .metadata)
        original.setPinned(true, field: .capture(.iso))
        var saved = try object(original)
        saved["isExtendedMetadataExpanded"] = true
        for key in ["order", "metadataFields", "photoInfoFields", "summaryFields", "extendedMetadataOrder"] {
            let entries = try #require(saved[key] as? [Any])
            saved[key] = entries.flatMap { [$0, $0] }
        }
        let restored = try decode(saved)
        #expect(restored == original)
        let encoded = try object(restored)
        #expect(encoded["isExtendedMetadataExpanded"] == nil)
        let visible = restored.visibleMetadataFields(includingExtended: true)
        #expect(Set(visible).count == visible.count)
    }

    @Test func missingSectionsAreRestoredAfterTheSavedSectionOrder() throws {
        var saved = try object(InspectorLayout())
        saved["order"] = try json([InspectorSection.histogram, .metadata, .histogram])
        let restored = try decode(saved)
        #expect(restored.order == [.histogram, .metadata, .marks, .photoInfo])
        #expect(restored.expanded == InspectorLayout().expanded)
    }

    @Test func summaryRecoveryRemovesHiddenAndDuplicatePinsAndKeepsTheFirstThreeValidPins() throws {
        var saved = try object(InspectorLayout())
        saved["summaryFields"] = try json([
            InspectorField.capture(.iso), .capture(.iso), .metadata(.headline),
            .capture(.aperture), .capture(.focalLength), .capture(.lens)
        ])
        let restored = try decode(saved)
        #expect(restored.summaryFields == [.capture(.iso), .capture(.aperture), .capture(.focalLength)])
        #expect(restored.summaryFields.allSatisfy(restored.photoInfoFields.contains))
    }

    @Test func intentionallyEmptyFieldListsStayEmpty() throws {
        var saved = try object(InspectorLayout())
        saved["metadataFields"] = [] as [Any]
        saved["photoInfoFields"] = [] as [Any]
        saved["summaryFields"] = [] as [Any]
        let restored = try decode(saved)
        #expect(restored.metadataFields.isEmpty)
        #expect(restored.photoInfoFields.isEmpty)
        #expect(restored.summaryFields.isEmpty)
        #expect(restored.order == InspectorLayout().order)
        #expect(restored.extendedMetadataFields.contains(.metadata(.caption)))
    }

    @Test func olderPreferencesKeepTheirValidChoicesWithoutTheNewExtendedKeys() throws {
        var original = InspectorLayout()
        original.setShown(false, field: .metadata(.caption), section: .metadata)
        original.setShown(true, field: .metadata(.copyright), section: .metadata)
        original.moveField(.metadata(.copyright), before: .metadata(.headline), in: .metadata)
        original.setExpanded(false, section: .marks)
        original.setExpanded(true, section: .photoInfo)
        var saved = try object(original)
        saved.removeValue(forKey: "extendedMetadataOrder")
        saved.removeValue(forKey: "isExtendedMetadataExpanded")
        let restored = try decode(saved)
        #expect(restored == original)
        #expect(restored.metadataFields == [.metadata(.copyright), .metadata(.headline), .metadata(.keywords)])
        #expect(restored.extendedMetadataFields.contains(.metadata(.caption)))
        #expect(!restored.extendedMetadataFields.contains(.metadata(.copyright)))
    }

    private func json(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func object(_ layout: InspectorLayout) throws -> [String: Any] {
        try #require(json(layout) as? [String: Any])
    }

    private func decode(_ saved: [String: Any]) throws -> InspectorLayout {
        try JSONDecoder().decode(InspectorLayout.self, from: JSONSerialization.data(withJSONObject: saved))
    }
}
