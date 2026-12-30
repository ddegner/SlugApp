import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

struct CaptionTemplate: Codable, Equatable {
    private struct FieldApplication: Codable, Equatable {
        // Keep authored values and actions when their checkbox is off.
        var isExcluded = false
        // Only new editing uses a blank value as leave-as-is. Older templates may have an explicit empty write.
        var requiresValue = false
        // A starter field can be checked before it has a value, without requesting a clear.
        var isPlaceholder: Bool?
    }

    private struct IPTCValueBeforeClear: Codable, Equatable {
        let value: IPTCValue
        let wasFixedDay: Bool
    }

    private struct SupplementalCategorySlotDraft: Codable, Equatable {
        var change: XMPChange<String>
        var isChecked = true
    }

    var caption: String
    var headline: String
    var keywordText: String {
        didSet { storedKeywords = nil }
    }
    var appendKeywords: Bool
    var creator: String
    var credit: String
    var copyright: String
    var rating: Int? {
        didSet { clearsEmptyRating = nil }
    }
    var xmpLabel: XMPChange<String>?
    private var storedKeywords: [String]?
    private var storedActions: [CaptionTemplateField: CaptionTemplateAction]?
    private var storedIPTC: [IPTCField: XMPChange<IPTCValue>]?
    private var storedIPTCAppends: [IPTCField: IPTCValue]?
    private var storedSupplementalCategorySlots: [SupplementalCategorySlot: SupplementalCategorySlotDraft]?
    private var storedSupplementalCategorySlotMode: Bool?
    private var storedIPTCValuesBeforeClear: [IPTCField: IPTCValueBeforeClear]?
    private var storedXMPLabelBeforeClear: String?
    private var storedHierarchicalKeywordAppend: Bool?
    private var clearsEmptyRating: Bool?
    private var clearsEmptyFixedDay: Bool?
    private var dateCreatedSource: XMPDateCreatedSource? {
        didSet { clearsEmptyFixedDay = nil }
    }
    private(set) var templateVariableStyle: XMPTemplateVariableStyle?
    var geocodesPhotoMechanicLocations: Bool?
    private(set) var ingestPreservedFields: Set<MetadataTemplateField>?
    private(set) var ingestDisabledGPSFields: Set<IPTCField>?
    private(set) var ingestRequestedGPSFields: Set<IPTCField>?
    private var storedFieldApplication: [MetadataTemplateField: FieldApplication]?

    var iptc: [IPTCField: XMPChange<IPTCValue>] {
        get { storedIPTC ?? [:] }
        set {
            let changes = newValue.filter { $0.value != .unchanged }
            if let wholeList = changes[.supplementalCategories], wholeList != storedIPTC?[.supplementalCategories] {
                discardSupplementalSlotModeForWholeListEdit()
            }
            storedIPTC = changes.isEmpty ? nil : changes
            if changes[.dateCreated] != nil { dateCreatedSource = nil }
            if let appends = storedIPTCAppends {
                iptcAppends = appends.filter { changes[$0.key] == nil }
            }
        }
    }

    private var iptcAppends: [IPTCField: IPTCValue] {
        get { storedIPTCAppends ?? [:] }
        set { storedIPTCAppends = newValue.isEmpty ? nil : newValue }
    }

    init(
        caption: String = "", headline: String = "", keywordText: String = "", appendKeywords: Bool = true,
        creator: String = "", credit: String = "", copyright: String = "",
        rating: Int? = nil, xmpLabel: XMPChange<String>? = nil,
        iptc: [IPTCField: XMPChange<IPTCValue>] = [:]
    ) {
        self.caption = caption
        self.headline = headline
        self.keywordText = keywordText
        self.appendKeywords = appendKeywords
        self.creator = creator
        self.credit = credit
        self.copyright = copyright
        self.rating = rating
        self.xmpLabel = xmpLabel
        self.iptc = iptc
    }

    var keywords: [String] {
        storedKeywords ?? legacyKeywords
    }

    var supplementalCategorySlotMode: Bool {
        storedSupplementalCategorySlotMode ?? (storedSupplementalCategorySlots?.isEmpty == false)
    }

    mutating func setSupplementalCategorySlotMode(_ enabled: Bool) {
        guard enabled != supplementalCategorySlotMode else { return }
        // Changing editors never arms either draft. A whole-list clear needs a separate action.
        setApplied(false, for: .iptc(.supplementalCategories))
        storedSupplementalCategorySlotMode = enabled
    }

    var supplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>] {
        supplementalCategorySlotMode ? storedSupplementalCategorySlots?.mapValues(\.change) ?? [:] : [:]
    }

    func isSupplementalCategorySlotChecked(_ slot: SupplementalCategorySlot) -> Bool {
        supplementalCategorySlotMode && allowsOperation(.iptc(.supplementalCategories))
            && storedSupplementalCategorySlots?[slot]?.isChecked == true
    }

    mutating func setSupplementalCategorySlotChecked(_ checked: Bool, for slot: SupplementalCategorySlot) {
        let field = MetadataTemplateField.iptc(.supplementalCategories)
        if checked && storedFieldApplication?[field]?.isExcluded == true {
            // An individual check after suspending the field applies just that position.
            uncheckSupplementalCategorySlots()
        }
        guard checked || storedSupplementalCategorySlots?[slot] != nil else { return }
        let change = storedSupplementalCategorySlots?[slot]?.change ?? .clear
        storeSupplementalCategorySlot(.init(change: change, isChecked: checked), for: slot)
        if checked { setApplied(true, for: field) }
    }

    mutating func editSupplementalCategorySlot(_ slot: SupplementalCategorySlot, value: String) {
        let old = storedSupplementalCategorySlots?[slot]
        let hasValue = Self.hasIPTCText(value)
        guard hasValue || old != nil else { return }
        enableVariables(in: .text(value))
        storeSupplementalCategorySlot(.init(change: hasValue ? .set(value) : .clear, isChecked: old?.isChecked ?? true), for: slot)
    }

    private var checkedSupplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>] {
        storedSupplementalCategorySlots?.filter { $0.value.isChecked }.mapValues(\.change) ?? [:]
    }

    private mutating func uncheckSupplementalCategorySlots() {
        storedSupplementalCategorySlots = storedSupplementalCategorySlots?.mapValues {
            SupplementalCategorySlotDraft(change: $0.change, isChecked: false)
        }
    }

    private mutating func storeSupplementalCategorySlot(_ draft: SupplementalCategorySlotDraft, for slot: SupplementalCategorySlot) {
        if !supplementalCategorySlotMode {
            uncheckSupplementalCategorySlots()
            storedSupplementalCategorySlotMode = true
        }
        if storedSupplementalCategorySlots == nil { storedSupplementalCategorySlots = [:] }
        storedSupplementalCategorySlots?[slot] = draft
    }

    private mutating func discardSupplementalSlotModeForWholeListEdit() {
        guard supplementalCategorySlotMode else { return }
        storedSupplementalCategorySlots = nil
        storedSupplementalCategorySlotMode = nil
    }

    mutating func setKeywords(_ entries: [String]) {
        storedKeywords = Self.sameKeywordSpelling(entries, legacyKeywords) ? nil : entries
    }

    fileprivate static func sameKeywordSpelling(_ left: [String], _ right: [String]) -> Bool {
        left.elementsEqual(right) { $0.utf8.elementsEqual($1.utf8) }
    }

    private var legacyKeywords: [String] {
        FlatKeywordInput.split(keywordText, preservingVariables: templateVariableStyle?.expandsAllMetadataFields == true)
    }

    private var normalizedKeywords: [String] {
        var seen = Set<String>()
        return keywords.flatMap { entry in
            entry.contains(",") ? FlatKeywordInput.split(
                entry, preservingVariables: templateVariableStyle?.expandsAllMetadataFields == true
            ) : [entry]
        }.filter { seen.insert($0).inserted }
    }

    func action(for field: CaptionTemplateField) -> CaptionTemplateAction {
        if let action = storedActions?[field], field.actions.contains(action) { return action }
        if field == .keywords {
            if !keywords.contains(where: { !$0.isEmpty }) { return .leaveAsIs }
            return appendKeywords ? .append : .replace
        }
        return self[keyPath: field.text].isEmpty ? .leaveAsIs : .replace
    }

    mutating func setAction(_ action: CaptionTemplateAction, for field: CaptionTemplateField) {
        guard field.actions.contains(action) else { return }
        if storedActions == nil { storedActions = [:] }
        storedActions?[field] = action
    }

    var appliedFields: [MetadataTemplateField] { MetadataTemplateField.allCases.filter(isApplied) }

    var hasStoredValues: Bool { !requestedGPSFields.isEmpty || MetadataTemplateField.allCases.contains(where: canApply) }

    /// Creator Details supplies values only. Job checkboxes and explicit clears
    /// belong to Ingest and Batch Template, including in older saved workspaces.
    var creatorDefaultValues: Self {
        var values = self
        values.storedFieldApplication = nil
        values.ingestPreservedFields = nil
        values.ingestDisabledGPSFields = nil
        values.ingestRequestedGPSFields = nil
        if supplementalCategorySlotMode {
            values.storedSupplementalCategorySlots = storedSupplementalCategorySlots?.compactMapValues { slot in
                guard case .set(let text) = slot.change, Self.hasIPTCText(text) else { return nil }
                return SupplementalCategorySlotDraft(change: .set(text))
            }
        }
        for field in MetadataTemplateField.allCases {
            if values.isExplicitClear(field) || !values.hasApplicableContent(field) {
                if values.hasConfiguredOperation(field) { values.removeIngestField(field) }
            } else {
                values.setApplied(true, for: field)
            }
        }
        return values
    }

    var requestedGPSFields: Set<IPTCField> {
        Set((ingestRequestedGPSFields ?? []).filter { locationState(for: $0).requestsGPS })
    }

    var allowsBatchGPS: Bool {
        !isApplied(.iptc(.locationCreated)) && ingestPreservedFields?.contains(.iptc(.locationCreated)) != true
    }

    // Keep the existing Codable representation at the persistence boundary. An excluded
    // legacy draft is an opt-out even if it predates the per-field GPS switches.
    func locationState(for field: IPTCField) -> LocationFieldState {
        guard LocationFieldState.fields.contains(field) else { return .followDefault }
        let id = MetadataTemplateField.iptc(field)
        let text = if case .text(let value) = iptcValue(for: field) { value } else { "" }
        if ingestPreservedFields?.contains(id) == true { return .unchanged(text) }
        if isApplied(id) { return Self.hasIPTCText(text) ? .manual(text) : .clear }
        if ingestDisabledGPSFields?.contains(field) == true { return .unchanged(text) }
        if ingestRequestedGPSFields?.contains(field) == true { return .automatic(text) }
        if storedFieldApplication?[id]?.isExcluded == true { return .unchanged(text) }
        return .followDefault
    }

    mutating func removeLocationValue(for field: IPTCField) {
        setIPTCAction(.leaveAsIs, for: field)
        _ = takeIPTCValueBeforeClear(for: field)
        setFieldApplication(FieldApplication(), for: .iptc(field))
        ingestDisabledGPSFields?.remove(field)
        ingestRequestedGPSFields?.remove(field)
        if ingestDisabledGPSFields?.isEmpty == true { ingestDisabledGPSFields = nil }
        if ingestRequestedGPSFields?.isEmpty == true { ingestRequestedGPSFields = nil }
    }

    mutating func storeLocation(_ state: LocationFieldState, for field: IPTCField, retainDraft: Bool) {
        let id = MetadataTemplateField.iptc(field)
        removeLocationValue(for: field)
        switch state {
        case .followDefault: return
        case .manual(let text):
            updateTemplateIPTC(.text(text), for: field, append: false)
        case .clear:
            clearIngestField(id)
        case .unchanged, .automatic:
            if state.requestsGPS {
                ingestRequestedGPSFields = (ingestRequestedGPSFields ?? []).union([field])
            } else {
                ingestDisabledGPSFields = (ingestDisabledGPSFields ?? []).union([field])
            }
            if retainDraft && !state.text.isEmpty {
                iptc[field] = .set(.text(state.text))
                setApplied(false, for: id)
            }
        }
    }

    mutating func editLocation(_ field: IPTCField, _ action: LocationFieldState.Edit) {
        guard LocationFieldState.fields.contains(field) else { return }
        let old = locationState(for: field)
        let next = old.editing(action)
        if case .text = action, old == next { return }
        let keep = if case .keepIncoming = action { true } else { false }
        keepIncomingInIngest(keep, for: .iptc(field))
        storeLocation(next, for: field, retainDraft: true)
    }

    enum BatchFieldRule {
        case useGPS, keepIncoming, useAssignmentValue, clear
    }

    mutating func setBatchRule(_ rule: BatchFieldRule, for field: MetadataTemplateField) {
        if let gps = field.gpsField {
            switch rule {
            case .useGPS: if allowsBatchGPS { editLocation(gps, .automatic(true)) }
            case .keepIncoming: editLocation(gps, .keepIncoming)
            case .useAssignmentValue: editLocation(gps, .automatic(false))
            case .clear: editLocation(gps, .clear)
            }
            return
        }
        switch rule {
        case .useGPS: break
        case .keepIncoming: keepIncomingInIngest(true, for: field)
        case .useAssignmentValue:
            keepIncomingInIngest(false, for: field)
            setApplied(true, for: field)
        case .clear: clearIngestField(field)
        }
    }

    func excludingFields(_ fields: Set<MetadataTemplateField>) -> Self {
        var template = self
        for field in appliedFields where fields.contains(field) {
            template.setApplied(false, for: field)
        }
        return template
    }

    mutating func keepIncomingInIngest(_ keep: Bool, for field: MetadataTemplateField) {
        var fields = ingestPreservedFields ?? []
        if keep { fields.insert(field) }
        else { fields.remove(field) }
        ingestPreservedFields = fields.isEmpty ? nil : fields
        if keep { setApplied(false, for: field) }
    }

    mutating func clearIngestField(_ field: MetadataTemplateField) {
        markAuthored(field)
        switch field {
        case .common(let common): setAction(.clear, for: common)
        case .iptc(let iptc): setIPTCAction(.clear, for: iptc)
        case .rating:
            rating = nil
            clearsEmptyRating = true
        case .xmpLabel: xmpLabel = .clear
        }
        setApplied(true, for: field)
    }

    // An explicit opt-out must survive loading, moving rows and saving again.
    func suppliesField(_ field: MetadataTemplateField) -> Bool {
        isTemplateFieldChecked(field) || storedFieldApplication?[field]?.isExcluded == true
            || ingestPreservedFields?.contains(field) == true
    }

    /// An empty creator row can receive a one-job override. Keep Incoming
    /// remains an assignment rule until explicitly switched off.
    func jobCreatorFields(from details: Self, excluding reserved: Set<MetadataTemplateField> = []) -> Set<MetadataTemplateField> {
        Set(IngestMetadataPresets.defaultsFields).union(details.appliedFields)
            .filter { !reserved.contains($0) && ingestPreservedFields?.contains($0) != true }
    }

    func populated(with details: Self, excluding reserved: Set<MetadataTemplateField> = []) -> Self {
        let fields = details.appliedFields.filter { !reserved.contains($0) && !suppliesField($0) }
        guard !fields.isEmpty else { return self }
        // The imported {date} means capture day. Preserve its meaning when a
        // native field using today's date occupies the same form.
        let native = templateVariableStyle == .frameReview || details.templateVariableStyle == .frameReview
        var form = native ? usingNativeDates() : self
        let source = native ? details.usingNativeDates() : details
        for field in fields { form.copyIngestField(field, from: source) }
        return form
    }

    private func usingNativeDates() -> Self {
        guard let style = templateVariableStyle, style != .frameReview,
              let converted = try? CaptionTemplate(importing: interchangePatch.convertingPhotoMechanicDateAlias()) else { return self }
        var result = self
        for field in appliedFields { result.copyIngestField(field, from: converted) }
        result.templateVariableStyle = .frameReview
        return result
    }

    mutating func copyIngestField(_ field: MetadataTemplateField, from source: Self) {
        switch field {
        case .common(.keywords):
            keywordText = source.keywordText
            storedKeywords = source.storedKeywords
            appendKeywords = source.appendKeywords
            setAction(source.action(for: .keywords), for: .keywords)
        case .common(let common):
            self[keyPath: common.text] = source[keyPath: common.text]
            setAction(source.action(for: common), for: common)
        case .iptc(let iptcField):
            iptc[iptcField] = source.iptc[iptcField]
            iptcAppends[iptcField] = source.iptcAppends[iptcField]
            _ = takeIPTCValueBeforeClear(for: iptcField)
            if iptcField == .dateCreated {
                dateCreatedSource = source.dateCreatedSource
                clearsEmptyFixedDay = source.clearsEmptyFixedDay
            }
            if iptcField == .supplementalCategories {
                storedSupplementalCategorySlots = source.storedSupplementalCategorySlots
                storedSupplementalCategorySlotMode = source.storedSupplementalCategorySlotMode
            }
            if iptcField == .hierarchicalKeywords {
                storedHierarchicalKeywordAppend = source.storedHierarchicalKeywordAppend
            }
        case .rating:
            rating = source.rating
            clearsEmptyRating = source.clearsEmptyRating
        case .xmpLabel:
            xmpLabel = source.xmpLabel
            storedXMPLabelBeforeClear = source.storedXMPLabelBeforeClear
        }
        setFieldApplication(source.storedFieldApplication?[field] ?? FieldApplication(), for: field)
        if templateVariableStyle == nil { templateVariableStyle = source.templateVariableStyle }
        else if templateVariableStyle == .photoMechanic, source.templateVariableStyle?.expandsAllMetadataFields == true {
            templateVariableStyle = .photoMechanicExtended
        }
    }

    mutating func removeIngestField(_ field: MetadataTemplateField) {
        keepIncomingInIngest(false, for: field)
        copyIngestField(field, from: CaptionTemplate())
    }

    mutating func removeBatchField(_ field: MetadataTemplateField) {
        if let gps = field.gpsField {
            keepIncomingInIngest(false, for: field)
            storeLocation(.unchanged(), for: gps, retainDraft: false)
        } else if canApply(field) || ingestPreservedFields?.contains(field) == true {
            removeIngestField(field)
        }
    }

    var checkedPlaceholders: Set<MetadataTemplateField> {
        Set(storedFieldApplication?.compactMap { field, state in
            state.isPlaceholder == true && !state.isExcluded ? field : nil
        } ?? [])
    }

    mutating func includeWhenFilled(_ field: MetadataTemplateField) {
        setFieldApplication(FieldApplication(requiresValue: true, isPlaceholder: true), for: field)
    }

    func isTemplateFieldChecked(_ field: MetadataTemplateField) -> Bool {
        isApplied(field) || (storedFieldApplication?[field]?.isPlaceholder == true && storedFieldApplication?[field]?.isExcluded != true)
    }

    func isApplied(_ field: MetadataTemplateField) -> Bool {
        allowsOperation(field) && hasConfiguredOperation(field)
    }

    func canApply(_ field: MetadataTemplateField) -> Bool {
        if hasApplicableContent(field) { return true }
        // Existing templates can carry explicitly active empty values, which were clears on disk.
        return storedFieldApplication?[field]?.requiresValue != true && hasConfiguredOperation(field)
    }

    mutating func setApplied(_ applied: Bool, for field: MetadataTemplateField) {
        if applied {
            guard canApply(field) else { return }
            if ingestPreservedFields?.contains(field) == true { keepIncomingInIngest(false, for: field) }
            if case .common(let common) = field, action(for: common) == .leaveAsIs {
                setAction(common == .keywords && appendKeywords ? .append : .replace, for: common)
            }
            if field == .iptc(.supplementalCategories), supplementalCategorySlotMode, checkedSupplementalCategoryEdits.isEmpty {
                storedSupplementalCategorySlots = storedSupplementalCategorySlots?.mapValues {
                    SupplementalCategorySlotDraft(change: $0.change)
                }
            }
        }
        var state = storedFieldApplication?[field] ?? FieldApplication()
        state.isExcluded = !applied
        setFieldApplication(state, for: field)
    }

    mutating func setTemplateFieldChecked(_ checked: Bool, for field: MetadataTemplateField) {
        if let location = field.gpsField {
            editLocation(location, .include(checked))
            return
        }
        if storedFieldApplication?[field]?.isPlaceholder == true {
            if !checked { setFieldApplication(FieldApplication(isExcluded: true, requiresValue: true), for: field) }
            return
        }
        if checked && !canApply(field) {
            switch field {
            case .common(.keywords):
                appendKeywords = templateKeywordAppends(field)
                setAction(.clear, for: .keywords)
            case .common(let common):
                setAction(.clear, for: common)
            case .iptc(.hierarchicalKeywords):
                storedHierarchicalKeywordAppend = templateKeywordAppends(field)
                setIPTCAction(.clear, for: .hierarchicalKeywords)
            case .iptc(.dateCreated) where iptcAction(for: .dateCreated) == .fixedDay:
                clearsEmptyFixedDay = true
            case .iptc(.supplementalCategories) where supplementalCategorySlotMode:
                return
            case .iptc(let iptc):
                setIPTCAction(.clear, for: iptc)
            case .rating: clearsEmptyRating = true
            case .xmpLabel: xmpLabel = .clear
            }
        }
        setApplied(checked, for: field)
    }

    mutating func editTemplateText(_ value: String, for field: CaptionTemplateField) {
        guard field != .keywords else {
            editTemplateKeywords(FlatKeywordInput.split(value, preservingVariables: XMPPatch.containsTemplateVariable(value)))
            return
        }
        let text = field == .caption ? normalizeCaptionLineEndings(value) : value
        enableVariables(in: .text(text))
        let wasChecked = isApplied(.common(field))
        markAuthored(.common(field))
        self[keyPath: field.text] = text
        setAction(wasChecked && !Self.hasIPTCText(text) ? .clear : .replace, for: field)
    }

    mutating func editTemplateKeywords(_ values: [String]) {
        updateTemplateKeywords(values, append: templateKeywordAppends(.common(.keywords)))
    }

    mutating func editTemplateIPTC(_ value: IPTCValue, for field: IPTCField) {
        if LocationFieldState.fields.contains(field), case .text(let text) = value {
            editLocation(field, .text(text))
            return
        }
        updateTemplateIPTC(value, for: field, append: templateKeywordAppends(.iptc(field)))
    }

    mutating func editTemplateRating(_ value: Int?) {
        let wasChecked = isApplied(.rating)
        editRating(value)
        if wasChecked && value == nil { clearsEmptyRating = true }
    }

    mutating func editTemplateXMPLabel(_ value: String) {
        let wasChecked = isApplied(.xmpLabel)
        editXMPLabel(value)
        if wasChecked && !Self.hasIPTCText(value) { xmpLabel = .clear }
    }

    func templateKeywordAppends(_ field: MetadataTemplateField) -> Bool {
        switch field {
        case .common(.keywords):
            switch action(for: .keywords) {
            case .append: return true
            case .replace: return false
            default: return appendKeywords
            }
        case .iptc(.hierarchicalKeywords):
            switch iptcAction(for: .hierarchicalKeywords) {
            case .append: return true
            case .set: return false
            default: return storedHierarchicalKeywordAppend ?? false
            }
        default: return false
        }
    }

    mutating func setTemplateKeywordAppend(_ append: Bool, for field: MetadataTemplateField) {
        switch field {
        case .common(.keywords):
            if action(for: .keywords) == .clear { appendKeywords = append }
            else { updateTemplateKeywords(keywords, append: append) }
        case .iptc(.hierarchicalKeywords):
            if iptcAction(for: .hierarchicalKeywords) == .clear {
                storedHierarchicalKeywordAppend = append
            } else {
                let value = iptcValue(for: .hierarchicalKeywords) ?? .list([])
                updateTemplateIPTC(value, for: .hierarchicalKeywords, append: append)
            }
        default: break
        }
    }

    private mutating func updateTemplateKeywords(_ values: [String], append: Bool) {
        let field = MetadataTemplateField.common(.keywords)
        let wasChecked = isApplied(field)
        markAuthored(field)
        enableVariables(in: .list(values))
        appendKeywords = append
        setKeywords(values)
        if wasChecked && !normalizedKeywords.contains(where: Self.hasIPTCText) { setAction(.clear, for: .keywords) }
        else { setAction(append ? .append : .replace, for: .keywords) }
    }

    private mutating func updateTemplateIPTC(_ value: IPTCValue, for field: IPTCField, append: Bool) {
        let id = MetadataTemplateField.iptc(field)
        let wasChecked = isApplied(id)
        markAuthored(id)
        enableVariables(in: value)
        if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
        _ = takeIPTCValueBeforeClear(for: field)
        let hasValue = Self.hasIPTCValue(value, for: field)
        if field == .dateCreated, iptcAction(for: field) == .fixedDay {
            editIPTC(field, value: value)
            if wasChecked && !hasValue { clearsEmptyFixedDay = true }
            return
        }
        if field == .hierarchicalKeywords { storedHierarchicalKeywordAppend = append }
        if wasChecked && !hasValue {
            iptc[field] = .clear
        } else if append {
            iptc[field] = nil
            iptcAppends[field] = value
        } else {
            iptc[field] = .set(value)
        }
    }

    mutating func chooseTextAction(_ action: CaptionTemplateAction, for field: CaptionTemplateField) {
        guard field.actions.contains(action) else { return }
        let id = MetadataTemplateField.common(field)
        if action == .leaveAsIs {
            setApplied(false, for: id)
            return
        }
        markAuthored(id)
        setAction(action, for: field)
        if action == .clear { setApplied(true, for: id) }
    }

    mutating func chooseExtendedAction(_ action: IPTCTemplateAction, for field: IPTCField) {
        guard IPTCTemplateAction.choices(for: field).contains(action) else { return }
        let id = MetadataTemplateField.iptc(field)
        guard action != .leaveAsIs else {
            setApplied(false, for: id)
            return
        }
        markAuthored(id)
        if action == .clear, let value = iptcValue(for: field) {
            var drafts = storedIPTCValuesBeforeClear ?? [:]
            drafts[field] = IPTCValueBeforeClear(
                value: value, wasFixedDay: iptcAction(for: field) == .fixedDay
            )
            storedIPTCValuesBeforeClear = drafts
        }
        setIPTCAction(action, for: field)
        switch action {
        case .clear:
            setApplied(true, for: id)
        case .set, .append, .fixedDay:
            if let draft = takeIPTCValueBeforeClear(for: field) {
                let value = action == .fixedDay && !draft.wasFixedDay
                    ? .text(Self.calendarDay(from: draft.value)) : draft.value
                editIPTC(field, value: value)
            }
        case .leaveAsIs, .today, .captureTime, .slots:
            break
        }
    }

    mutating func editText(_ value: String, for field: CaptionTemplateField) {
        if field == .keywords {
            editKeywords(FlatKeywordInput.split(value, preservingVariables: XMPPatch.containsTemplateVariable(value)))
            return
        }
        markAuthored(.common(field))
        enableVariables(in: .text(value))
        if action(for: field) == .leaveAsIs || action(for: field) == .clear { setAction(.replace, for: field) }
        self[keyPath: field.text] = value
    }

    mutating func editKeywords(_ values: [String]) {
        markAuthored(.common(.keywords))
        enableVariables(in: .list(values))
        if action(for: .keywords) == .leaveAsIs || action(for: .keywords) == .clear {
            setAction(appendKeywords ? .append : .replace, for: .keywords)
        }
        setKeywords(values)
    }

    mutating func editExtendedValue(_ value: IPTCValue, for field: IPTCField) {
        markAuthored(.iptc(field))
        editIPTC(field, value: value)
    }

    mutating func editRating(_ value: Int?) {
        markAuthored(.rating)
        rating = value
    }

    mutating func editXMPLabel(_ value: String) {
        markAuthored(.xmpLabel)
        enableVariables(in: .text(value))
        storedXMPLabelBeforeClear = nil
        xmpLabel = .set(value)
    }

    mutating func clearXMPLabel() {
        markAuthored(.xmpLabel)
        if case .set(let value) = xmpLabel { storedXMPLabelBeforeClear = value }
        xmpLabel = .clear
        setApplied(true, for: .xmpLabel)
    }

    mutating func chooseXMPLabelReplacement() {
        guard xmpLabel == .clear else { return }
        markAuthored(.xmpLabel)
        xmpLabel = storedXMPLabelBeforeClear.map(XMPChange.set)
        storedXMPLabelBeforeClear = nil
    }

    func isExplicitClear(_ field: MetadataTemplateField) -> Bool {
        switch field {
        case .common(let common): action(for: common) == .clear
        case .iptc(let iptc): (iptc == .dateCreated && clearsEmptyFixedDay == true) || iptcAction(for: iptc) == .clear
        case .rating: clearsEmptyRating == true
        case .xmpLabel: xmpLabel == .clear
        }
    }

    private mutating func markAuthored(_ field: MetadataTemplateField) {
        if ingestPreservedFields?.contains(field) == true {
            keepIncomingInIngest(false, for: field)
            setFieldApplication(FieldApplication(), for: field)
        }
        var state = storedFieldApplication?[field] ?? FieldApplication()
        if storedFieldApplication?[field] == nil, case .common(let common) = field,
           storedActions?[common] == .leaveAsIs, hasApplicableContent(field) {
            state.isExcluded = true
        }
        state.requiresValue = true
        state.isPlaceholder = nil
        setFieldApplication(state, for: field)
    }

    private mutating func setFieldApplication(_ state: FieldApplication, for field: MetadataTemplateField) {
        var states = storedFieldApplication ?? [:]
        states[field] = state == FieldApplication() ? nil : state
        storedFieldApplication = states.isEmpty ? nil : states
    }

    private func allowsOperation(_ field: MetadataTemplateField) -> Bool {
        let state = storedFieldApplication?[field]
        return state?.isExcluded != true && (state?.requiresValue != true || hasApplicableContent(field))
    }

    private func hasConfiguredOperation(_ field: MetadataTemplateField) -> Bool {
        switch field {
        case .common(let common):
            switch action(for: common) {
            case .leaveAsIs: false
            case .prefix, .append:
                common == .keywords ? normalizedKeywords.contains { !$0.isEmpty } : !self[keyPath: common.text].isEmpty
            case .replace, .clear: true
            }
        case .iptc(let iptc):
            switch iptcAction(for: iptc) {
            case .leaveAsIs: false
            case .append: iptcAppends[iptc].flatMap { Self.populatedIPTCAppend($0, for: iptc) } != nil
            case .slots: !checkedSupplementalCategoryEdits.isEmpty
            default: true
            }
        case .rating: rating != nil || clearsEmptyRating == true
        case .xmpLabel: xmpLabel != nil && xmpLabel != .unchanged
        }
    }

    private func hasApplicableContent(_ field: MetadataTemplateField) -> Bool {
        if isExplicitClear(field) { return true }
        switch field {
        case .common(.keywords): return normalizedKeywords.contains(where: Self.hasIPTCText)
        case .common(let common): return Self.hasIPTCText(self[keyPath: common.text])
        case .iptc(let iptc):
            if iptcAction(for: iptc) == .slots { return storedSupplementalCategorySlots?.isEmpty == false }
            if iptc == .dateCreated, iptcAction(for: iptc) == .today || iptcAction(for: iptc) == .captureTime {
                return true
            }
            guard let value = iptcValue(for: iptc) else { return false }
            return Self.hasIPTCValue(value, for: iptc)
        case .rating: return rating != nil
        case .xmpLabel:
            guard case .set(let label) = xmpLabel else { return false }
            return Self.hasIPTCText(label)
        }
    }

    func iptcAction(for field: IPTCField) -> IPTCTemplateAction {
        if field == .supplementalCategories, supplementalCategorySlotMode { return .slots }
        if iptcAppends[field] != nil { return .append }
        switch iptc[field] {
        case .set: return .set
        case .clear: return .clear
        default:
            guard field == .dateCreated else { return .leaveAsIs }
            switch dateCreatedSource {
            case .fixedDay: return .fixedDay
            case .today: return .today
            case .captureTime: return .captureTime
            case nil: return .leaveAsIs
            }
        }
    }

    func iptcValue(for field: IPTCField) -> IPTCValue? {
        if field == .supplementalCategories, supplementalCategorySlotMode { return nil }
        if let value = iptcAppends[field] { return value }
        if case .set(let value) = iptc[field] { return value }
        if field == .dateCreated, case .fixedDay(let day) = dateCreatedSource { return .text(day) }
        return nil
    }

    private mutating func takeIPTCValueBeforeClear(for field: IPTCField) -> IPTCValueBeforeClear? {
        let draft = storedIPTCValuesBeforeClear?.removeValue(forKey: field)
        if storedIPTCValuesBeforeClear?.isEmpty == true { storedIPTCValuesBeforeClear = nil }
        return draft
    }

    mutating func setIPTCAction(_ action: IPTCTemplateAction, for field: IPTCField) {
        switch action {
        case .leaveAsIs:
            iptc[field] = nil
            iptcAppends[field] = nil
            if field == .dateCreated { dateCreatedSource = nil }
            if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
        case .slots:
            break
        case .clear:
            if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
            iptc[field] = .clear
        case .set:
            let value = field == .dateCreated && invalidFixedDay ? nil : iptcValue(for: field)
            if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
            iptc[field] = .set(value ?? field.kind.emptyValue)
        case .fixedDay:
            guard field == .dateCreated, iptcAction(for: field) != .fixedDay else { return }
            let day = Self.calendarDay(from: iptcValue(for: field))
            iptc[field] = nil
            dateCreatedSource = .fixedDay(day)
        case .today, .captureTime:
            guard field == .dateCreated else { return }
            iptc[field] = nil
            dateCreatedSource = action == .today ? .today : .captureTime
        case .append:
            guard IPTCTemplateAction.supportsAppend(field) else { return }
            let value = iptcValue(for: field) ?? field.kind.emptyValue
            iptc[field] = nil
            iptcAppends[field] = value
        }
    }

    private static func calendarDay(from value: IPTCValue?) -> String {
        guard case .text(let text) = value else { return "" }
        let day = String(text.prefix(10))
        return XMPDateCreatedSource.isValidFixedDay(day) ? day : ""
    }

    mutating func editIPTC(_ field: IPTCField, value: IPTCValue) {
        enableVariables(in: value)
        if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
        switch iptcAction(for: field) {
        case .fixedDay:
            if case .text(let day) = value { dateCreatedSource = .fixedDay(day) }
        case .append:
            iptcAppends[field] = value
        default:
            iptc[field] = .set(value)
        }
    }

    private mutating func enableVariables(in value: IPTCValue) {
        if templateVariableStyle?.expandsAllMetadataFields != true, XMPPatch.containsTemplateVariable(value) {
            templateVariableStyle = templateVariableStyle == .photoMechanic ? .photoMechanicExtended : .frameReview
        }
    }

    enum ValidationError: LocalizedError, Equatable {
        case invalidFixedDay
        case invalidTemplateVariables(String)

        var errorDescription: String? {
            switch self {
            case .invalidFixedDay: "Enter a valid Fixed Date in YYYY-MM-DD format."
            case .invalidTemplateVariables(let message): message
            }
        }
    }

    private var invalidFixedDay: Bool {
        if case .fixedDay(let day) = dateCreatedSource { return !XMPDateCreatedSource.isValidFixedDay(day) }
        return false
    }

    var validationError: ValidationError? {
        if invalidFixedDay && clearsEmptyFixedDay != true && isApplied(.iptc(.dateCreated)) { return .invalidFixedDay }
        if templateVariableStyle != nil {
            do { try xmpPatch.validateTemplateVariables() }
            catch { return .invalidTemplateVariables(error.localizedDescription) }
        }
        return nil
    }

    var hasContent: Bool { validationError == nil && xmpPatch != XMPPatch() }

    /// Photo sidecars use explicit empties to suppress older embedded values.
    var xmpPatch: XMPPatch {
        makePatch(clearText: .set(""), clearKeywords: .replace([]), keywordEntries: normalizedKeywords)
    }

    var interchangePatch: XMPPatch {
        makePatch(clearText: .clear, clearKeywords: .clear, keywordEntries: normalizedKeywords)
    }

    init(importing patch: XMPPatch) throws {
        self.init()
        if case .set(let value) = patch.rating {
            guard (0...5).contains(value) else { throw ImportError.unsupportedRating }
            rating = value
        }
        xmpLabel = patch.label == .unchanged ? nil : patch.label
        guard patch.dateCreatedSource == nil || patch.iptc[.dateCreated] == nil else {
            throw ImportError.unsupportedAction
        }
        iptc = patch.iptc
        dateCreatedSource = patch.dateCreatedSource
        templateVariableStyle = patch.templateVariableStyle
        guard patch.iptcAppends.keys.allSatisfy({ IPTCTemplateAction.supportsAppend($0) && iptc[$0] == nil }) else {
            throw ImportError.unsupportedAction
        }
        iptcAppends = patch.iptcAppends
        if !patch.supplementalCategoryEdits.isEmpty {
            guard iptc[.supplementalCategories] == nil, iptcAppends[.supplementalCategories] == nil,
                  patch.supplementalCategoryEdits.values.allSatisfy({ change in
                      if case .set(let value) = change { return Self.hasIPTCText(value) }
                      return change == .clear
                  }) else { throw ImportError.unsupportedAction }
            storedSupplementalCategorySlots = patch.supplementalCategoryEdits.mapValues {
                SupplementalCategorySlotDraft(change: $0)
            }
        }
        importText(patch.caption, for: .caption)
        importText(patch.headline, for: .headline)
        importText(patch.creator, for: .creator)
        importText(patch.credit, for: .credit)
        importText(patch.copyright, for: .copyright)
        switch patch.captionPlacement {
        case .prefix: setAction(.prefix, for: .caption)
        case .append: setAction(.append, for: .caption)
        case nil: break
        }
        switch patch.keywords {
        case .unchanged: break
        case .replace(let words):
            setKeywords(words)
            setAction(.replace, for: .keywords)
        case .append(let words):
            setKeywords(words)
            setAction(.append, for: .keywords)
        case .clear:
            setAction(.clear, for: .keywords)
        }
        if let validationError { throw validationError }
        // Check that the imported actions and values are representable before normalizing flat keywords on use.
        guard makePatch(clearText: .clear, clearKeywords: .clear, keywordEntries: keywords) == patch else {
            throw ImportError.unsupportedAction
        }
    }

    private enum ImportError: LocalizedError {
        case unsupportedRating
        case unsupportedAction

        var errorDescription: String? {
            switch self {
            case .unsupportedRating: "The template contains a rating outside the supported range of zero to five."
            case .unsupportedAction: "The template contains a metadata action this app cannot represent."
            }
        }
    }

    private mutating func importText(_ change: XMPChange<String>, for field: CaptionTemplateField) {
        switch change {
        case .unchanged: break
        case .set(let value):
            self[keyPath: field.text] = value
            setAction(.replace, for: field)
        case .clear:
            setAction(.clear, for: field)
        }
    }

    private func makePatch(
        clearText: XMPChange<String>, clearKeywords: XMPKeywordsChange, keywordEntries: [String]
    ) -> XMPPatch {
        let appliesDateCreated = isApplied(.iptc(.dateCreated))
        let clearsFixedDay = appliesDateCreated && clearsEmptyFixedDay == true
        let editsSlots = supplementalCategorySlotMode
        var patch = XMPPatch(
            rating: isApplied(.rating) ? .set(rating ?? 0) : .unchanged,
            label: isApplied(.xmpLabel) ? xmpLabel ?? .unchanged : .unchanged,
            caption: textChange(for: .caption, clear: clearText),
            headline: textChange(for: .headline, clear: clearText),
            creator: textChange(for: .creator, clear: clearText),
            credit: textChange(for: .credit, clear: clearText),
            copyright: textChange(for: .copyright, clear: clearText),
            iptc: iptc.filter { isApplied(.iptc($0.key)) && (!editsSlots || $0.key != .supplementalCategories) }.mapValues { change in
                guard case .set(let value) = change else { return change }
                return .set(value.removingBlankTemplateEntries())
            },
            supplementalCategoryEdits: editsSlots && isApplied(.iptc(.supplementalCategories)) ? checkedSupplementalCategoryEdits : [:],
            dateCreatedSource: appliesDateCreated && !clearsFixedDay ? dateCreatedSource : nil
        )
        if clearsFixedDay { patch.iptc[.dateCreated] = .clear }
        var appends: [IPTCField: IPTCValue] = [:]
        for (field, value) in iptcAppends where isApplied(.iptc(field)) && (!editsSlots || field != .supplementalCategories) {
            appends[field] = Self.populatedIPTCAppend(value, for: field)
        }
        patch.iptcAppends = appends
        if case .set(let value) = patch.caption, !value.isEmpty {
            switch action(for: .caption) {
            case .prefix: patch.captionPlacement = .prefix
            case .append: patch.captionPlacement = .append
            default: break
            }
        }
        // Imports validate the original keyword spelling before the application path splits comma-delimited entries.
        switch allowsOperation(.common(.keywords)) ? action(for: .keywords) : .leaveAsIs {
        case .replace: patch.keywords = .replace(keywordEntries.filter { !$0.isEmpty })
        case .append:
            let words = keywordEntries.filter { !$0.isEmpty }
            if !words.isEmpty { patch.keywords = .append(words) }
        case .clear: patch.keywords = clearKeywords
        default: break
        }
        if let templateVariableStyle, patch != XMPPatch() {
            patch.templateVariableStyle = templateVariableStyle
        }
        return patch
    }

    private static func populatedIPTCAppend(_ value: IPTCValue, for field: IPTCField) -> IPTCValue? {
        switch (field, value) {
        case (.captionWriter, .text(let names)) where hasIPTCText(names):
            return value
        case (.creatorIdentity, .list), (.personsShown, .list), (.hierarchicalKeywords, .list),
             (.licensors, .records), (.artworkOrObjects, .records):
            let populated = value.removingBlankTemplateEntries()
            return populated != field.kind.emptyValue ? populated : nil
        default:
            return nil
        }
    }

    private static func hasIPTCText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func hasIPTCValue(_ value: IPTCValue, for field: IPTCField) -> Bool {
        switch value {
        case .text(let text): return hasIPTCText(text)
        case .list, .records: return value.removingBlankTemplateEntries() != field.kind.emptyValue
        }
    }

    private func textChange(for field: CaptionTemplateField, clear: XMPChange<String>) -> XMPChange<String> {
        guard isApplied(.common(field)) else { return .unchanged }
        let value = self[keyPath: field.text]
        switch action(for: field) {
        case .leaveAsIs: return .unchanged
        case .replace: return .set(value)
        case .prefix, .append: return value.isEmpty ? .unchanged : .set(value)
        case .clear: return clear
        }
    }
}

struct CaptionTemplateEditSession {
    // The baseline is the displayed form. Saving freezes its values, including
    // any checked fields originally populated from Settings.
    private var baseline: CaptionTemplate
    private(set) var saved: CaptionTemplate
    var draft: CaptionTemplate

    init(saved: CaptionTemplate, details: CaptionTemplate = CaptionTemplate()) {
        self.saved = saved
        baseline = saved.hasStoredValues ? saved.populated(with: details) : saved
        draft = baseline
    }

    var hasChanges: Bool { differs(from: baseline) }

    func differs(from template: CaptionTemplate) -> Bool {
        draft != template || !CaptionTemplate.sameKeywordSpelling(draft.keywords, template.keywords)
    }

    mutating func restoreSaved() {
        draft = baseline
    }

    mutating func resetCreatorDetails(_ fields: [MetadataTemplateField], defaults: CaptionTemplate) {
        let restored = saved.hasStoredValues ? saved.populated(with: defaults) : saved
        guard draft != restored || baseline != restored else { return }
        for field in fields {
            let preserved = restored.ingestPreservedFields?.contains(field) == true
            draft.copyIngestField(field, from: restored)
            draft.keepIncomingInIngest(preserved, for: field)
            baseline.copyIngestField(field, from: restored)
            baseline.keepIncomingInIngest(preserved, for: field)
        }
    }

    mutating func didSave() {
        baseline = draft
        saved = draft
    }
}
