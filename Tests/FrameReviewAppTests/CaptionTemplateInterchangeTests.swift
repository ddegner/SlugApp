import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct CaptionTemplateInterchangeTests {
    @Test func artworkAppendAndExplicitDataMiningSurviveTemplateAndPresetPersistence() throws {
        let artwork = IPTCValue.records([IPTCRecord(fields: [
            .artworkTitle: .text("Original marble"), .artworkDateCreated: .text("2001-02-03")
        ])])
        let mining = IPTCValue.text("http://ns.useplus.org/ldf/vocab/DMI-UNSPECIFIED")
        let patch = XMPPatch(iptc: [.subjectCodes: .clear, .dataMining: .set(mining)],
                             iptcAppends: [.artworkOrObjects: artwork])
        let imported = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(patch)))
        var workspace = SavedWorkspace(template: imported)
        workspace.ingestPresets = [IngestPreset(name: "Artwork", options: IngestOptions(metadata: .job, jobTemplate: imported))]
        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))

        #expect(restored.template.iptcAction(for: .artworkOrObjects) == .append)
        #expect(restored.template.iptcAction(for: .subjectCodes) == .clear)
        #expect(restored.template.iptcAction(for: .dataMining) == .set)
        #expect(restored.template.xmpPatch == patch)
        #expect(restored.ingestPresets?.first?.options.jobTemplate.xmpPatch == patch)
        #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(restored.template.interchangePatch)) == patch)
    }

    @Test func legacyKeywordTextAndExplicitActionsStillDecode() throws {
        let legacy = Data(#"{"caption":"Desk: ","headline":"Keep this draft text","keywordText":" dusk, arts; culture, Montréal ","appendKeywords":true,"creator":"","credit":"","copyright":"","storedActions":{"caption":"Prefix","headline":"Leave As Is"}}"#.utf8)
        let template = try JSONDecoder().decode(CaptionTemplate.self, from: legacy)

        #expect(template.keywords == ["dusk", "arts; culture", "Montréal"])
        #expect(template.xmpPatch.keywords == .append(["dusk", "arts; culture", "Montréal"]))
        #expect(template.xmpPatch.captionPlacement == .prefix)
        #expect(template.headline == "Keep this draft text")
        #expect(template.interchangePatch.headline == .unchanged)
    }

    @Test func importedVariablesKeepTheirTextThroughWorkspaceAndIngestPresetCoding() throws {
        let patch = XMPPatch(caption: .set("At {loc} in {city}"), templateVariableStyle: .photoMechanic)
        let native = try PhotoMechanicTemplate.encode(patch)
        let imported = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(native))
        var workspace = SavedWorkspace(template: imported)
        workspace.ingestPresets = [IngestPreset(name: "Sports", options: IngestOptions(metadata: .job, jobTemplate: imported))]
        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(restored.template.caption == "At {loc} in {city}")
        #expect(restored.template.xmpPatch == patch)
        #expect(restored.ingestPresets?.first?.options.jobTemplate.xmpPatch == patch)
        #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(restored.template.interchangePatch)) == patch)
        #expect(CaptionTemplateSummary(restored.template.xmpPatch).confirmationDetails == [
            "Expand Photo Mechanic variables separately for each frame."
        ])

        var edited = restored.template
        edited.caption = "At {unsupportedVariable}"
        #expect(edited.validationError != nil)
        #expect(!edited.hasContent)
        edited.setAction(.leaveAsIs, for: .caption)
        #expect(edited.validationError == nil)
        #expect(edited.xmpPatch == XMPPatch())
        #expect(CaptionTemplateSummary(edited.xmpPatch).confirmationDetails.isEmpty)

        let literal = CaptionTemplate(caption: "At {loc} in {city}")
        #expect(literal.validationError == nil)
        #expect(literal.xmpPatch == XMPPatch(caption: .set("At {loc} in {city}")))
        #expect(CaptionTemplateSummary(literal.xmpPatch).confirmationDetails.isEmpty)
    }

    @Test func importedKeywordsKeepTheirDraftTextAndSplitOnApplyAndExport() throws {
        let words = ["Washington, D.C.", "arts; culture", " 日本語 ", "two\nlines, one keyword", "D.C."]
        let expected = ["Washington", "D.C.", "arts; culture", " 日本語 ", "two\nlines", "one keyword"]
        let wire = XMPPatch(
            rating: .set(4), caption: .set("\nPhoto desk note"), captionPlacement: .append,
            keywords: .append(words), credit: .clear,
            iptc: [.city: .set(.text("Cambridge, MA")), .altText: .clear],
            iptcAppends: [.hierarchicalKeywords: .list(["Places|Cambridge, MA"])]
        )
        let nativeTemplate = try PhotoMechanicTemplate.encode(wire)
        let imported = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(nativeTemplate))
        let restored = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(imported))

        #expect(restored.keywords == words)
        var expectedExport = wire
        expectedExport.keywords = .append(expected)
        #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(restored.interchangePatch)) == expectedExport)
        #expect(restored.xmpPatch.keywords == .append(expected))
        #expect(restored.xmpPatch.iptc[.city] == .set(.text("Cambridge, MA")))
        #expect(restored.xmpPatch.iptcAppends == wire.iptcAppends)
        #expect(restored.xmpPatch.credit == .set(""))
        #expect(restored.xmpPatch.iptc[.altText] == .clear)

        var disabled = restored
        disabled.setAction(.leaveAsIs, for: .keywords)
        let disabledReloaded = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(disabled))
        #expect(disabledReloaded.keywords == words)
        #expect(disabledReloaded.interchangePatch.keywords == .unchanged)
    }

    @Test func importPreservesClearDistinctFromLeavingAFieldAndBlankReplace() throws {
        let wire = XMPPatch(caption: .clear, headline: .set(""), keywords: .clear, copyright: .clear)
        let imported = try CaptionTemplate(importing: wire)

        #expect(imported.interchangePatch == wire)
        #expect(imported.action(for: .caption) == .clear)
        #expect(imported.action(for: .headline) == .replace)
        #expect(imported.action(for: .keywords) == .clear)
        #expect(imported.action(for: .credit) == .leaveAsIs)
        #expect(imported.xmpPatch.caption == .set(""))
        #expect(imported.xmpPatch.keywords == .replace([]))
        #expect(imported.xmpPatch.copyright == .set(""))

        var updated = imported
        updated.setKeywords(["Cambridge, MA"])
        updated.setAction(.replace, for: .keywords)
        #expect(updated.interchangePatch.keywords == .replace(["Cambridge", "MA"]))
        updated.setKeywords([])
        #expect(updated.interchangePatch.keywords == .replace([]))
    }

    @Test func detailsKeywordTextSplitsCommasAndRoundTripsExistingLiteralValues() {
        let original = ["Washington, D.C.", "two\nlines", #"a "quoted" \ term"#, " 日本語 ", ""]
        let display = FlatKeywordInput.editorText(original)
        #expect(display.hasPrefix(#""Washington, D.C.", "#))
        #expect(FlatKeywordInput.parseEditorText(display) == original)
        #expect(FlatKeywordInput.parseEditorText(display + ", Cambridge, MA") == original + ["Cambridge", "MA"])
        #expect(FlatKeywordInput.parseEditorText(" Cambridge, MA,\r\n two\nlines, , Arts；Culture，News,")
                == ["Cambridge", "MA", "two\nlines", "Arts；Culture，News"])
        #expect(FlatKeywordInput.parseEditorText(", , ") == [])
        #expect(FlatKeywordInput.parseEditorText("Cambridge, ") == ["Cambridge"])
        #expect(FlatKeywordInput.parseEditorText(#"Cambridge, "unfinished, term"#) == nil)
    }

    @Test func importingAnOperationTheEditorCannotRepresentFails() {
        for unsupported in [
            XMPPatch(rating: .clear), XMPPatch(rating: .set(-1)), XMPPatch(captionPlacement: .prefix),
            XMPPatch(caption: .set(""), captionPlacement: .append), XMPPatch(keywords: .append([])),
            XMPPatch(keywords: .replace(["", "entry"]))
        ] {
            #expect(throws: (any Error).self) { try CaptionTemplate(importing: unsupported) }
        }
    }

    @Test func captureTimeOnlyAppearsForDateCreatedAndTransitionsToOtherActions() throws {
        let field = IPTCField.dateCreated
        #expect(IPTCTemplateAction.choices(for: field) == [.leaveAsIs, .set, .fixedDay, .today, .captureTime, .clear])
        #expect(IPTCField.allCases.filter { IPTCTemplateAction.choices(for: $0).contains(.captureTime) } == [field])
        var template = CaptionTemplate()
        template.setIPTCAction(.captureTime, for: .city)
        #expect(!template.hasContent)

        let literal = IPTCValue.text("2027-01-02T03:04:05-05:00")
        template.editIPTC(field, value: literal)
        #expect(template.iptcAction(for: field) == .set)
        #expect(template.xmpPatch.iptc[field] == .set(literal))

        template.setIPTCAction(.captureTime, for: field)
        #expect(template.iptcAction(for: field) == .captureTime)
        #expect(template.iptcValue(for: field) == nil)
        #expect(template.xmpPatch == XMPPatch(dateCreatedSource: .captureTime))
        #expect(template.hasContent)
        template.editIPTC(.city, value: .text("Boston"))
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)
        template.setIPTCAction(.leaveAsIs, for: .city)
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)

        template.setIPTCAction(.set, for: field)
        #expect(template.iptcAction(for: field) == .set)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        template.editIPTC(field, value: literal)
        #expect(template.xmpPatch.iptc[field] == .set(literal))

        template.setIPTCAction(.captureTime, for: field)
        template.setIPTCAction(.clear, for: field)
        #expect(template.xmpPatch.iptc[field] == .clear)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        template.setIPTCAction(.captureTime, for: field)
        template.setIPTCAction(.leaveAsIs, for: field)
        #expect(template.xmpPatch == XMPPatch())
        #expect(throws: (any Error).self) {
            try CaptionTemplate(importing: XMPPatch(iptc: [field: .clear], dateCreatedSource: .captureTime))
        }
    }

    @Test func fixedDateValidatesTheLiteralDayAndTransitionsToOtherActions() throws {
        let field = IPTCField.dateCreated
        #expect(IPTCField.allCases.filter { IPTCTemplateAction.choices(for: $0).contains(.fixedDay) } == [field])
        var template = CaptionTemplate()
        template.setIPTCAction(.fixedDay, for: .city)
        #expect(!template.hasContent)
        template.setIPTCAction(.fixedDay, for: field)
        #expect(template.iptcAction(for: field) == .fixedDay)
        #expect(template.validationError == .invalidFixedDay)
        #expect(!template.hasContent)

        template.editIPTC(field, value: .text("2027-02-29"))
        template.setIPTCAction(.fixedDay, for: field)
        #expect(template.iptcValue(for: field) == .text("2027-02-29"))
        #expect(template.validationError == .invalidFixedDay)
        #expect(throws: CaptionTemplate.ValidationError.invalidFixedDay) {
            try CaptionTemplate(importing: template.interchangePatch)
        }

        template.editIPTC(field, value: .text("2028-02-29"))
        #expect(template.hasContent)
        #expect(template.validationError == nil)
        #expect(template.xmpPatch == XMPPatch(dateCreatedSource: .fixedDay("2028-02-29")))
        template.editIPTC(.city, value: .text("Cambridge"))
        #expect(template.xmpPatch.dateCreatedSource == .fixedDay("2028-02-29"))

        template.setIPTCAction(.set, for: field)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        #expect(template.xmpPatch.iptc[field] == .set(.text("2028-02-29")))
        template.editIPTC(field, value: .text("2027-04-05T14:03:17-05:00"))
        template.setIPTCAction(.fixedDay, for: field)
        #expect(template.xmpPatch.dateCreatedSource == .fixedDay("2027-04-05"))
        #expect(template.xmpPatch.iptc[field] == nil)
        template.setIPTCAction(.captureTime, for: field)
        #expect(template.xmpPatch.dateCreatedSource == .captureTime)
        template.setIPTCAction(.clear, for: field)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        #expect(template.xmpPatch.iptc[field] == .clear)
    }

    @Test func fixedDateInterchangePersistsThroughWorkspaceAndIngestPreset() throws {
        let day = "2032-02-29"
        let patch = XMPPatch(dateCreatedSource: .fixedDay(day))
        let native = try PhotoMechanicTemplate.encode(patch)
        let template = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(native))
        #expect(template.iptcAction(for: .dateCreated) == .fixedDay)
        #expect(template.iptcValue(for: .dateCreated) == .text(day))
        #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(template.interchangePatch)) == patch)

        var workspace = SavedWorkspace(template: template)
        workspace.ingestPresets = [IngestPreset(name: "Assignment day", options: IngestOptions(metadata: .job, jobTemplate: template))]
        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(restored.template.xmpPatch == patch)
        #expect(restored.ingestPresets?.first?.options.jobTemplate.xmpPatch == patch)
        let summary = CaptionTemplateSummary(restored.template.xmpPatch)
        #expect(restored.template.appliedFields == [.iptc(.dateCreated)])
        #expect(summary.confirmationDetails == [
            "Set the Date Created day to \(day) and keep each frame’s available time of day."
        ])
    }

    @Test func todayStaysDynamicInWorkspaceAndIngestPresets() throws {
        let field = IPTCField.dateCreated
        #expect(IPTCField.allCases.filter { IPTCTemplateAction.choices(for: $0).contains(.today) } == [field])
        var template = CaptionTemplate()
        template.setIPTCAction(.today, for: .city)
        #expect(!template.hasContent)
        template.editIPTC(field, value: .text("2027-01-02T03:04:05-05:00"))
        template.setIPTCAction(.today, for: field)
        let patch = XMPPatch(dateCreatedSource: .today)
        #expect(template.iptcAction(for: field) == .today)
        #expect(template.iptcValue(for: field) == nil)
        #expect(template.hasContent)
        #expect(template.xmpPatch == patch)
        #expect(try CaptionTemplate(importing: patch) == template)

        var workspace = SavedWorkspace(template: template)
        workspace.ingestPresets = [IngestPreset(name: "Same-day ingest", options: IngestOptions(metadata: .job, jobTemplate: template))]
        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(restored.template.xmpPatch == patch)
        #expect(restored.ingestPresets?.first?.options.jobTemplate.xmpPatch == patch)
        let summary = CaptionTemplateSummary(restored.template.xmpPatch)
        #expect(restored.template.appliedFields == [.iptc(.dateCreated)])
        #expect(summary.confirmationDetails == [
            "Use today’s local date for Date Created and keep each frame’s available time of day."
        ])

        template.setIPTCAction(.clear, for: field)
        #expect(template.xmpPatch.dateCreatedSource == nil)
        #expect(template.xmpPatch.iptc[field] == .clear)
    }

    @Test func captureTimeInterchangeStaysStagedAndSurvivesWorkspaceAndIngestPresetCoding() throws {
        let patch = XMPPatch(dateCreatedSource: .captureTime)
        let incoming = try PhotoMechanicTemplate.encode(patch)
        let imported = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(incoming))
        var session = CaptionTemplateEditSession(saved: CaptionTemplate(caption: "Saved before import"))
        session.draft = imported
        #expect(session.hasChanges)
        #expect(session.saved.caption == "Saved before import")
        #expect(session.draft.iptcAction(for: .dateCreated) == .captureTime)
        #expect(try PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(session.draft.interchangePatch)) == patch)

        session.didSave()
        var workspace = SavedWorkspace(template: session.saved)
        workspace.ingestPresets = [IngestPreset(name: "Camera date", options: IngestOptions(metadata: .job, jobTemplate: imported))]
        let reopened = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(reopened.template.xmpPatch == patch)
        #expect(reopened.ingestPresets?.first?.options.jobTemplate.xmpPatch == patch)
        #expect(reopened.ingestPresets?.first?.options.metadata == .job)

        let summary = CaptionTemplateSummary(reopened.template.xmpPatch)
        #expect(reopened.template.appliedFields == [.iptc(.dateCreated)])
        #expect(summary.clearedFields.isEmpty)
        #expect(summary.confirmationDetails == [
            "Set Date Created from each frame’s capture time. Frames without a capture time keep their Date Created."
        ])
    }

    @Test func advancedAppendDraftKeepsTypedValuesWhenChangingActions() throws {
        let people = ["Jr., Michael", "Person\nwith a line break"]
        var template = CaptionTemplate()

        #expect(IPTCTemplateAction.choices(for: .captionWriter).contains(.append))
        #expect(IPTCTemplateAction.choices(for: .personsShown).contains(.append))
        #expect(!IPTCTemplateAction.choices(for: .locationsShown).contains(.append))
        template.setIPTCAction(.append, for: .personsShown)
        #expect(template.iptcAction(for: .personsShown) == .append)
        #expect(!template.hasContent)
        template.setIPTCAction(.append, for: .captionWriter)
        template.editIPTC(.captionWriter, value: .text(" \n"))
        #expect(!template.hasContent)

        template.editIPTC(.personsShown, value: .list(people + [""]))
        #expect(template.iptcValue(for: .personsShown) == .list(people + [""]))
        #expect(template.xmpPatch.iptcAppends == [.personsShown: .list(people)])
        #expect(template.xmpPatch.iptc[.personsShown] == nil)
        template.setIPTCAction(.set, for: .personsShown)
        #expect(template.iptcValue(for: .personsShown) == .list(people + [""]))
        #expect(template.xmpPatch.iptcAppends.isEmpty)
        #expect(template.xmpPatch.iptc[.personsShown] == .set(.list(people)))
        template.setIPTCAction(.append, for: .personsShown)
        #expect(template.interchangePatch.iptcAppends == [.personsShown: .list(people)])
        template.setIPTCAction(.clear, for: .personsShown)
        #expect(template.interchangePatch.iptcAppends.isEmpty)
        #expect(template.interchangePatch.iptc[.personsShown] == .clear)
    }

    @Test func advancedAppendImportAndWorkspaceSavePreserveDifferentValueKinds() throws {
        let locations = [IPTCRecord(fields: [.locationCity: .text("Boston")])]
        let wire = XMPPatch(
            iptc: [.locationsShown: .set(.records(locations))],
            iptcAppends: [
                .captionWriter: .text("Jr., Sam; Editor Two"),
                .personsShown: .list(["Person, with comma", "Person\nwith line break"])
            ]
        )
        let imported = try CaptionTemplate(importing: wire)
        let saved = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(imported))

        #expect(saved.interchangePatch == wire)
        #expect(saved.xmpPatch == wire)
        #expect(saved.iptcAction(for: .captionWriter) == .append)
        #expect(saved.iptcAction(for: .personsShown) == .append)
        #expect(saved.iptcValue(for: .locationsShown) == .records(locations))
        #expect(throws: (any Error).self) {
            try CaptionTemplate(importing: XMPPatch(iptcAppends: [.captionWriter: .list(["Wrong type"])]))
        }
    }

    @Test func creatorIdentityAppendSurvivesSavingWorkspaceAndIngestPreset() throws {
        let identities = ["https://example.test/creators/b", "https://example.test/creators/a"]
        let wire = XMPPatch(iptcAppends: [.creatorIdentity: .list(identities)])
        let imported = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(wire)))
        var workspace = SavedWorkspace(template: imported)
        workspace.ingestPresets = [IngestPreset(name: "Creators", options: IngestOptions(metadata: .job, jobTemplate: imported))]
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(saved.template.appliedFields == [.iptc(.creatorIdentity)])
        #expect(saved.template.iptcAction(for: .creatorIdentity) == .append)
        #expect(saved.template.iptcValue(for: .creatorIdentity) == .list(identities))
        #expect(saved.template.interchangePatch == wire)
        #expect(saved.ingestPresets?.first?.options.jobTemplate.xmpPatch == wire)
    }

    @Test func supplementalCategorySlotsStayPositionalInWorkspaceAndIngestPreset() throws {
        let field = MetadataTemplateField.iptc(.supplementalCategories)
        let edits: [SupplementalCategorySlot: XMPChange<String>] = [.first: .clear, .third: .set("Desk")]
        let wire = XMPPatch(supplementalCategoryEdits: edits)
        let imported = try CaptionTemplate(importing: wire)
        var workspace = SavedWorkspace(template: imported)
        workspace.ingestPresets = [IngestPreset(name: "Positioned", options: IngestOptions(metadata: .job, jobTemplate: imported))]
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(saved.template.appliedFields == [field])
        #expect(saved.template.iptcAction(for: .supplementalCategories) == .slots)
        #expect(saved.template.iptcValue(for: .supplementalCategories) == nil)
        #expect(!saved.template.isExplicitClear(field))
        #expect(saved.template.supplementalCategoryEdits == edits)
        #expect(saved.template.interchangePatch == wire)
        #expect(saved.template.xmpPatch == wire)
        #expect(saved.ingestPresets?.first?.options.jobTemplate.xmpPatch == wire)

        #expect(throws: (any Error).self) {
            try CaptionTemplate(importing: XMPPatch(
                iptc: [.supplementalCategories: .clear], supplementalCategoryEdits: edits
            ))
        }
        #expect(throws: (any Error).self) {
            try CaptionTemplate(importing: XMPPatch(supplementalCategoryEdits: [.second: .set("  ")]))
        }
    }

    @Test func supplementalCategorySlotSelectionKeepsDormantTextAndOtherPositions() throws {
        let field = MetadataTemplateField.iptc(.supplementalCategories)
        let edits: [SupplementalCategorySlot: XMPChange<String>] = [.first: .clear, .third: .set("Desk")]
        let original = try CaptionTemplate(importing: XMPPatch(supplementalCategoryEdits: edits))
        var template = original

        template.setSupplementalCategorySlotChecked(false, for: .third)
        #expect(!template.isSupplementalCategorySlotChecked(.third))
        #expect(template.supplementalCategoryEdits == edits)
        #expect(template.interchangePatch.supplementalCategoryEdits == [.first: .clear])
        template.setSupplementalCategorySlotChecked(true, for: .third)
        #expect(template == original)

        template.setSupplementalCategorySlotChecked(false, for: .third)
        template.editSupplementalCategorySlot(.third, value: "City Desk")
        template.setTemplateFieldChecked(false, for: field)
        #expect(!template.hasContent)
        #expect(template.hasStoredValues)
        let bytes = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: bytes)
        reopened.setTemplateFieldChecked(true, for: field)
        #expect(reopened.xmpPatch.supplementalCategoryEdits == [.first: .clear])
        #expect(reopened.supplementalCategoryEdits == [.first: .clear, .third: .set("City Desk")])

        reopened.setSupplementalCategorySlotChecked(true, for: .third)
        reopened.setSupplementalCategorySlotChecked(true, for: .second)
        reopened.editSupplementalCategorySlot(.second, value: "Weather")
        #expect(reopened.xmpPatch.supplementalCategoryEdits == [.first: .clear, .second: .set("Weather"), .third: .set("City Desk")])
        reopened.editSupplementalCategorySlot(.second, value: "")
        #expect(reopened.xmpPatch.supplementalCategoryEdits == [.first: .clear, .second: .clear, .third: .set("City Desk")])
    }

    @Test func checkingASlotAfterFieldSuspensionAppliesOnlyThatPosition() throws {
        let field = MetadataTemplateField.iptc(.supplementalCategories)
        let original: [SupplementalCategorySlot: XMPChange<String>] = [
            .first: .set("Desk"), .third: .clear
        ]
        var template = try CaptionTemplate(importing: XMPPatch(supplementalCategoryEdits: original))
        template.setTemplateFieldChecked(false, for: field)
        #expect(!template.isApplied(field))
        #expect(!template.isSupplementalCategorySlotChecked(.first))
        #expect(!template.isSupplementalCategorySlotChecked(.third))
        #expect(template.supplementalCategoryEdits == original)

        template.setSupplementalCategorySlotChecked(true, for: .first)
        #expect(template.isApplied(field))
        #expect(template.isSupplementalCategorySlotChecked(.first))
        #expect(!template.isSupplementalCategorySlotChecked(.third))
        #expect(template.supplementalCategoryEdits == original)
        #expect(template.xmpPatch.supplementalCategoryEdits == [.first: .set("Desk")])

        template.setSupplementalCategorySlotChecked(true, for: .third)
        #expect(template.xmpPatch.supplementalCategoryEdits == original)
    }

    @Test func switchingSupplementalCategoryEditorsLeavesBothModesUnarmed() throws {
        let iptc = IPTCField.supplementalCategories
        let field = MetadataTemplateField.iptc(iptc)
        let wholeList: IPTCValue = .list(["Fourth", "Other Desk"])
        var template = CaptionTemplate(iptc: [iptc: .set(wholeList)])
        #expect(template.iptcAction(for: iptc) == .set)
        #expect(template.isApplied(field))
        template.setSupplementalCategorySlotMode(true)
        #expect(template.iptcAction(for: iptc) == .slots)
        #expect(!template.canApply(field))
        template.setTemplateFieldChecked(true, for: field)
        #expect(template.xmpPatch == XMPPatch())

        template.editSupplementalCategorySlot(.third, value: "Third")
        #expect(!template.isSupplementalCategorySlotChecked(.third))
        template.setSupplementalCategorySlotChecked(true, for: .third)
        #expect(template.xmpPatch == XMPPatch(supplementalCategoryEdits: [.third: .set("Third")]))
        template.setSupplementalCategorySlotMode(false)
        #expect(template.iptcAction(for: iptc) == .set)
        #expect(template.iptcValue(for: iptc) == wholeList)
        #expect(template.interchangePatch == XMPPatch())

        let saved = try JSONEncoder().encode(template)
        var reopened = try JSONDecoder().decode(CaptionTemplate.self, from: saved)
        reopened.setTemplateFieldChecked(true, for: field)
        #expect(reopened.xmpPatch == XMPPatch(iptc: [iptc: .set(wholeList)]))
        reopened.setSupplementalCategorySlotMode(true)
        #expect(reopened.xmpPatch == XMPPatch())
        #expect(reopened.supplementalCategoryEdits == [.third: .set("Third")])
        reopened.setSupplementalCategorySlotChecked(true, for: .third)
        #expect(reopened.interchangePatch == XMPPatch(supplementalCategoryEdits: [.third: .set("Third")]))
    }

    @Test func switchingFromImportedSlotClearRequiresAnExplicitWholeListClear() throws {
        let iptc = IPTCField.supplementalCategories
        let field = MetadataTemplateField.iptc(iptc)
        var template = try CaptionTemplate(importing: XMPPatch(supplementalCategoryEdits: [.second: .clear]))
        template.setSupplementalCategorySlotMode(false)
        #expect(!template.isApplied(field))
        #expect(!template.isExplicitClear(field))
        #expect(template.xmpPatch == XMPPatch())

        template.setTemplateFieldChecked(true, for: field)
        #expect(template.isExplicitClear(field))
        #expect(template.xmpPatch == XMPPatch(iptc: [iptc: .clear]))
        template.setSupplementalCategorySlotMode(true)
        #expect(template.xmpPatch == XMPPatch())
        #expect(template.supplementalCategoryEdits == [.second: .clear])
    }

    @Test func supplementalCategorySlotModeDoesNotProjectIntoWholeListEdits() throws {
        let field = IPTCField.supplementalCategories
        let edits: [SupplementalCategorySlot: XMPChange<String>] = [.second: .set("City Desk")]
        var template = try CaptionTemplate(importing: XMPPatch(supplementalCategoryEdits: edits))
        template.editTemplateIPTC(.list(["Independent", "Whole List"]), for: field)
        #expect(template.iptcAction(for: field) == .set)
        #expect(template.supplementalCategoryEdits.isEmpty)
        #expect(template.xmpPatch == XMPPatch(iptc: [field: .set(.list(["Independent", "Whole List"]))]))
        #expect(template.interchangePatch.supplementalCategoryEdits.isEmpty)

        template.editSupplementalCategorySlot(.third, value: "Third")
        #expect(template.iptcAction(for: field) == .slots)
        #expect(template.xmpPatch == XMPPatch(supplementalCategoryEdits: [.third: .set("Third")]))
        template.chooseExtendedAction(.clear, for: field)
        #expect(template.xmpPatch == XMPPatch(iptc: [field: .clear]))
        #expect(template.supplementalCategoryEdits.isEmpty)
    }

    @Test func licensorAppendImportsAndPersistsOrderedRecords() throws {
        let records = [
            IPTCRecord(fields: [.licensorID: .text("ZYX-20"), .licensorWebsite: .text("https://example.org/license")]),
            IPTCRecord(fields: [.licensorID: .text("ABC-10"), .licensorName: .text("Archive, Inc.")])
        ]
        let wire = XMPPatch(iptcAppends: [.licensors: .records(records)])
        let imported = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(PhotoMechanicTemplate.encode(wire)))
        var workspace = SavedWorkspace(template: imported)
        workspace.ingestPresets = [IngestPreset(name: "Licensors", options: IngestOptions(metadata: .job, jobTemplate: imported))]
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace))
        #expect(saved.template.iptcAction(for: .licensors) == .append)
        #expect(saved.template.iptcValue(for: .licensors) == .records(records))
        #expect(saved.template.interchangePatch == wire)
        #expect(saved.ingestPresets?.first?.options.jobTemplate.xmpPatch == wire)

        let summary = CaptionTemplateSummary(saved.template.xmpPatch)
        #expect(saved.template.appliedFields == [.iptc(.licensors)])
        #expect(summary.clearedFields.isEmpty)
    }

    @Test func licensorAppendCanBecomeSetOrClearWithoutConflictingActions() {
        let field = IPTCField.licensors
        let populated = IPTCRecord(fields: [.licensorID: .text("ABC-10")])
        let placeholder = IPTCRecord(fields: [.licensorName: .text("  ")])
        let typed = IPTCValue.records([populated, placeholder])
        var template = CaptionTemplate()
        #expect(IPTCTemplateAction.choices(for: field) == [.leaveAsIs, .set, .append, .clear])
        template.setIPTCAction(.append, for: field)
        template.editIPTC(field, value: .records([placeholder]))
        #expect(!template.hasContent)
        template.editIPTC(field, value: typed)
        #expect(template.xmpPatch.iptcAppends == [field: .records([populated])])
        #expect(template.iptcValue(for: field) == typed)

        template.setIPTCAction(.set, for: field)
        #expect(template.iptcAction(for: field) == .set)
        #expect(template.iptcValue(for: field) == typed)
        #expect(template.xmpPatch.iptc[field] == .set(.records([populated])))
        #expect(template.xmpPatch.iptcAppends.isEmpty)
        template.setIPTCAction(.append, for: field)
        template.setIPTCAction(.clear, for: field)
        #expect(template.iptcAction(for: field) == .clear)
        #expect(template.interchangePatch.iptc[field] == .clear)
        #expect(template.interchangePatch.iptcAppends.isEmpty)
        let summary = CaptionTemplateSummary(template.xmpPatch)
        #expect(template.appliedFields == [.iptc(field)])
        #expect(summary.confirmationDetails == ["Clear Licensors."])
    }

    @Test func hierarchicalKeywordTemplateActionsKeepNativeApplyIndependentOfFlatKeywords() throws {
        let paths = ["Places|Washington, D.C.", "Subjects|Landscape|Trees"]
        var template = try CaptionTemplate(importing: XMPPatch(iptcAppends: [.hierarchicalKeywords: .list(paths)]))
        #expect(template.iptcAction(for: .hierarchicalKeywords) == .append)
        #expect(template.xmpPatch.iptcAppends == [.hierarchicalKeywords: .list(paths)])
        #expect(template.xmpPatch.keywords == .unchanged)

        template.setIPTCAction(.set, for: .hierarchicalKeywords)
        #expect(template.xmpPatch.iptc[.hierarchicalKeywords] == .set(.list(paths)))
        #expect(template.xmpPatch.iptcAppends.isEmpty)
        #expect(template.xmpPatch.keywords == .unchanged)
        template.setIPTCAction(.clear, for: .hierarchicalKeywords)
        #expect(template.xmpPatch.iptc[.hierarchicalKeywords] == .clear)
        #expect(template.xmpPatch.keywords == .unchanged)

        let flatOnly = try CaptionTemplate(importing: XMPPatch(keywords: .replace(["Trees"])))
        #expect(flatOnly.xmpPatch.keywords == .replace(["Trees"]))
        #expect(flatOnly.xmpPatch.iptc[.hierarchicalKeywords] == nil)
        #expect(flatOnly.xmpPatch.iptcAppends[.hierarchicalKeywords] == nil)
    }

    @Test func portableReviewMarksKeepUnsetValuesSeparateFromLeaveAsIsAndLegacyClear() throws {
        let wire = XMPPatch(rating: .set(4), iptc: [
            .photoMechanicColorClass: .set(.text("0")),
            .photoMechanicTag: .clear
        ])
        var template = try CaptionTemplate(importing: wire)
        template = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(template))
        #expect(template.interchangePatch == wire)
        #expect(template.iptcAction(for: .photoMechanicTag) == .clear)

        template.editIPTC(.photoMechanicTag, value: .text("False"))
        #expect(template.interchangePatch.iptc[.photoMechanicTag] == .set(.text("False")))
        template.setIPTCAction(.leaveAsIs, for: .photoMechanicTag)
        #expect(template.interchangePatch.iptc[.photoMechanicTag] == nil)
        #expect(template.interchangePatch.iptc[.photoMechanicColorClass] == .set(.text("0")))
        #expect(template.interchangePatch.rating == .set(4))
    }

    @Test func applicationSummaryNamesExactMarksAndClears() {
        let patch = XMPPatch(
            rating: .set(0), label: .set("Night desk"), caption: .set(""), headline: .clear,
            keywords: .replace([]), iptc: [
                .photoMechanicColorClass: .set(.text("0")),
                .photoMechanicTag: .set(.text("False")),
                .city: .clear,
                .locationsShown: .set(.records([IPTCRecord()])),
                .rightsUsageTerms: .set(.text("")),
                .hierarchicalKeywords: .clear
            ], iptcAppends: [.captionWriter: .text("Desk editor")]
        )
        let summary = CaptionTemplateSummary(patch)
        #expect(summary.reviewMarkValues == [
            "rating to Unrated", "color class to Unclassified", "tag to Untagged", "XMP Label to Night desk"
        ])
        #expect(summary.clearedFields == [
            "Caption", "Headline", "Keywords", "City", "Locations Shown", "Rights Usage Terms", "Hierarchical Keywords"
        ])
        #expect(summary.confirmationDetails.last == "Clear Caption, Headline, Keywords, City, Locations Shown and 2 more.")

        var template = CaptionTemplate()
        template.setIPTCAction(.append, for: .captionWriter)
        let noOp = CaptionTemplateSummary(template.xmpPatch)
        #expect(template.appliedFields.isEmpty)
        #expect(noOp.confirmationDetails.isEmpty)
    }

    @Test func applySummaryDistinguishesLocationAndCreatorContactFields() {
        let summary = CaptionTemplateSummary(XMPPatch(iptc: [
            .city: .clear,
            .contactCity: .set(.text("Boston")),
            .country: .set(.text("United States")),
            .contactCountry: .clear
        ]))

        #expect(summary.clearedTemplateFields == [.iptc(.city), .iptc(.contactCountry)])
        #expect(summary.clearedFields == ["City", "Creator Country"])
    }

    @Test func provisionalStructuredEntryKeepsTemplateInactiveUntilAnOptionalMemberHasContent() throws {
        let field = IPTCField.locationsShown
        var template = CaptionTemplate()
        var rows = IPTCEditableRows<IPTCRecord>()

        rows.addPlaceholder(IPTCRecord())
        #expect(rows.entry(at: 0, in: []) == IPTCRecord())
        let blankIdentifiers = rows.editMember(.locationIDs, to: .list(["  ", "\t"]), in: [], at: 0)
        let blankCity = rows.editMember(.locationCity, to: .text(" "), in: [], at: 0)
        #expect(blankIdentifiers == nil)
        #expect(blankCity == nil)
        #expect(template.iptcAction(for: field) == .leaveAsIs)
        #expect(template.xmpPatch == XMPPatch())

        let worldRegion = "  Outaouais  "
        let firstEdit = rows.editMember(.locationWorldRegion, to: .text(worldRegion), in: [], at: 0)
        let first = try #require(firstEdit)
        #expect(rows.placeholder == nil)
        #expect(first == [IPTCRecord(fields: [.locationWorldRegion: .text(worldRegion)])])
        template.editIPTC(field, value: .records(first))
        #expect(template.xmpPatch.iptc[field] == .set(.records(first)))

        rows.addPlaceholder(IPTCRecord())
        let second = IPTCRecord(fields: [.locationIDs: .list(["urn:example:paris", "urn:example:ile-de-france"])])
        let secondEdit = rows.editMember(
            .locationIDs, to: .list(["", "urn:example:paris", "  ", "urn:example:ile-de-france"]),
            in: first, at: 1
        )
        let added = try #require(secondEdit)
        #expect(added == first + [second])
        template.editIPTC(field, value: .records(added))
        let exported = try PhotoMechanicTemplate.encode(template.interchangePatch)
        let reopened = try CaptionTemplate(importing: PhotoMechanicTemplate.decode(exported))
        #expect(reopened.iptcValue(for: field) == .records(added))

        rows.addPlaceholder(IPTCRecord())
        let removedPlaceholder = rows.remove(at: 2, from: added)
        #expect(removedPlaceholder == nil)
        #expect(rows.placeholder == nil)
        let remainingAfterFirstRemoval = rows.remove(at: 0, from: added)
        let remaining = try #require(remainingAfterFirstRemoval)
        #expect(remaining == [second])
        let remainingAfterLastRemoval = rows.remove(at: 0, from: remaining)
        let removedLast = try #require(remainingAfterLastRemoval)
        template.editIPTC(field, value: .records(removedLast))
        #expect(template.xmpPatch.iptc[field] == .set(.records([])))
        template.setIPTCAction(.clear, for: field)
        #expect(template.xmpPatch.iptc[field] == .clear)
    }

    @Test func provisionalListEntryPreservesAnExplicitAppendAndExactEntryText() throws {
        let field = IPTCField.personsShown
        var template = CaptionTemplate()
        var rows = IPTCEditableRows<String>()

        rows.addPlaceholder("")
        let blankName = rows.editEntry("  ", at: 0, in: [])
        #expect(blankName == nil)
        #expect(rows.entry(at: 0, in: []) == "  ")
        #expect(template.iptcAction(for: field) == .leaveAsIs)
        #expect(template.xmpPatch == XMPPatch())
        template.setIPTCAction(.append, for: field)

        let name = " Jr., Sam "
        let editedName = rows.editEntry(name, at: 0, in: [])
        let first = try #require(editedName)
        template.editIPTC(field, value: .list(first))
        #expect(template.xmpPatch.iptcAppends[field] == .list([name]))
        rows.addPlaceholder("")
        let removedPlaceholder = rows.remove(at: 1, from: first)
        #expect(removedPlaceholder == nil)
        #expect(template.xmpPatch.iptcAppends[field] == .list([name]))

        let removedName = rows.remove(at: 0, from: first)
        let withoutName = try #require(removedName)
        template.editIPTC(field, value: .list(withoutName))
        #expect(template.iptcAction(for: field) == .append)
        #expect(template.xmpPatch == XMPPatch())
    }

    @Test func templatePatchesOmitBlankItemsAndKeepIntentionalClears() throws {
        let name = "  Cafe\u{301}, Inc.  "
        let city = "  Prospect Park  "
        let record = IPTCRecord(fields: [.locationCity: .text(city),
                                        .locationIDs: .list(["urn:example:brooklyn"])])
        let trailingBlankNames = [name, "", " \t"]
        let draftRecord = IPTCRecord(fields: [.locationCity: .text(city),
                                             .locationIDs: .list(["urn:example:brooklyn", "", " \t"])])
        let emptied = IPTCRecord(fields: [.locationCountry: .text(""), .locationIDs: .list([" \t"])])
        var template = CaptionTemplate()
        template.editIPTC(.featuredOrganizationNames, value: .list(trailingBlankNames))
        template.editIPTC(.locationsShown, value: .records([draftRecord, emptied]))
        template.editIPTC(.locationCreated, value: .records([emptied]))
        template.setIPTCAction(.clear, for: .featuredOrganizationCodes)

        let saved = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(template))
        #expect(saved.iptcValue(for: .featuredOrganizationNames) == .list(trailingBlankNames))
        #expect(saved.iptcValue(for: .locationsShown) == .records([draftRecord, emptied]))
        #expect(saved.iptcAction(for: .locationCreated) == .set)
        #expect(saved.iptcAction(for: .featuredOrganizationCodes) == .clear)
        let expected = XMPPatch(iptc: [
            .featuredOrganizationNames: .set(.list([name])), .locationsShown: .set(.records([record])),
            .locationCreated: .set(.records([])), .featuredOrganizationCodes: .clear
        ])
        #expect(saved.xmpPatch == expected)
        #expect(saved.interchangePatch == expected)

        let exported = try PhotoMechanicTemplate.encode(saved.interchangePatch)
        let decoded = try PhotoMechanicTemplate.decode(exported)
        var wireExpected = expected
        wireExpected.iptc[.locationCreated] = .clear
        #expect(decoded == wireExpected)
        if case .set(.list(let entries)) = decoded.iptc[.featuredOrganizationNames] {
            #expect(entries.first.map { Array($0.utf8) } == Array(name.utf8))
        } else {
            Issue.record("Expected an exported organization name")
        }
    }

    @Test func typedKeywordsKeepTheirUnicodeSpellingEvenWhenCanonicallyEquivalent() throws {
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        var legacy = CaptionTemplate(keywordText: composed)
        legacy.setKeywords([decomposed])
        #expect(legacy.keywords.first.map { Array($0.utf8) } == Array(decomposed.utf8))

        let saved = try CaptionTemplate(importing: XMPPatch(keywords: .replace([composed])))
        var editing = CaptionTemplateEditSession(saved: saved)
        editing.draft.setKeywords([decomposed])
        #expect(editing.hasChanges)
    }

    @Test func stagedEditsDoNotReplaceTheSavedTemplateUntilCommitted() throws {
        let saved = CaptionTemplate(caption: "Previously saved")
        let imported = try CaptionTemplate(importing: XMPPatch(caption: .set("Imported"), keywords: .replace(["one, phrase"])))
        var editing = CaptionTemplateEditSession(saved: saved)

        #expect(!editing.hasChanges)
        editing.draft = imported
        #expect(editing.saved == saved)
        #expect(editing.hasChanges)
        editing.restoreSaved()
        #expect(editing.draft == saved)
        #expect(!editing.hasChanges)

        editing.draft = imported
        editing.didSave()
        #expect(editing.saved == imported)
        #expect(!editing.hasChanges)
    }

    @Test func templateEditorFileDialogsSnapshotExactXMPBytesAndGuardDirtyDraftReplacement() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "frame-review-template-dialogs-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(TemplateEditorFile.defaultFilename == "Caption Template")
        #expect(TemplateEditorFile.contentType.preferredFilenameExtension == "xmp"
                || TemplateEditorFile.contentType == .data)
        #expect(RawDataFileDocument.readableContentTypes.contains(TemplateEditorFile.contentType))

        var draft = CaptionTemplate(caption: "Evening assignment", headline: "Opening night")
        draft.setKeywords(["Cambridge, MA", "Arts"])
        draft.setAction(.append, for: .keywords)
        let expectedBytes = try PhotoMechanicTemplate.encode(draft.interchangePatch)

        var dialogs = TemplateEditorFileDialogs()
        // Empty draft cannot start export.
        try dialogs.beginExport(for: CaptionTemplate())
        #expect(!dialogs.isActive)

        try dialogs.beginExport(for: draft)
        #expect(dialogs.isActive)
        #expect(dialogs.showsExportPanel)
        let exportedDocument = try #require(dialogs.pendingExport)
        #expect(exportedDocument.data == expectedBytes)

        // Panel ownership blocks concurrent open while export is active.
        dialogs.beginOpen()
        #expect(!dialogs.showsOpenPanel)

        // Mutating the draft after export preparation preserves the pre-dialog snapshot bytes.
        draft.caption = "Edited after dialog opened"
        #expect(dialogs.pendingExport?.data == expectedBytes)

        let xmpURL = root.appending(path: "Assignment.xmp")
        try exportedDocument.data.write(to: xmpURL, options: .atomic)
        #expect(dialogs.finishExport(.success(xmpURL)) == .exported("Exported Assignment.xmp"))
        #expect(!dialogs.isActive)

        // Cancel and userCancelled errors do not report failure; real write errors do.
        try dialogs.beginExport(for: draft)
        dialogs.cancelExport()
        #expect(!dialogs.isActive)
        try dialogs.beginExport(for: draft)
        #expect(dialogs.finishExport(.failure(CocoaError(.userCancelled))) == nil)
        #expect(!dialogs.isActive)
        try dialogs.beginExport(for: draft)
        if case .failed(let message) = dialogs.finishExport(.failure(CocoaError(.fileWriteNoPermission))) {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected export failure outcome")
        }
        #expect(!dialogs.isActive)

        // Asynchronous read returns the exact imported template; dirty draft triggers replace confirmation.
        let loaded = try await Task.detached(priority: .userInitiated) {
            try TemplateEditorFile.read(from: xmpURL)
        }.value
        #expect(try PhotoMechanicTemplate.encode(loaded.interchangePatch) == expectedBytes)

        var session = CaptionTemplateEditSession(saved: CaptionTemplate(caption: "Saved"))
        session.draft.caption = "Unsaved local edit"
        #expect(session.hasChanges)
        #expect(session.differs(from: loaded))
        session.draft = loaded
        #expect(!session.differs(from: loaded))

        let brokenURL = root.appending(path: "Broken.xmp")
        try Data("not valid xmp".utf8).write(to: brokenURL)
        #expect(throws: (any Error).self) {
            _ = try TemplateEditorFile.read(from: brokenURL)
        }
    }
}
