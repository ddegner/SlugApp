import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct CaptionTemplateFieldStateTests {
    @Test func legacyCreatorCheckboxesHaveNoEffectOnDefaultsOrOtherTemplates() throws {
        var legacy = CaptionTemplate(credit: "Studio", iptc: [.captionWriter: .set(.text("JS"))])
        legacy.setTemplateFieldChecked(false, for: .common(.credit))
        legacy.setTemplateFieldChecked(false, for: .iptc(.captionWriter))
        legacy.setTemplateFieldChecked(true, for: .common(.copyright))
        legacy.setTemplateFieldChecked(true, for: .iptc(.source))
        var saved = SavedWorkspace()
        saved.creatorDefaults = legacy
        saved.template = legacy
        let reopened = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(saved))
        let defaults = try #require(reopened.creatorDefaults)
        #expect(defaults.xmpPatch == XMPPatch(credit: .set("Studio"), iptc: [.captionWriter: .set(.text("JS"))]))
        #expect(reopened.template == legacy)
        #expect(reopened.template.populated(with: defaults).interchangePatch == legacy.interchangePatch)
    }

    @Test func customCreatorFieldsIgnoreEmptyValuesAndKeepPopulatedSlots() {
        var details = CaptionTemplate(rating: 0, xmpLabel: .set(" "), iptc: [
            .licensors: .set(.records([IPTCRecord()])), .personsShown: .set(.list(["", " "]))
        ])
        details.editSupplementalCategorySlot(.first, value: "Agency")
        details.setSupplementalCategorySlotChecked(false, for: .first)
        details.setSupplementalCategorySlotChecked(true, for: .second)
        let defaults = details.creatorDefaultValues
        #expect(defaults.xmpPatch == XMPPatch(rating: .set(0), supplementalCategoryEdits: [.first: .set("Agency")]))
        details.editSupplementalCategorySlot(.first, value: "")
        details.editTemplateRating(nil)
        #expect(!details.creatorDefaultValues.hasStoredValues)
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func checkingAnEmptyLocationRequestsGPSAndNeverClears(_ location: IPTCField) {
        var template = CaptionTemplate()
        let field = MetadataTemplateField.iptc(location)
        for _ in 0..<2 {
            template.setTemplateFieldChecked(true, for: field)
            let checked = MetadataTemplatePreparation(template)
            #expect(checked.requestedGPSFields == [location])
            #expect(checked.patch.iptc[location] == nil)
            template.setTemplateFieldChecked(false, for: field)
            #expect(!MetadataTemplatePreparation(template).hasWork)
        }
        template.editTemplateIPTC(.text("Manual"), for: location)
        template.editTemplateIPTC(.text(""), for: location)
        #expect(!MetadataTemplatePreparation(template).hasWork)
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func uncheckedBatchLocationStaysOffWhenLoadedByIngest(_ location: IPTCField) throws {
        var template = CaptionTemplate()
        template.editTemplateIPTC(.text("Manual"), for: location)
        template.setTemplateFieldChecked(false, for: .iptc(location))
        var saved = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(template))
        let locations = TemplateLocations.extract(from: &saved)
        let rules = IngestMetadataRules(assignment: saved, defaults: .init(), locations: locations)
        #expect(!rules.gpsFields.contains(location))
        #expect(rules.gpsFields.count == 2)
        #expect(rules.preparation.patch.iptc[location] == nil)
        #expect(locations[location].inputText == "Manual")
        var reloaded = locations.storing(in: saved)
        #expect(!TemplateLocations.extract(from: &reloaded).gpsFields.contains(location))
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func legacyExcludedValueOverridesGPSAndCreatorDefaults(_ location: IPTCField) throws {
        var legacy = CaptionTemplate(iptc: [location: .set(.text("Unchecked"))])
        legacy.setApplied(false, for: .iptc(location))
        #expect(legacy.ingestDisabledGPSFields == nil)
        var loaded = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(legacy))
        let defaults = CaptionTemplate(iptc: [location: .set(.text("From defaults"))])
        let locations = TemplateLocations.extract(from: &loaded)
        #expect(locations[location] == .unchanged("Unchecked"))
        let rules = IngestMetadataRules(assignment: loaded, defaults: defaults, locations: locations)
        #expect(!rules.gpsFields.contains(location))
        #expect(rules.preparation.patch.iptc[location] == nil)
        let untouched = IngestMetadataRules(assignment: .init(), defaults: defaults, locations: .init())
        #expect(untouched.preparation.patch.iptc[location] == .set(.text("From defaults")))
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func switchingSourcesPreservesTheInactiveDraftAndOnlyWritesTheActiveRule(_ location: IPTCField) throws {
        var batch = CaptionTemplate()
        var ingest = TemplateLocations()
        let actions: [LocationFieldState.Edit] = [
            .text("  Manual  "), .automatic(true), .text(""), .automatic(false),
            .include(false), .include(true), .text(""), .clear, .include(false), .include(true)
        ]
        for action in actions {
            batch.editLocation(location, action)
            ingest.update(location, action)
            batch = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(batch))
            #expect(batch.locationState(for: location) == ingest[location])
            let prepared = MetadataTemplatePreparation(batch)
            #expect(prepared.requestedGPSFields == ingest.requestedGPS)
            #expect(prepared.patch.iptc[location] == ingest.templatePatch(style: nil).iptc[location])
        }
        #expect(batch.requestedGPSFields == [location])
        #expect(batch.xmpPatch.iptc[location] == nil)
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func uncheckingBatchClearDoesNotRestoreGPS(_ location: IPTCField) throws {
        var template = CaptionTemplate()
        let field = MetadataTemplateField.iptc(location)
        template.setBatchRule(.useGPS, for: field)
        #expect(MetadataTemplatePreparation(template).requestedGPSFields == [location])

        template.setBatchRule(.clear, for: field)
        let cleared = MetadataTemplatePreparation(template)
        #expect(cleared.patch.iptc[location] == .clear)
        #expect(cleared.requestedGPSFields.isEmpty)

        template.setTemplateFieldChecked(false, for: field)
        #expect(!MetadataTemplatePreparation(template).hasWork)
        let data = try JSONEncoder().encode(template)
        let reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        let result = MetadataTemplatePreparation(reopened)
        #expect(result.patch.iptc[location] == nil)
        #expect(result.requestedGPSFields.isEmpty)
        #expect(!result.needsPlace)
    }

    @Test(arguments: [IPTCField.city, .stateOrProvince, .country])
    func keepingIncomingRetiresBatchGPSUntilExplicitlyRequested(_ location: IPTCField) throws {
        var template = CaptionTemplate()
        let field = MetadataTemplateField.iptc(location)
        template.setBatchRule(.useGPS, for: field)
        template.setBatchRule(.keepIncoming, for: field)
        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        let kept = MetadataTemplatePreparation(reopened)
        #expect(reopened.ingestRequestedGPSFields?.contains(location) != true)
        #expect(kept.preservedFields == [location])
        #expect(kept.requestedGPSFields.isEmpty)
        #expect(kept.patch.iptc[location] == nil)

        reopened.setBatchRule(.useAssignmentValue, for: field)
        let assignment = MetadataTemplatePreparation(reopened)
        #expect(assignment.preservedFields.isEmpty)
        #expect(!assignment.hasWork)
        reopened.setBatchRule(.useGPS, for: field)
        #expect(MetadataTemplatePreparation(reopened).requestedGPSFields == [location])
    }

    @Test func removingBatchFieldsExcludesValuesClearsAndGPSFromTheWrite() {
        var template = CaptionTemplate(caption: "Keep this caption", headline: "Remove")
        template.setTemplateFieldChecked(true, for: .common(.credit))
        template.editLocation(.city, .automatic(true))
        template.keepIncomingInIngest(true, for: .iptc(.country))
        #expect(template.interchangePatch.credit == .clear)
        #expect(template.xmpPatch.credit == .set(""))
        #expect(template.requestedGPSFields == [.city])
        for field in [MetadataTemplateField.common(.headline), .common(.credit), .iptc(.city), .iptc(.country)] {
            template.removeBatchField(field)
        }
        let result = MetadataTemplatePreparation(template)
        #expect(result.patch.headline == .unchanged)
        #expect(result.patch.credit == .unchanged)
        #expect(result.patch.caption == .set("Keep this caption"))
        #expect(result.requestedGPSFields.isEmpty)
        #expect(result.preservedFields.isEmpty)
        #expect(template.headline.isEmpty)
    }

    @Test func namedTemplateOrderCanBeImportedWithoutChangingTheTemplate() {
        let caption = CaptionTemplate(caption: "Assignment")
        let editor = CaptionTemplateEditSession(saved: caption)
        let order = Array(MetadataLocation.batch.initial.assignment.reversed())
        let preset = CaptionTemplatePreset(id: UUID(), name: "Order", template: editor.saved,
                                           ingestLayout: .init(assignment: order, savedDefaults: []))
        var ingest = IngestOptions()
        ingest.load(preset, choice: .named(preset.id))
        #expect(ingest.metadataLayout == nil)
        var draft = MetadataLayoutDraft(location: .ingest, layouts: [.ingest: MetadataLocation.ingest.initial])
        draft.copy(from: preset.ingestLayout!)
        #expect(draft.current.assignment == order)
        draft.undo()
        #expect(draft.current == MetadataLocation.ingest.initial)
        #expect(!editor.hasChanges)
        #expect(ingest.metadata.xmpPatch == caption.xmpPatch)
    }

    @Test func simplifiedCheckboxStartsOffAndPermitsAnExplicitBlankClear() {
        let headline = MetadataTemplateField.common(.headline)
        var template = CaptionTemplate()
        #expect(template.appliedFields.isEmpty)
        template.editTemplateText(" ", for: .headline)
        #expect(template.xmpPatch.headline == .unchanged)

        template.setTemplateFieldChecked(true, for: headline)
        #expect(template.isApplied(headline))
        #expect(template.interchangePatch.headline == .clear)
        template.editTemplateText("Morning edition", for: .headline)
        #expect(template.xmpPatch.headline == .set("Morning edition"))
        template.editTemplateText("", for: .headline)
        #expect(template.interchangePatch.headline == .clear)

        template.setTemplateFieldChecked(false, for: headline)
        template.editTemplateText("Keep for later", for: .headline)
        #expect(template.xmpPatch.headline == .unchanged)
        #expect(template.headline == "Keep for later")
        template.setTemplateFieldChecked(true, for: headline)
        #expect(template.xmpPatch.headline == .set("Keep for later"))
    }

    @Test func simplifiedEditsReplaceLegacyAppendAndClearingStructuredInputStaysChecked() throws {
        let records = IPTCValue.records([IPTCRecord(fields: [.licensorName: .text("Desk")])])
        let patch = XMPPatch(caption: .set("From a template"), captionPlacement: .prefix,
                             iptcAppends: [.licensors: records], dateCreatedSource: .captureTime)
        var template = try CaptionTemplate(importing: patch)
        let field = MetadataTemplateField.iptc(.licensors)
        #expect(template.interchangePatch == patch)
        template.setTemplateFieldChecked(false, for: field)
        template.setTemplateFieldChecked(true, for: field)
        #expect(template.interchangePatch == patch)

        template.editTemplateText("Revised", for: .caption)
        template.editTemplateIPTC(records, for: .licensors)
        #expect(template.xmpPatch.captionPlacement == nil)
        #expect(template.xmpPatch.iptcAppends.isEmpty)
        #expect(template.xmpPatch.iptc[.licensors] == .set(records))
        template.editTemplateIPTC(.records([]), for: .licensors)
        #expect(template.isApplied(field))
        #expect(template.xmpPatch.iptc[.licensors] == .clear)
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)
    }

    @Test func simplifiedKeywordAppendPreferencesSurviveCheckedBlanksAndSave() throws {
        let flat = MetadataTemplateField.common(.keywords)
        let hierarchy = MetadataTemplateField.iptc(.hierarchicalKeywords)
        var template = CaptionTemplate(appendKeywords: true)
        template.setTemplateKeywordAppend(false, for: flat)
        template.setTemplateKeywordAppend(true, for: hierarchy)
        #expect(template.xmpPatch == XMPPatch())
        template.editTemplateKeywords(["Cambridge, MA"])
        template.editTemplateIPTC(.list(["Places|Cambridge"]), for: .hierarchicalKeywords)
        #expect(template.xmpPatch.keywords == .replace(["Cambridge", "MA"]))
        #expect(template.xmpPatch.iptcAppends[.hierarchicalKeywords] == .list(["Places|Cambridge"]))
        template.editTemplateKeywords([])
        template.editTemplateIPTC(.list([]), for: .hierarchicalKeywords)
        #expect(template.interchangePatch.keywords == .clear)
        #expect(template.interchangePatch.iptc[.hierarchicalKeywords] == .clear)

        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        #expect(!reopened.templateKeywordAppends(flat))
        #expect(reopened.templateKeywordAppends(hierarchy))
        reopened.setTemplateKeywordAppend(true, for: flat)
        #expect(reopened.interchangePatch.keywords == .clear)
        reopened.editTemplateKeywords(["Cambridge, MA"])
        reopened.editTemplateIPTC(.list(["Places|Cambridge"]), for: .hierarchicalKeywords)
        #expect(reopened.xmpPatch.keywords == .append(["Cambridge", "MA"]))
        #expect(reopened.xmpPatch.iptcAppends[.hierarchicalKeywords] == .list(["Places|Cambridge"]))
    }

    @Test func simplifiedCheckedBlankMarksClearWithoutGivingTheRatingPickerASelection() throws {
        var template = CaptionTemplate()
        template.setTemplateFieldChecked(true, for: .rating)
        template.setTemplateFieldChecked(true, for: .xmpLabel)
        #expect(template.rating == nil)
        #expect(template.xmpPatch.rating == .set(0))
        #expect(template.xmpPatch.label == .clear)
        template.editTemplateRating(4)
        template.editTemplateXMPLabel("Desk")
        #expect(template.xmpPatch.rating == .set(4))
        #expect(template.xmpPatch.label == .set("Desk"))
        template.editTemplateRating(nil)
        template.editTemplateXMPLabel("")

        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        #expect(reopened.rating == nil)
        #expect(reopened.xmpPatch.rating == .set(0))
        #expect(reopened.xmpPatch.label == .clear)
        reopened.setTemplateFieldChecked(false, for: .rating)
        reopened.setTemplateFieldChecked(false, for: .xmpLabel)
        #expect(reopened.xmpPatch == XMPPatch())
    }

    @Test func simplifiedFixedDateStaysInModeThroughCheckedBlankAndSave() throws {
        let field = MetadataTemplateField.iptc(.dateCreated)
        var template = CaptionTemplate()
        template.chooseExtendedAction(.fixedDay, for: .dateCreated)
        #expect(!template.isApplied(field))
        template.editTemplateIPTC(.text("2026-11-26"), for: .dateCreated)
        #expect(template.xmpPatch.dateCreatedSource == .fixedDay("2026-11-26"))
        template.editTemplateIPTC(.text(""), for: .dateCreated)
        #expect(template.iptcAction(for: .dateCreated) == .fixedDay)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        #expect(template.xmpPatch.iptc[.dateCreated] == .clear)
        #expect(template.validationError == nil)

        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        #expect(reopened.xmpPatch.iptc[.dateCreated] == .clear)
        reopened.editTemplateIPTC(.text("2026-11-27"), for: .dateCreated)
        #expect(reopened.xmpPatch.iptc[.dateCreated] == nil)
        #expect(reopened.xmpPatch.dateCreatedSource == .fixedDay("2026-11-27"))
    }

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
        template.editText(" Cambridge, MA, ", for: .keywords)
        #expect(template.keywords == ["Cambridge", "MA"])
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

    @Test func emptyLegacyLeaveAsIsFieldsApplyOnFirstMeaningfulEdit() throws {
        var template = CaptionTemplate(caption: "Kept for future use")
        template.setAction(.leaveAsIs, for: .caption)
        template.setAction(.leaveAsIs, for: .headline)
        template.setAction(.leaveAsIs, for: .keywords)
        let data = try JSONEncoder().encode(template)
        template = try JSONDecoder().decode(CaptionTemplate.self, from: data)

        template.editText("Revised but still unchecked", for: .caption)
        template.editText(" ", for: .headline)
        #expect(template.appliedFields.isEmpty)

        template.editText("Morning edition", for: .headline)
        template.editKeywords(["Cambridge, MA"])
        #expect(template.xmpPatch.caption == .unchanged)
        #expect(template.xmpPatch.headline == .set("Morning edition"))
        #expect(template.xmpPatch.keywords == .append(["Cambridge", "MA"]))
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

    @Test func selectingClearKeepsExtendedDraftValuesThroughNativeCoding() throws {
        let title = IPTCValue.text("Press day")
        let licensors = IPTCValue.records([IPTCRecord(fields: [.licensorName: .text("Sample Licensing")])])
        let day = IPTCValue.text("2026-11-2")
        var template = CaptionTemplate()
        template.editExtendedValue(title, for: .objectTitle)
        template.chooseExtendedAction(.append, for: .licensors)
        template.editExtendedValue(licensors, for: .licensors)
        template.chooseExtendedAction(.fixedDay, for: .dateCreated)
        template.editExtendedValue(day, for: .dateCreated)
        for field in [IPTCField.objectTitle, .licensors, .dateCreated] {
            template.chooseExtendedAction(.clear, for: field)
            #expect(template.xmpPatch.iptc[field] == .clear)
        }
        #expect(template.xmpPatch.iptcAppends.isEmpty)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        #expect(template.validationError == nil)
        template.setApplied(false, for: .iptc(.objectTitle))

        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        reopened.chooseExtendedAction(.set, for: .objectTitle)
        reopened.chooseExtendedAction(.append, for: .licensors)
        reopened.chooseExtendedAction(.fixedDay, for: .dateCreated)
        #expect(reopened.iptcValue(for: .objectTitle) == title)
        #expect(reopened.xmpPatch.iptc[.objectTitle] == nil)
        #expect(reopened.xmpPatch.iptcAppends[.licensors] == licensors)
        #expect(reopened.iptcValue(for: .dateCreated) == day)
        #expect(reopened.validationError == .invalidFixedDay)
    }

    @Test func dynamicDateModePreservesAnExplicitUncheckedState() {
        let dateField = MetadataTemplateField.iptc(.dateCreated)
        var template = CaptionTemplate()
        template.setApplied(false, for: dateField)
        template.chooseExtendedAction(.today, for: .dateCreated)
        #expect(template.iptcAction(for: .dateCreated) == .today)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        template.chooseExtendedAction(.captureTime, for: .dateCreated)
        #expect(template.iptcAction(for: .dateCreated) == .captureTime)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        template.setApplied(true, for: dateField)
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)
        template.setApplied(false, for: dateField)
        template.chooseExtendedAction(.clear, for: .dateCreated)
        #expect(template.xmpPatch.iptc[.dateCreated] == .clear)
    }

    @Test func literalDateCreatedBecomesTheCalendarDayWhenRestoredAsFixedDate() {
        var template = CaptionTemplate()
        template.editExtendedValue(.text("2026-11-26T23:00:00-05:00"), for: .dateCreated)
        var directConversion = template
        directConversion.chooseExtendedAction(.fixedDay, for: .dateCreated)

        template.chooseExtendedAction(.clear, for: .dateCreated)
        template.chooseExtendedAction(.fixedDay, for: .dateCreated)
        #expect(template.xmpPatch == directConversion.xmpPatch)
        #expect(template.xmpPatch.dateCreatedSource == .fixedDay("2026-11-26"))
        #expect(template.validationError == nil)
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

    @Test func choosingLabelReplacementRestoresThePriorValueAndCheckbox() throws {
        var template = CaptionTemplate()
        template.clearXMPLabel()
        template.chooseXMPLabelReplacement()
        #expect(template.xmpPatch.label == .unchanged)

        template.editXMPLabel("Needs review")
        template.clearXMPLabel()
        template.clearXMPLabel()
        #expect(template.xmpPatch.label == .clear)
        template.setApplied(false, for: .xmpLabel)

        let data = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: data)
        reopened.chooseXMPLabelReplacement()
        #expect(reopened.xmpLabel == .set("Needs review"))
        #expect(reopened.xmpPatch.label == .unchanged)
        reopened.setApplied(true, for: .xmpLabel)
        #expect(reopened.xmpPatch.label == .set("Needs review"))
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
        layout.place(address, in: .assignment)
        #expect(layout.fields(in: .assignment) == [caption, title, address])
        #expect(layout.section(for: address) == .assignment)
        layout.move(caption, by: -1)
        layout.move(title, by: -1)
        layout.move(address, by: 1)
        #expect(layout.fields(in: .assignment) == [title, caption, address])
        layout.place(address, in: nil)
        layout.move(address, by: -1)
        #expect(layout.section(for: address) == nil)
        #expect(layout.fields(in: .assignment) == [title, caption])
        #expect(template.isApplied(address))
        #expect(template.xmpPatch.iptc[.contactAddress] == .set(.text("123 Sample Street")))

        let data = try JSONEncoder().encode(layout)
        #expect(try JSONDecoder().decode(MetadataTemplateLayout.self, from: data) == layout)
    }
}
