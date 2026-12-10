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

struct MetadataTemplateHeader: View {
    let title: String
    @Binding var layout: MetadataTemplateLayout
    let requiredFields: Set<MetadataTemplateField>
    @State private var showingFields = false

    var body: some View {
        HStack {
            Text(title).font(.title2.bold())
            Spacer()
            InspectorEditButton(title: "Customize Fields") { showingFields = true }
        }
        .sheet(isPresented: $showingFields) {
            MetadataTemplateFieldChooser(layout: $layout, requiredFields: requiredFields)
                .modifier(ReviewWindowSurface())
        }
    }
}

struct MetadataTemplateSelector<Commands: View>: View {
    let name: String
    let edited: Bool
    @ViewBuilder let commands: () -> Commands

    var body: some View {
        Menu(content: commands) {
            Text(verbatim: name)
                .lineLimit(1)
                .frame(maxWidth: 150, alignment: .leading)
        }
        .accessibilityLabel("Template")
        .accessibilityValue(edited ? "\(name), edited" : name)
        .help(edited ? "\(name) has unsaved changes" : "Choose a metadata template")
    }
}

struct MetadataTemplateForm: View {
    @Binding var template: CaptionTemplate
    let fields: BatchTemplateFields
    var twoColumns = false
    @State private var assignmentExpanded = true
    @State private var defaultsExpanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                section(.assignment, isExpanded: $assignmentExpanded)
                Divider()
                section(.savedDefaults, isExpanded: $defaultsExpanded)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0))
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 440)
    }

    private func section(_ section: MetadataTemplateSection, isExpanded: Binding<Bool>) -> some View {
        let rows = fields.layout.fields(in: section)
        let applying = rows.count(where: fields.applied.contains)
        return DisclosureGroup(isExpanded: isExpanded) {
            VStack(alignment: .leading, spacing: 5) {
                if rows.isEmpty {
                    Text("Use Customize Fields to add fields.")
                        .foregroundStyle(.secondary)
                }
                MetadataTemplateRows(template: $template, fields: rows, derived: fields.derived,
                                     lookupAllowed: fields.lookupAllowed, twoColumns: twoColumns)
            }
            .padding(.vertical, 4)
        } label: {
            HStack {
                Text(section.title).font(.headline)
                if !isExpanded.wrappedValue, applying > 0 {
                    Text("\(applying) to apply").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct MetadataTemplateRows: View {
    @Binding var template: CaptionTemplate
    let fields: [MetadataTemplateField]
    let derived: Set<MetadataTemplateField>
    let lookupAllowed: Bool
    var twoColumns = false

    var body: some View {
        if twoColumns {
            MetadataFieldsGrid(fields, row: row)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(fields, content: row)
            }
        }
    }

    @ViewBuilder private func row(_ field: MetadataTemplateField) -> some View {
        if field == .iptc(.locationAttribution), derived.contains(field) {
            LabeledContent(field.title) { Text("From location rules").foregroundStyle(.secondary) }
                .font(.caption)
                .padding(.vertical, 3)
        } else {
            MetadataTemplateFieldRow(template: $template, field: field, offersGPS: true,
                                     lookupAllowed: lookupAllowed, derived: derived.contains(field))
        }
    }
}

/// Lays out metadata fields in reading order, two to a row when there is room.
/// Every row is built, so Tab reaches fields that are scrolled out of view.
struct MetadataFieldsGrid<Data: RandomAccessCollection, Row: View>: View where Data.Element: Identifiable {
    let items: Data
    @ViewBuilder let row: (Data.Element) -> Row
    @State private var fitsTwoColumns = false

    init(_ items: Data, @ViewBuilder row: @escaping (Data.Element) -> Row) {
        self.items = items
        self.row = row
    }

    var body: some View {
        let columns = fitsTwoColumns ? 2 : 1
        let elements = Array(items)
        let rows = stride(from: 0, to: elements.count, by: columns).map { Array(elements[$0..<min($0 + columns, elements.count)]) }
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 5) {
            ForEach(rows, id: \.first?.id) { cells in
                GridRow {
                    ForEach(cells) { item in
                        row(item).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if cells.count < columns {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width >= 500
        } action: { fitsTwoColumns = $0 }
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
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .ingestMetadataTabStop()
        case .common(let common):
            TextField(field.title, text: Binding(
                get: { textInput ?? (template.isExplicitClear(field) ? "" : template[keyPath: common.text]) },
                set: {
                    textInput = $0
                    template.editTemplateText($0, for: common)
                }
            ), prompt: Text(verbatim: placeholder ?? ""), axis: common == .caption ? .vertical : .horizontal)
                .lineLimit(common == .caption ? 2...4 : 1...1)
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .ingestMetadataTabStop()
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
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .ingestMetadataTabStop()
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
                    .textFieldStyle(.roundedBorder)
                    .reviewInputOutline()
                    .ingestMetadataTabStop([1, slot.rawValue])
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
            Image(systemName: "checklist")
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

struct MetadataTemplateFieldChooser: View {
    @Binding var layout: MetadataTemplateLayout
    var requiredFields: Set<MetadataTemplateField> = []
    var allowsReordering = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""

    private var visibleLayout: MetadataTemplateLayout { layout.including(requiredFields) }

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = MetadataTemplateField.allCases.filter { field in
            (field != .iptc(.locationAttribution) || requiredFields.contains(field)) &&
            (search.isEmpty || field.searchText.localizedStandardContains(search))
        }
        let catalogFields = allowsReordering ? fields.filter { visibleLayout.section(for: $0) == nil } : fields
        VStack(alignment: .leading, spacing: 10) {
            Text("Customize Fields").font(.headline)
            TextField("Find fields", text: $query, prompt: Text("Search fields"))
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
            if fields.isEmpty {
                ContentUnavailableView("No matching fields", systemImage: "magnifyingglass")
            } else {
                List {
                    if allowsReordering {
                        orderedSections(matching: Set(fields), canReorder: search.isEmpty)
                    }
                    ForEach(IPTCFieldGroup.allCases, id: \.self) { group in
                        let grouped = catalogFields.filter { $0.catalogGroup == group }
                        if !grouped.isEmpty {
                            Section(group.title) {
                                ForEach(grouped) { field in
                                    visibilityPicker(field)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
            }
            HStack {
                Button("Restore Defaults") { layout = .standard }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: allowsReordering ? 500 : 460, height: 420)
    }

    private func orderedSections(matching fields: Set<MetadataTemplateField>, canReorder: Bool) -> some View {
        ForEach(MetadataTemplateSection.allCases) { section in
            let order = visibleLayout.fields(in: section)
            let visible = order.filter { fields.contains($0) }
            if !visible.isEmpty {
                Section(section.title) {
                    ForEach(visible) { field in
                        HStack(spacing: 8) {
                            visibilityPicker(field)
                            if canReorder, layout.section(for: field) != nil {
                                moveButton(field, offset: -1, enabled: order.first != field)
                                moveButton(field, offset: 1, enabled: order.last != field)
                            }
                        }
                    }
                }
            }
        }
    }

    private func visibilityPicker(_ field: MetadataTemplateField) -> some View {
        Picker(field.title, selection: Binding(
            get: { visibleLayout.section(for: field) },
            set: { section in
                guard section != nil || !requiredFields.contains(field) else { return }
                layout.setSection(section, for: field)
            }
        )) {
            ForEach(MetadataTemplateSection.allCases) { section in
                Text(section.title).tag(section as MetadataTemplateSection?)
            }
            if !requiredFields.contains(field) {
                Text("Hidden").tag(nil as MetadataTemplateSection?)
            }
        }
        .pickerStyle(.menu)
    }

    private func moveButton(_ field: MetadataTemplateField, offset: Int, enabled: Bool) -> some View {
        let name = "Move \(field.title) \(offset < 0 ? "up" : "down")"
        return Button(name, systemImage: offset < 0 ? "arrow.up" : "arrow.down") {
            layout.move(field, by: offset)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help(name)
        .disabled(!enabled)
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
