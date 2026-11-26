import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct CaptionTemplateFieldStateTests {
    @Test func assignmentFieldsApplyOnMeaningfulEditAndRespectManualUnchecking() {
        var template = CaptionTemplate()
        #expect(template.appliedFields.isEmpty)
        #expect(!template.hasStoredValues)

        template.chooseTextAction(.prefix, for: .caption)
        template.chooseTextAction(.replace, for: .headline)
        template.chooseExtendedAction(.set, for: .objectTitle)
        #expect(template.action(for: .caption) == .prefix)
        #expect(template.iptcAction(for: .objectTitle) == .set)
        #expect(template.xmpPatch == XMPPatch())

        template.editText("  Caption.\n", for: .caption)
        template.editText("Press preview", for: .headline)
        template.editExtendedValue(.text("Press day"), for: .objectTitle)
        template.editKeywords(["Cambridge, MA"])
        #expect(template.appliedFields == [.common(.caption), .common(.headline), .common(.keywords), .iptc(.objectTitle)])
        #expect(template.xmpPatch.caption == .set("  Caption.\n"))
        #expect(template.xmpPatch.captionPlacement == .prefix)
        #expect(template.xmpPatch.keywords == .append(["Cambridge", "MA"]))

        template.setApplied(false, for: .common(.headline))
        template.editText("Final headline", for: .headline)
        template.editText("  \n", for: .caption)
        template.editExtendedValue(.text(""), for: .objectTitle)
        template.editKeywords([" "])
        #expect(template.appliedFields.isEmpty)
        #expect(template.xmpPatch == XMPPatch())
        #expect(template.headline == "Final headline")
        #expect(template.hasStoredValues)

        template.setApplied(true, for: .common(.headline))
        #expect(template.xmpPatch.headline == .set("Final headline"))
        template.chooseTextAction(.clear, for: .caption)
        #expect(template.isApplied(.common(.caption)))
        #expect(template.isExplicitClear(.common(.caption)))
        #expect(template.xmpPatch.caption == .set(""))
    }

    @Test func uncheckedExtendedValuesAndOperationsSurviveSaveAndReopen() throws {
        let records = IPTCValue.records([IPTCRecord(fields: [.licensorName: .text("Sample Licensing")])])
        var template = try CaptionTemplate(importing: XMPPatch(
            iptc: [.contactAddress: .set(.text("123 Sample Street")), .objectTitle: .clear],
            iptcAppends: [.licensors: records], dateCreatedSource: .today
        ))
        let originalPatch = template.interchangePatch
        let fields = template.appliedFields
        for field in fields { template.setApplied(false, for: field) }
        #expect(template.appliedFields.isEmpty)
        #expect(template.xmpPatch == XMPPatch())
        #expect(template.hasStoredValues)

        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        #expect(reopened == template)
        #expect(reopened.iptcValue(for: .contactAddress) == .text("123 Sample Street"))
        #expect(reopened.iptcValue(for: .licensors) == records)
        #expect(reopened.iptcAction(for: .licensors) == .append)
        #expect(reopened.iptcAction(for: .dateCreated) == .today)
        #expect(reopened.isExplicitClear(.iptc(.objectTitle)))
        for field in fields { reopened.setApplied(true, for: field) }
        #expect(reopened.interchangePatch == originalPatch)
    }

    @Test func fixedDateModeWaitsForAValueAndUncheckedInvalidDatesDoNotBlockOtherFields() {
        var template = CaptionTemplate(headline: "Reviewed headline")
        template.chooseExtendedAction(.fixedDay, for: .dateCreated)
        #expect(template.iptcAction(for: .dateCreated) == .fixedDay)
        #expect(!template.isApplied(.iptc(.dateCreated)))
        #expect(template.validationError == nil)

        template.editExtendedValue(.text("2024-20-90"), for: .dateCreated)
        #expect(template.isApplied(.iptc(.dateCreated)))
        #expect(template.validationError == .invalidFixedDay)
        template.setApplied(false, for: .iptc(.dateCreated))
        #expect(template.validationError == nil)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        #expect(template.xmpPatch.headline == .set("Reviewed headline"))

        template.editExtendedValue(.text("2024-07-05"), for: .dateCreated)
        #expect(!template.isApplied(.iptc(.dateCreated)))
        template.setApplied(true, for: .iptc(.dateCreated))
        #expect(template.validationError == nil)
        #expect(template.xmpPatch.dateCreatedSource == .fixedDay("2024-07-05"))
    }

    @Test func noRatingAndBlankLabelDifferFromUnratedAndExplicitLabelClear() {
        var template = CaptionTemplate()
        template.editRating(nil)
        template.editXMPLabel(" ")
        #expect(template.appliedFields.isEmpty)
        #expect(template.xmpPatch.rating == .unchanged)
        #expect(template.xmpPatch.label == .unchanged)

        template.editRating(0)
        template.clearXMPLabel()
        #expect(template.appliedFields == [.rating, .xmpLabel])
        #expect(template.xmpPatch.rating == .set(0))
        #expect(template.xmpPatch.label == .clear)
        template.setApplied(false, for: .xmpLabel)
        #expect(template.xmpPatch.label == .unchanged)
        template.setApplied(true, for: .xmpLabel)
        #expect(template.xmpPatch.label == .clear)
    }

    @Test func oldExplicitEmptyOperationsKeepTheirInterchangeBehavior() throws {
        let patch = XMPPatch(
            label: .set(""), caption: .set(""), keywords: .replace([]),
            iptc: [.contactEmail: .set(.text(""))]
        )
        let template = try CaptionTemplate(importing: patch)
        let data = try JSONEncoder().encode(template)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["storedFieldApplication"] == nil)
        var legacy = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        #expect(legacy.interchangePatch == patch)
        let applied = legacy.appliedFields
        for field in applied { legacy.setApplied(false, for: field) }
        #expect(legacy.interchangePatch == XMPPatch())
        for field in applied { legacy.setApplied(true, for: field) }
        #expect(legacy.interchangePatch == patch)
    }

    @Test func effectiveApplySummaryExcludesNoOpAppendButPreservesLegacyBlankReplace() {
        var template = CaptionTemplate()
        template.setAction(.prefix, for: .caption)
        template.setIPTCAction(.append, for: .licensors)
        template.editIPTC(.licensors, value: .records([IPTCRecord(fields: [.licensorName: .text(" ")])]))
        template.setAction(.replace, for: .headline)
        #expect(template.appliedFields == [.common(.headline)])
        #expect(template.xmpPatch.caption == .unchanged)
        #expect(template.xmpPatch.iptcAppends.isEmpty)
        #expect(template.xmpPatch.headline == .set(""))
    }

    @Test func excludedTemplateVariableCannotBlockUnrelatedEdits() throws {
        var template = try CaptionTemplate(importing: XMPPatch(
            caption: .set("{filenamebase}"), headline: .set("Night desk"), templateVariableStyle: .photoMechanic
        ))
        template.editText("{no_such_metadata_variable}", for: .caption)
        #expect(template.validationError != nil)
        template.setApplied(false, for: .common(.caption))
        #expect(template.validationError == nil)
        #expect(template.xmpPatch.caption == .unchanged)
        #expect(template.xmpPatch.headline == .set("Night desk"))
    }

    @Test func layoutMovesAndHidesFieldsWithoutChangingTheirApplyState() throws {
        let caption = MetadataTemplateField.common(.caption)
        let title = MetadataTemplateField.iptc(.objectTitle)
        let address = MetadataTemplateField.iptc(.contactAddress)
        var layout = MetadataTemplateLayout(assignment: [caption, caption, title], savedDefaults: [address, caption, address])
        #expect(layout.fields(in: .assignment) == [caption, title])
        #expect(layout.fields(in: .savedDefaults) == [address])

        var template = CaptionTemplate(caption: "Carried in the template")
        template.editExtendedValue(.text("123 Sample Street"), for: .contactAddress)
        layout.setSection(.assignment, for: address)
        #expect(layout.fields(in: .assignment) == [caption, title, address])
        #expect(layout.section(for: address) == .assignment)
        layout.setSection(nil, for: address)
        #expect(layout.section(for: address) == nil)
        #expect(template.isApplied(address))
        #expect(template.xmpPatch.iptc[.contactAddress] == .set(.text("123 Sample Street")))

        let data = try JSONEncoder().encode(layout)
        #expect(try JSONDecoder().decode(MetadataTemplateLayout.self, from: data) == layout)
    }
}
