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
    @State private var showingFields = false

    var body: some View {
        HStack {
            Text(title).font(.title2.bold())
            Spacer()
            InspectorEditButton(title: "Customize Fields") { showingFields = true }
        }
        .sheet(isPresented: $showingFields) {
            MetadataTemplateFieldChooser(layout: $layout)
        }
    }
}

struct MetadataTemplateSelector<Commands: View>: View {
    let name: String
    let edited: Bool
    @ViewBuilder let commands: () -> Commands

    var body: some View {
        Menu(content: commands) {
            HStack(spacing: 5) {
                Text(verbatim: name).lineLimit(1)
                if edited {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 150, alignment: .leading)
        }
        .accessibilityLabel("Template")
        .accessibilityValue(edited ? "\(name), edited" : name)
        .help(edited ? "\(name) has unsaved changes" : "Choose a metadata template")
    }
}

struct MetadataTemplateForm: View {
    @Binding var template: CaptionTemplate
    let layout: MetadataTemplateLayout
    var showsPhotoMechanicExportRules = false
    @State private var assignmentExpanded = true
    @State private var defaultsExpanded = false

    var body: some View {
        Form {
            section(.assignment, isExpanded: $assignmentExpanded)
            section(.savedDefaults, isExpanded: $defaultsExpanded)
        }
        .formStyle(.grouped)
        .frame(height: 440)
    }

    private func section(_ section: MetadataTemplateSection, isExpanded: Binding<Bool>) -> some View {
        let fields = layout.fields(in: section)
        let applied = Set(template.appliedFields)
        let activeCount = fields.filter { applied.contains($0) }.count
        return Section {
            DisclosureGroup(isExpanded: isExpanded) {
                if fields.isEmpty {
                    Text("Use Customize Fields to add fields.")
                        .foregroundStyle(.secondary)
                }
                ForEach(fields) { field in
                    MetadataTemplateFieldRow(template: $template, field: field)
                }
                if showsPhotoMechanicExportRules, fields.contains(.common(.keywords)), needsBothKeywordActions {
                    Text("Photo Mechanic XMP export needs Replace or Clear for both keyword fields.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } label: {
                HStack {
                    Text(section.title).font(.headline)
                    Spacer()
                    Text("\(activeCount) to apply")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var needsBothKeywordActions: Bool {
        let flat = template.action(for: .keywords)
        let hierarchy = template.iptcAction(for: .hierarchicalKeywords)
        let flatReplaces = template.isApplied(.common(.keywords)) && (flat == .replace || flat == .clear)
        let hierarchyReplaces = template.isApplied(.iptc(.hierarchicalKeywords)) && (hierarchy == .set || hierarchy == .clear)
        return flatReplaces != hierarchyReplaces
    }
}

private struct MetadataTemplateFieldRow: View {
    @Binding var template: CaptionTemplate
    let field: MetadataTemplateField

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Toggle("Apply \(field.title)", isOn: Binding(
                    get: { template.isApplied(field) },
                    set: { template.setApplied($0, for: field) }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help("Include \(field.title) when applying this template")
                .disabled(!template.canApply(field))
                Text(field.title)
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Spacer(minLength: 4)
                operationMenu
            }
            fieldInput
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var operationMenu: some View {
        switch field {
        case .common(let common):
            let action = template.action(for: common)
            menu(common.actions.filter { $0 != .leaveAsIs }, title: \.rawValue,
                 current: action == .leaveAsIs || action == .replace ? nil : action.rawValue) { choice in
                template.chooseTextAction(choice, for: common)
            }
        case .iptc(let iptc):
            let action = template.iptcAction(for: iptc)
            menu(IPTCTemplateAction.choices(for: iptc).filter { $0 != .leaveAsIs }, title: {
                iptc == .hierarchicalKeywords && $0 == .set ? "Replace" : $0.rawValue
            }, current: action == .leaveAsIs || action == .set ? nil : action.rawValue) { choice in
                template.chooseExtendedAction(choice, for: iptc)
            }
        case .xmpLabel:
            let clearing = template.xmpLabel == .clear
            menu([CaptionTemplateAction.replace, .clear], title: \.rawValue,
                 current: clearing ? "Clear" : nil) { choice in
                if choice == .clear {
                    template.clearXMPLabel()
                } else if clearing {
                    template.xmpLabel = nil
                }
            }
        case .rating:
            EmptyView()
        }
    }

    private func menu<Action: Hashable>(
        _ actions: [Action], title: @escaping (Action) -> String, current: String?, select: @escaping (Action) -> Void
    ) -> some View {
        Menu {
            ForEach(actions, id: \.self) { item in
                Button(title(item)) { select(item) }
            }
        } label: {
            if let current { Text(current) }
            else { Image(systemName: "ellipsis.circle") }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(current == nil ? .hidden : .visible)
        .fixedSize()
        .accessibilityLabel("Action for \(field.title)")
        .help("Choose how to apply \(field.title)")
    }

    @ViewBuilder
    private var fieldInput: some View {
        switch field {
        case .common(.keywords):
            if template.action(for: .keywords) != .clear {
                IPTCListRows(entryName: "Keyword", prompt: "Separate keywords with commas", values: Binding(
                    get: { template.keywords }, set: { template.editKeywords($0) }
                ), showsEmptyEntry: true, splitsKeywordsOnComma: true)
            }
        case .common(let common):
            let action = template.action(for: common)
            if action != .clear {
                TextField(field.title, text: Binding(
                    get: { template[keyPath: common.text] },
                    set: { template.editText($0, for: common) }
                ), prompt: Text(""),
                          axis: common == .caption ? .vertical : .horizontal)
                    .lineLimit(common == .caption ? 2...4 : 1...1)
                    .textFieldStyle(.roundedBorder)
                if common == .caption, action == .prefix || action == .append {
                    Text("Include any spaces or line breaks between the captions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        case .iptc(.hierarchicalKeywords):
            if template.iptcAction(for: .hierarchicalKeywords) != .clear {
                IPTCListRows(entryName: "Keyword Path", prompt: "Parent|Child", values: Binding(get: {
                    if case .list(let paths) = template.iptcValue(for: .hierarchicalKeywords) { return paths }
                    return []
                }, set: { template.editExtendedValue(.list($0), for: .hierarchicalKeywords) }), showsEmptyEntry: true)
            }
        case .iptc(let iptc):
            let action = template.iptcAction(for: iptc)
            if action != .clear {
                IPTCFieldsEditor(value: { template.iptcValue(for: $0) },
                                 edit: { template.editExtendedValue($1, for: $0) },
                                 templateOperation: action, visibleField: iptc, showsFieldTitle: false)
            }
        case .rating:
            Picker("Rating", selection: Binding(get: { template.rating }, set: { template.editRating($0) })) {
                Text("Choose Rating").tag(nil as Int?)
                Text("Unrated").tag(0 as Int?)
                ForEach(1...5, id: \.self) { number in
                    Text("\(number) \(number == 1 ? "star" : "stars")").tag(number as Int?)
                }
            }
            .labelsHidden()
        case .xmpLabel:
            if template.xmpLabel != .clear {
                TextField(field.title, text: Binding(get: {
                    if case .set(let value) = template.xmpLabel { return value }
                    return ""
                }, set: { template.editXMPLabel($0) }), prompt: Text(""))
                    .textFieldStyle(.roundedBorder)
            }
        }
    }
}

struct MetadataTemplateApplySummary: View {
    let template: CaptionTemplate
    let layout: MetadataTemplateLayout
    @State private var showingSummary = false

    var body: some View {
        let fields = template.appliedFields
        let hidden = fields.filter { layout.section(for: $0) == nil }
        let visible = fields.filter { layout.section(for: $0) != nil }
        Button {
            showingSummary.toggle()
        } label: {
            Text("\(fields.count) \(fields.count == 1 ? "field" : "fields") to apply")
            if !hidden.isEmpty {
                Text("· \(hidden.count) hidden").foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .help("Review the fields that will change")
        .popover(isPresented: $showingSummary, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Fields to Apply").font(.headline)
                if fields.isEmpty {
                    Text("No fields will change.").foregroundStyle(.secondary)
                } else {
                    let clears = Set(CaptionTemplateSummary(template.xmpPatch).clearedFields)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(hidden + visible) { field in
                                HStack {
                                    Text(field.title)
                                    Spacer()
                                    if template.isExplicitClear(field) || clears.contains(field.clearSummaryTitle) {
                                        Text("Clear").foregroundStyle(.secondary)
                                    }
                                    if layout.section(for: field) == nil {
                                        Image(systemName: "eye.slash")
                                            .accessibilityLabel("Hidden")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .frame(height: min(CGFloat(fields.count * 25), 290))
                }
            }
            .padding(14)
            .frame(width: 300)
        }
    }
}

private struct MetadataTemplateFieldChooser: View {
    @Binding var layout: MetadataTemplateLayout
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = MetadataTemplateField.allCases.filter { field in
            search.isEmpty || field.searchText.localizedStandardContains(search)
        }
        VStack(alignment: .leading, spacing: 10) {
            Text("Customize Fields").font(.headline)
            TextField("Find fields", text: $query, prompt: Text("Search fields"))
                .textFieldStyle(.roundedBorder)
            if fields.isEmpty {
                ContentUnavailableView("No matching fields", systemImage: "magnifyingglass")
            } else {
                List {
                    ForEach(IPTCFieldGroup.allCases, id: \.self) { group in
                        let grouped = fields.filter { $0.catalogGroup == group }
                        if !grouped.isEmpty {
                            Section(group.title) {
                                ForEach(grouped) { field in
                                    Picker(field.title, selection: Binding(
                                        get: { layout.section(for: field) },
                                        set: { layout.setSection($0, for: field) }
                                    )) {
                                        Text("Assignment").tag(MetadataTemplateSection.assignment as MetadataTemplateSection?)
                                        Text("Saved Defaults").tag(MetadataTemplateSection.savedDefaults as MetadataTemplateSection?)
                                        Text("Hidden").tag(nil as MetadataTemplateSection?)
                                    }
                                    .pickerStyle(.menu)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
            HStack {
                Button("Restore Defaults") { layout = .standard }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 460, height: 420)
    }
}

private extension MetadataTemplateField {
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

    var clearSummaryTitle: String {
        switch self {
        case .common(let field): field.title
        case .iptc(let field): field.title
        case .rating: "Rating"
        default: title
        }
    }
}
