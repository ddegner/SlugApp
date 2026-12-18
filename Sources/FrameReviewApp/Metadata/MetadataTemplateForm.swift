import FrameReviewCore
import SwiftUI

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
    let workspace: Workspace
    let window: ReviewWindow
    @Binding var template: CaptionTemplate
    let fields: BatchTemplateFields
    let inherited: Set<MetadataTemplateField>

    var body: some View {
        TemplateFieldSections(workspace: workspace, location: .batch, window: window,
                              layout: fields.layout, checked: fields.checked) { field in
            if field == .iptc(.locationAttribution), fields.derived.contains(field) {
                LabeledContent(field.title) { Text("From location rules").foregroundStyle(.secondary) }
                    .font(.caption)
            } else if let location = field.gpsField {
                let row = MetadataLocationField(
                    field: location, state: template.locationState(for: location), lookupEnabled: fields.lookupAllowed,
                    allowsGPS: template.allowsBatchGPS, keepsIncoming: template.ingestPreservedFields?.contains(field) == true
                ) { template.editLocation(location, $0) }
                row.contextMenu { row.actions }
            } else {
                MetadataRuleRow(template: $template, field: field, inherited: inherited.contains(field),
                                derived: fields.derived.contains(field))
            }
        }
    }
}

/// Keep entry controls and rule menus identical wherever a template is edited.
struct MetadataRuleRow: View {
    @Binding var template: CaptionTemplate
    let field: MetadataTemplateField
    var inherited = false
    var derived = false
    var sample: String?
    @State private var revision = 0

    var body: some View {
        MetadataAssignmentField(field: field, template: template, sample: sample) {
            MetadataTemplateFieldRow(template: $template, field: field, checkboxTint: .init(nsColor: .systemGray),
                                     showsKeywordAppend: false, derived: derived)
                .id(revision)
            if inherited {
                Text("Creator Details").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            let kept = template.ingestPreservedFields?.contains(field) == true
            Button(kept ? "Use Assignment Value" : "Keep Incoming") {
                template.setBatchRule(kept ? .useAssignmentValue : .keepIncoming, for: field)
                revision += 1
            }
            Button("Clear") {
                template.setBatchRule(.clear, for: field)
                revision += 1
            }
            if !kept && (field == .common(.keywords) || field == .iptc(.hierarchicalKeywords)) {
                Toggle("Append", isOn: Binding(
                    get: { template.templateKeywordAppends(field) },
                    set: { template.setTemplateKeywordAppend($0, for: field) }
                ))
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
                if let sample, field != .common(.caption),
                   !(field == .iptc(.dateCreated) && template.iptcAction(for: .dateCreated) == .captureTime),
                   sample != template.xmpPatch.ingestDisplayValue(for: field) {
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
    @ViewBuilder let row: (MetadataTemplateField) -> Row

    init(_ fields: [MetadataTemplateField],
         @ViewBuilder row: @escaping (MetadataTemplateField) -> Row) {
        self.fields = fields
        self.row = row
    }

    var body: some View {
        InspectorFieldLayout(minimumColumnWidth: 244, verticalSpacing: 5) {
            ForEach(fields) { field in
                row(field).frame(maxWidth: .infinity, alignment: .leading)
            }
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
    var showsCaptureTimeHelp = true
    var derived = false
    @State private var textInput: String?

    private var editsSupplementalSlots: Bool {
        field == .iptc(.supplementalCategories) && template.supplementalCategorySlotMode
    }

    var body: some View {
        let isLocation = field.gpsField != nil
        MetadataApplyField(
            title: field.title, applies: Binding(
                get: { template.isTemplateFieldChecked(field) },
                set: { template.setTemplateFieldChecked($0, for: field) }
            ), checkboxTint: checkboxTint, checkboxEnabled: !(editsSupplementalSlots || isLocation) || template.canApply(field),
            applyHelp: isLocation ? "Enter a value to apply \(field.title)."
                : template.checkedPlaceholders.contains(field) ? "Apply this field when filled. Leave it blank to keep the existing value."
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
            if showsKeywordAppend && (field == .common(.keywords) || field == .iptc(.hierarchicalKeywords)) {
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

    // AppKit can send the displayed text back to the binding on focus loss.
    // A Tab press must never check a dormant rule or turn a placeholder into a clear.
    private var textBinding: Binding<String> {
        func displayed() -> String {
            if let textInput { return textInput }
            if template.isExplicitClear(field) { return "" }
            switch field {
            case .common(.keywords): return template.keywords.joined(separator: ", ")
            case .common(let common): return template[keyPath: common.text]
            case .xmpLabel:
                if case .set(let value) = template.xmpLabel { return value }
                return ""
            default: return ""
            }
        }
        return Binding(get: displayed, set: { text in
            guard text != displayed() else { return }
            textInput = text
            if case .common(let common) = field { template.editTemplateText(text, for: common) }
            else { template.editTemplateXMPLabel(text) }
        })
    }

    @ViewBuilder
    private var fieldInput: some View {
        switch field {
        case .common(.keywords):
            TextField(field.title, text: textBinding, prompt: Text(verbatim: placeholder ?? "Separate keywords with commas"), axis: .vertical)
                .lineLimit(1...3)
                .metadataTemplateTextFieldStyle()
                .accessibilityLabel(field.title)
        case .common(let common):
            TextField(field.title, text: textBinding, prompt: Text(verbatim: placeholder ?? ""), axis: common == .caption ? .vertical : .horizontal)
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
            let operation = template.iptcAction(for: iptc)
            if iptc == .dateCreated { dateSourcePicker }
            if operation != .captureTime || showsCaptureTimeHelp {
                IPTCFieldsEditor(value: { template.iptcValue(for: $0) },
                                 edit: { template.editTemplateIPTC($1, for: $0) },
                                 templateOperation: operation,
                                 visibleField: iptc, showsFieldTitle: false, placeholder: placeholder)
            }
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
            TextField(field.title, text: textBinding, prompt: Text(""))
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
        let applied = MetadataTemplateField.allCases.filter(fields.applied.contains)
        Button {
            showingSummary.toggle()
        } label: {
            let clears = CaptionTemplateSummary(template.xmpPatch).clearedTemplateFields.count
            Image(systemName: "checklist")
                .foregroundStyle(clears > 0 ? Color.orange : Color.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Fields to Apply")
        .help("Review the checked fields and any related location metadata.")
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
        case .iptc(.personsShown): "people person in image names"
        case .iptc(.sublocation): "venue"
        case .iptc(.dateCreated): "IPTC date taken"
        case .iptc(.jobIdentifier): "job id transmission reference"
        case .iptc(.instructions): "special instructions"
        case .common(.caption): "description"
        case .common(.keywords): "tags"
        default: ""
        }
        return "\(displayTitle) \(aliases) \(catalogGroup.title)"
    }
}
