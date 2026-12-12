import FrameReviewCore
import SwiftUI

@propertyWrapper
struct MetadataTemplateLayoutPreference: DynamicProperty {
    @AppStorage("metadataTemplateFieldLayout") private var data = Data()

    var wrappedValue: MetadataTemplateLayout {
        get { (try? JSONDecoder().decode(MetadataTemplateLayout.self, from: data)) ?? .standard }
        nonmutating set {
            if let encoded = try? JSONEncoder().encode(newValue) { data = encoded }
        }
    }

    var projectedValue: Binding<MetadataTemplateLayout> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}

struct MetadataTemplateSelector<Commands: View>: View {
    let name: String
    let edited: Bool
    @ViewBuilder let commands: () -> Commands

    var body: some View {
        Menu(content: commands) {
            Text(verbatim: edited ? name + " •" : name)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel("Template")
        .accessibilityValue(edited ? "\(name), edited" : name)
        .help(edited ? "\(name) has unsaved changes" : "Choose a metadata template")
    }
}

struct MetadataTemplateForm: View {
    @Binding var template: CaptionTemplate
    @Binding var layout: MetadataTemplateLayout
    let fields: BatchTemplateFields
    let isEditing: Bool
    @State private var additionalExpanded = false
    @State private var ruleRevision = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                grid(.assignment)
                if isEditing || !fields.layout.savedDefaults.isEmpty {
                    DisclosureGroup(isExpanded: $additionalExpanded) {
                        grid(.savedDefaults)
                    } label: {
                        HStack(spacing: 8) {
                            ReviewSubsectionHeading("Additional Fields")
                            let count = fields.layout.savedDefaults.count(where: fields.applied.contains)
                            if !additionalExpanded && count > 0 {
                                Text("\(count) to apply").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 8))
        .scrollBounceBehavior(.basedOnSize)
        .contentMargins(.horizontal, 6, for: .scrollContent)
        .padding(.horizontal, -6)
        .frame(minHeight: 150, maxHeight: .infinity)
    }

    private func grid(_ section: MetadataTemplateSection) -> some View {
        MetadataEditableFieldsGrid(
            fields: fields.layout.fields(in: section),
            isEditing: isEditing,
            setsTabIndex: true,
            tabIndexOffset: section == .assignment ? 0 : fields.layout.assignment.count,
            gridID: ruleRevision,
            fixedFields: fields.derived,
            remove: { field in
                template.removeBatchField(field)
                layout.setSection(nil, for: field)
            },
            reorder: { layout.reorder($0, in: section, derived: fields.derived) },
            add: { layout.setSection(section, for: $0) }
        ) { field in
            if field == .iptc(.locationAttribution), fields.derived.contains(field) {
                LabeledContent(field.title) { Text("From location rules").foregroundStyle(.secondary) }
                    .font(.caption)
                    .padding(.vertical, 3)
            } else {
                MetadataAssignmentField(field: field, template: template) {
                    MetadataTemplateFieldRow(template: $template, field: field, checkboxTint: .init(nsColor: .systemGray),
                                             showsKeywordAppend: false, offersGPS: true,
                                             lookupAllowed: fields.lookupAllowed, derived: fields.derived.contains(field))
                }
                .contextMenu { fieldActions(field, in: section) }
            }
        }
    }

    @ViewBuilder
    private func fieldActions(_ field: MetadataTemplateField, in section: MetadataTemplateSection) -> some View {
        let kept = template.ingestPreservedFields?.contains(field) == true
        Button(kept ? "Use Assignment Value" : "Keep Incoming") {
            template.keepIncomingInIngest(!kept, for: field)
            if kept { template.setApplied(true, for: field) }
            ruleRevision += 1
        }
        Button("Clear") {
            template.clearIngestField(field)
            ruleRevision += 1
        }
        if case .iptc(let iptc) = field, IngestLocationOverrides.fields.contains(where: { $0.0 == iptc }) {
            Button("Use GPS") {
                template.setTemplateGPS(true, for: iptc)
                ruleRevision += 1
            }
            .disabled(template.isApplied(.iptc(.locationCreated)) || template.ingestPreservedFields?.contains(.iptc(.locationCreated)) == true)
        }
        if !kept && (field == .common(.keywords) || field == .iptc(.hierarchicalKeywords)) {
            Toggle("Append", isOn: Binding(
                get: { template.templateKeywordAppends(field) },
                set: { template.setTemplateKeywordAppend($0, for: field) }
            ))
        }
        if isEditing && !fields.derived.contains(field) {
            Divider()
            let other: MetadataTemplateSection = section == .assignment ? .savedDefaults : .assignment
            Button("Move to \(other.title)") {
                layout.setSection(other, for: field)
                if other == .savedDefaults { additionalExpanded = true }
            }
        }
    }
}

/// Shared presentation of an assignment value and the operation it will perform.
struct MetadataAssignmentField<Content: View>: View {
    let field: MetadataTemplateField
    let template: CaptionTemplate
    var sample: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if template.ingestPreservedFields?.contains(field) == true {
                Text(field.title).font(.caption.weight(.semibold))
                Text("Keep Incoming").font(.caption).foregroundStyle(.secondary)
            } else {
                content()
                if template.isApplied(field) && template.isExplicitClear(field) {
                    Text("Clear").font(.caption).foregroundStyle(.secondary)
                } else if template.isApplied(field) && template.templateKeywordAppends(field) {
                    Text("Append").font(.caption).foregroundStyle(.secondary)
                }
                if field != .common(.caption), let sample, sample != template.xmpPatch.ingestDisplayValue(for: field) {
                    Text(verbatim: sample.isEmpty ? "Empty in sample" : sample)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

/// A single collection keeps field identity and Tab order intact as the grid reflows.
struct MetadataFieldsGrid<Row: View>: View {
    let fields: [MetadataTemplateField]
    let reorder: (([MetadataTemplateField], MetadataTemplateField?) -> Void)?
    @ViewBuilder let row: (MetadataTemplateField) -> Row

    init(_ fields: [MetadataTemplateField],
         reorder: (([MetadataTemplateField], MetadataTemplateField?) -> Void)? = nil,
         @ViewBuilder row: @escaping (MetadataTemplateField) -> Row) {
        self.fields = fields
        self.reorder = reorder
        self.row = row
    }

    var body: some View {
        InspectorFieldLayout(minimumColumnWidth: 244, verticalSpacing: 5) {
            ForEach(fields) { field in
                row(field).frame(maxWidth: .infinity, alignment: .leading)
            }
            .reorderable()
        }
        .reorderContainer(for: MetadataTemplateField.self, isEnabled: reorder != nil) { difference in
            let target: MetadataTemplateField? = switch difference.destination.position {
            case .before(let field): field
            case .end: nil
            }
            reorder?(difference.sources, target)
        }
    }
}

struct MetadataApplyField<Heading: View, Input: View>: View {
    let title: String
    @Binding var applies: Bool
    var checkboxTint: Color? = nil
    var checkboxEnabled = true
    let applyHelp: String
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let input: () -> Input

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle("Apply \(title)", isOn: $applies)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .tint(checkboxTint)
                .frame(width: 16, height: 20)
                // Typing applies a field, so Tab moves between the values themselves.
                .focusable(false)
                .disabled(!checkboxEnabled)
                .help(applyHelp)

            VStack(alignment: .leading, spacing: 4) {
                heading()
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                input()
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 2)
    }
}

extension View {
    func metadataTemplateTextFieldStyle(tabStop: [Int] = [1]) -> some View {
        textFieldStyle(.roundedBorder)
            .reviewInputOutline()
            .ingestMetadataTabStop(tabStop)
    }
}

struct MetadataTemplateFieldRow: View {
    @Binding var template: CaptionTemplate
    let field: MetadataTemplateField
    /// Grey text for an empty field, such as the value that applies when it stays empty.
    var placeholder: String? = nil
    var checkboxTint: Color? = nil
    var showsKeywordAppend = true
    var offersGPS = false
    var lookupAllowed = true
    var derived = false
    @State private var textInput: String?

    private var editsSupplementalSlots: Bool {
        field == .iptc(.supplementalCategories) && template.supplementalCategorySlotMode
    }

    private var gpsField: IPTCField? {
        guard offersGPS, case .iptc(let iptc) = field, IngestLocationOverrides.fields.contains(where: { $0.0 == iptc }) else { return nil }
        return iptc
    }

    private var usesGPS: Bool { gpsField.map { template.requestedGPSFields.contains($0) } == true }

    private var canUseGPS: Bool {
        !template.isApplied(.iptc(.locationCreated)) && template.ingestPreservedFields?.contains(.iptc(.locationCreated)) != true
    }

    var body: some View {
        MetadataApplyField(
            title: field.title, applies: Binding(
                get: { usesGPS || template.isApplied(field) },
                set: { checked in
                    if !checked, let gpsField, usesGPS { template.setTemplateGPS(false, for: gpsField) }
                    else { template.setTemplateFieldChecked(checked, for: field) }
                }
            ), checkboxTint: checkboxTint, checkboxEnabled: !editsSupplementalSlots || template.canApply(field),
            applyHelp: usesGPS ? "Apply location from this photo's GPS when available."
                : editsSupplementalSlots ? "Apply the checked categories by position."
                : "Apply \(field.title). Check an empty field to clear it."
        ) {
            fieldHeading
        } input: {
            fieldInput
        }
    }

    private var fieldHeading: some View {
        HStack {
            Text(field.title).font(.caption.weight(.semibold))
            if derived { Text("From location rules").font(.caption).foregroundStyle(.secondary) }
            if let gpsField {
                if usesGPS {
                    Text(canUseGPS ? (lookupAllowed ? "Use GPS" : "GPS off in Settings") : "GPS paused")
                        .font(.caption).foregroundStyle(.secondary)
                } else if template.ingestPreservedFields?.contains(field) == true {
                    Text("Keep Incoming").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Menu {
                    Button("Use GPS") { template.setTemplateGPS(true, for: gpsField) }
                        .disabled(!canUseGPS)
                    Button("Keep Incoming") {
                        template.setTemplateGPS(false, for: gpsField)
                        template.keepIncomingInIngest(true, for: field)
                    }
                    Button("Clear") {
                        template.setTemplateGPS(false, for: gpsField)
                        template.clearIngestField(field)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("\(field.title) rule")
            } else if showsKeywordAppend && (field == .common(.keywords) || field == .iptc(.hierarchicalKeywords)) {
                Spacer(minLength: 4)
                Toggle("Append", isOn: Binding(
                    get: { template.templateKeywordAppends(field) },
                    set: { template.setTemplateKeywordAppend($0, for: field) }
                ))
                .toggleStyle(.checkbox)
                .tint(checkboxTint)
                .controlSize(.small)
                .focusable(false)
                .accessibilityLabel("Append \(field.title)")
                .help("Add to existing \(field.title.lowercased())")
            } else if field == .iptc(.supplementalCategories) {
                Spacer(minLength: 4)
                Toggle("Numbered Slots", isOn: Binding(
                    get: { template.supplementalCategorySlotMode },
                    set: { template.setSupplementalCategorySlotMode($0) }
                ))
                .toggleStyle(.checkbox)
                .tint(checkboxTint)
                .controlSize(.small)
                .focusable(false)
                .accessibilityLabel("Edit Supplemental Categories by Slot")
                .help("Switch between editing individual slots and replacing the whole list.")
            }
        }
    }

    @ViewBuilder
    private var fieldInput: some View {
        switch field {
        case .common(.keywords):
            TextField(field.title, text: Binding(
                get: {
                    textInput ?? (template.isExplicitClear(field) ? "" : template.keywords.joined(separator: ", "))
                },
                set: {
                    textInput = $0
                    template.editTemplateText($0, for: .keywords)
                }
            ), prompt: Text(verbatim: placeholder ?? "Separate keywords with commas"), axis: .vertical)
                .lineLimit(1...3)
                .metadataTemplateTextFieldStyle()
                .accessibilityLabel(field.title)
        case .common(let common):
            TextField(field.title, text: Binding(
                get: { textInput ?? (template.isExplicitClear(field) ? "" : template[keyPath: common.text]) },
                set: {
                    textInput = $0
                    template.editTemplateText($0, for: common)
                }
            ), prompt: Text(verbatim: placeholder ?? ""), axis: common == .caption ? .vertical : .horizontal)
                .lineLimit(common == .caption ? (2...) : (1...))
                .metadataTemplateTextFieldStyle()
                .accessibilityLabel(field.title)
        case .iptc(.hierarchicalKeywords):
            IPTCListRows(entryName: "Keyword Path", prompt: "Parent|Child", values: Binding(get: {
                if case .list(let paths) = template.iptcValue(for: .hierarchicalKeywords) { return paths }
                return []
            }, set: { template.editTemplateIPTC(.list($0), for: .hierarchicalKeywords) }), showsEmptyEntry: true)
        case .iptc(.supplementalCategories) where editsSupplementalSlots:
            supplementalSlots
        case .iptc(let iptc):
            if iptc == .dateCreated { dateSourcePicker }
            IPTCFieldsEditor(value: { template.iptcValue(for: $0) },
                             edit: { template.editTemplateIPTC($1, for: $0) },
                             templateOperation: template.iptcAction(for: iptc),
                             visibleField: iptc, showsFieldTitle: false, placeholder: usesGPS ? "From GPS" : placeholder)
        case .rating:
            let choices: [(Int?, String)] = [(nil, "Choose Rating"), (0, "Unrated")]
                + (1...5).map { (rating: Int) in
                    (rating, "\(rating) \(rating == 1 ? "star" : "stars")")
                }
            IngestMetadataPicker(title: "Rating",
                                 selection: Binding(get: { template.rating }, set: { template.editTemplateRating($0) }),
                                 choices: choices)
            .labelsHidden()
        case .xmpLabel:
            TextField(field.title, text: Binding(get: {
                if let textInput { return textInput }
                if case .set(let value) = template.xmpLabel { return value }
                return ""
            }, set: {
                textInput = $0
                template.editTemplateXMPLabel($0)
            }), prompt: Text(""))
                .metadataTemplateTextFieldStyle()
        }
    }

    private var supplementalSlots: some View {
        VStack(spacing: 4) {
            ForEach(SupplementalCategorySlot.allCases, id: \.self) { slot in
                HStack(spacing: 6) {
                    Toggle("Apply Supplemental Category \(slot.rawValue)", isOn: Binding(
                        get: { template.isSupplementalCategorySlotChecked(slot) },
                        set: { template.setSupplementalCategorySlotChecked($0, for: slot) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .tint(checkboxTint)
                    .focusable(false)
                    .help("Check this position to apply it. A checked blank clears the position.")
                    Text(slot.rawValue.formatted())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Supplemental Category \(slot.rawValue)", text: Binding(
                        get: {
                            if case .set(let text) = template.supplementalCategoryEdits[slot] { return text }
                            return ""
                        },
                        set: { template.editSupplementalCategorySlot(slot, value: $0) }
                    ), prompt: Text(""))
                    .metadataTemplateTextFieldStyle(tabStop: [1, slot.rawValue])
                }
            }
        }
        .controlSize(.small)
    }

    private var dateSourcePicker: some View {
        let selection = Binding<IPTCTemplateAction>(get: {
            switch template.iptcAction(for: .dateCreated) {
            case .fixedDay: .fixedDay
            case .today: .today
            case .captureTime: .captureTime
            default: .set
            }
        }, set: { source in
            let dateField = MetadataTemplateField.iptc(.dateCreated)
            let wasChecked = template.isApplied(dateField)
            template.chooseExtendedAction(source, for: .dateCreated)
            if wasChecked { template.setTemplateFieldChecked(true, for: dateField) }
        })
        let choices: [(IPTCTemplateAction, String)] = [
            (.set, "Date and Time"), (.fixedDay, "Fixed Date"), (.today, "Today"), (.captureTime, "Capture Time")
        ]
        return IngestMetadataPicker(title: "Date Source", selection: selection, choices: choices, position: [0])
    }
}

struct MetadataTemplateApplySummary: View {
    let template: CaptionTemplate
    let fields: BatchTemplateFields
    @State private var showingSummary = false

    var body: some View {
        let applied = MetadataTemplateSection.allCases.flatMap { fields.layout.fields(in: $0) }.filter(fields.applied.contains)
        Button {
            showingSummary.toggle()
        } label: {
            let clears = CaptionTemplateSummary(template.xmpPatch).clearedTemplateFields.count
            HStack(spacing: 4) {
                Image(systemName: "checklist")
                if !applied.isEmpty {
                    Text("\(applied.count) \(applied.count == 1 ? "field" : "fields")")
                    if clears > 0 {
                        Text("· \(clears) to clear").foregroundStyle(.orange)
                    }
                }
            }
            .font(.callout)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Fields to Apply")
        .help("Fields to Apply")
        .popover(isPresented: $showingSummary, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Fields to Apply").font(.headline)
                if applied.isEmpty {
                    Text("No fields will change.").foregroundStyle(.secondary)
                } else {
                    let patch = template.xmpPatch
                    let clears = Set(CaptionTemplateSummary(patch).clearedTemplateFields)
                    let slotSummary = supplementalSlotSummary(patch.supplementalCategoryEdits)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(applied) { field in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(field.title)
                                        if field == .iptc(.supplementalCategories), let slotSummary {
                                            Text(slotSummary).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if fields.gps.contains(field) {
                                        Text("Use GPS").foregroundStyle(.secondary)
                                    } else if fields.derived.contains(field) {
                                        Text("From location rules").foregroundStyle(.secondary)
                                    } else if clears.contains(field) {
                                        Text("Clear").foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .frame(height: min(CGFloat(applied.count * 25 + (slotSummary == nil ? 0 : 16)), 290))
                }
            }
            .padding(14)
            .frame(width: 300)
            .modifier(ReviewWindowSurface(color: ReviewTheme.sidebar))
        }
    }

    private func supplementalSlotSummary(_ edits: [SupplementalCategorySlot: XMPChange<String>]) -> String? {
        guard !edits.isEmpty else { return nil }
        let replaced = SupplementalCategorySlot.allCases.filter { slot in
            if case .set = edits[slot] { return true }
            return false
        }
        let cleared = SupplementalCategorySlot.allCases.filter { edits[$0] == .clear }
        func describe(_ action: String, _ slots: [SupplementalCategorySlot]) -> String? {
            guard !slots.isEmpty else { return nil }
            let numbers = slots.map { $0.rawValue.formatted() }.joined(separator: ", ")
            return "\(action) \(slots.count == 1 ? "slot" : "slots") \(numbers)"
        }
        return [describe("Set", replaced), describe("Clear", cleared)].compactMap { $0 }.joined(separator: " · ")
    }
}

extension MetadataTemplateField {
    var catalogGroup: IPTCFieldGroup {
        switch self {
        case .common(.caption), .common(.headline), .common(.keywords): .editorial
        case .common(.creator), .common(.credit): .creatorContact
        case .common(.copyright): .rightsAndLicensing
        case .iptc(let field): field.group
        case .rating, .xmpLabel: .review
        }
    }

    var searchText: String {
        let aliases = switch self {
        case .common(.creator): "photographer byline author maker creator"
        case .common(.copyright): "rights notice copyright holder"
        case .common(.credit): "credit line"
        case .iptc(.objectTitle): "title object name"
        default: ""
        }
        return "\(title) \(aliases) \(catalogGroup.title)"
    }
}
