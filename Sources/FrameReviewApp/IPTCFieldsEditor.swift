import FrameReviewCore
import SwiftUI

struct IPTCEditTarget: Hashable {
    let field: IPTCField
    var row: Int? = nil
    var member: IPTCRecordField? = nil
}

struct IPTCEditableRows<Entry> {
    private(set) var placeholder: Entry?

    mutating func addPlaceholder(_ entry: Entry) {
        if placeholder == nil { placeholder = entry }
    }

    func entry(at index: Int, in entries: [Entry]) -> Entry? {
        if entries.indices.contains(index) { return entries[index] }
        return index == entries.count ? placeholder : nil
    }

    fileprivate mutating func replace(
        _ entry: Entry, at index: Int, in entries: [Entry], populatedEntry: (Entry) -> Entry?
    ) -> [Entry]? {
        if entries.indices.contains(index) {
            var updated = entries
            updated[index] = entry
            return updated
        }
        guard index == entries.count, placeholder != nil else { return nil }
        guard let populated = populatedEntry(entry) else {
            placeholder = entry
            return nil
        }
        placeholder = nil
        return entries + [populated]
    }

    mutating func remove(at index: Int, from entries: [Entry], count: Int = 1) -> [Entry]? {
        guard entries.indices.contains(index) else {
            if index == entries.count { placeholder = nil }
            return nil
        }
        guard count <= entries.count - index else { return nil }
        var updated = entries
        updated.removeSubrange(index..<(index + count))
        return updated
    }
}

struct IPTCKeywordRowInput {
    let text: String
    let index: Int
    let words: [String]

    init(_ text: String, at index: Int) {
        self.text = text
        self.index = index
        words = FlatKeywordInput.split(text)
    }

    var replacement: [String] { words.isEmpty ? [""] : words }
    var count: Int { max(1, words.count) }

    func hidesRow(_ row: Int) -> Bool {
        row > index && row < index + count
    }

    func matches(_ entries: [String]) -> Bool {
        guard entries.indices.contains(index), count <= entries.count - index else { return false }
        return entries[index..<(index + count)].elementsEqual(replacement) { $0.utf8.elementsEqual($1.utf8) }
    }
}

extension IPTCEditableRows where Entry == String {
    mutating func editEntry(_ text: String, at index: Int, in entries: [String]) -> [String]? {
        replace(text, at: index, in: entries) {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
    }

    mutating func editKeywords(
        _ input: IPTCKeywordRowInput, in entries: [String], replacing previous: IPTCKeywordRowInput? = nil
    ) -> [String]? {
        let index = input.index
        if entries.indices.contains(index) {
            let count = if let previous, previous.index == index, previous.matches(entries) { previous.count } else { 1 }
            var updated = entries
            updated.replaceSubrange(index..<(index + count), with: input.replacement)
            return updated
        }
        guard index == entries.count, placeholder != nil else { return nil }
        guard !input.words.isEmpty else {
            placeholder = input.text
            return nil
        }
        placeholder = nil
        return entries + input.words
    }
}

extension IPTCEditableRows where Entry == IPTCRecord {
    mutating func editMember(
        _ member: IPTCRecordField, to value: IPTCValue, in entries: [IPTCRecord], at index: Int
    ) -> [IPTCRecord]? {
        guard var row = entry(at: index, in: entries) else { return nil }
        row.fields[member] = value == member.kind.emptyValue ? nil : value
        return replace(row, at: index, in: entries) { candidate in
            let populated = candidate.fields.compactMapValues { value -> IPTCValue? in
                switch value {
                case .text(let text):
                    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
                case .list(let entries):
                    let items = entries.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    return items.isEmpty ? nil : .list(items)
                case .records:
                    return nil
                }
            }
            return populated.isEmpty ? nil : IPTCRecord(fields: populated)
        }
    }
}

private struct PhotoMechanicMarkChoice: Identifiable {
    let value: String
    let label: String
    var id: String { value }

    static let colorClasses = [Self(value: "0", label: "Unclassified")]
        + (1...8).map { Self(value: String($0), label: "Class \($0)") }
    static let tags = [
        Self(value: "False", label: "Untagged"),
        Self(value: "True", label: "Tagged")
    ]
}

private struct IPTCControlledValueEditor: View {
    private enum Selection: Hashable {
        case value(String)
        case custom
    }

    let title: String
    let target: IPTCEditTarget
    let values: [IPTCControlledValue]
    @Binding var uri: String
    let focus: FocusState<IPTCEditTarget?>.Binding?
    @State private var showsCustomEditor = false
    @State private var customURI = ""
    @FocusState private var pickerFocus: IPTCEditTarget?
    @FocusState private var customFieldFocused: Bool

    var body: some View {
        Picker(title, selection: selection) {
            Text("Unset").tag(Selection.value(""))
            ForEach(values) { value in
                Text(value.label).tag(Selection.value(value.uri))
            }
            if !uri.isEmpty, !values.contains(where: { $0.uri == uri }) {
                Text(verbatim: uri).tag(Selection.value(uri))
            }
            Divider()
            Text("Custom URI…").tag(Selection.custom)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .help(uri.isEmpty ? title : uri)
        .focusable()
        .focused(focus ?? $pickerFocus, equals: target)
        .popover(isPresented: $showsCustomEditor, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                TextField("Custom URI", text: $customURI, prompt: Text("Absolute URI"))
                    .textFieldStyle(.roundedBorder)
                    .focused($customFieldFocused)
                    .onSubmit { applyCustomURI() }
                HStack {
                    Spacer()
                    Button("Cancel") { showsCustomEditor = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Use URI", action: applyCustomURI)
                        .disabled(!canUseCustomURI)
                }
            }
            .padding(12)
            .frame(width: 330)
            .defaultFocus($customFieldFocused, true)
        }
    }

    private var selection: Binding<Selection> {
        Binding(get: { .value(uri) }, set: { selection in
            switch selection {
            case .value(let chosenURI):
                (focus ?? $pickerFocus).wrappedValue = target
                uri = chosenURI
            case .custom:
                customURI = uri
                showsCustomEditor = true
            }
        })
    }

    private var canUseCustomURI: Bool {
        URL(string: customURI, encodingInvalidCharacters: false)?.scheme != nil
    }

    private func applyCustomURI() {
        guard canUseCustomURI else { return }
        uri = customURI
        showsCustomEditor = false
        (focus ?? $pickerFocus).wrappedValue = target
    }
}

struct IPTCFieldsEditor: View {
    var value: (IPTCField) -> IPTCValue?
    var edit: (IPTCField, IPTCValue) -> Void
    var templateOperation: ((IPTCField) -> IPTCTemplateAction)? = nil
    var changeOperation: ((IPTCField, IPTCTemplateAction) -> Void)? = nil
    var activeTemplateOperations = 0
    var focus: FocusState<IPTCEditTarget?>.Binding? = nil
    var captureID: String? = nil
    var labelInset: CGFloat = 0
    var visibleField: IPTCField? = nil
    @State private var group: IPTCFieldGroup = .editorial
    @State private var recordRows: [IPTCField: IPTCEditableRows<IPTCRecord>] = [:]

    var body: some View {
        Group {
            if let visibleField {
                fieldEditor(visibleField, title: InspectorField.iptc(visibleField).title)
            } else {
                IPTCDisclosureGroup("More IPTC Fields", activeOperations: activeTemplateOperations) {
                    Picker("Field Group", selection: $group) {
                        ForEach(IPTCFieldGroup.allCases.filter { templateOperation == nil || $0 != .review }, id: \.self) { group in
                            Text(group.title).tag(group)
                        }
                    }
                    .padding(.horizontal, labelInset)
                    ForEach(IPTCField.fields(in: group).filter { templateOperation == nil || $0 != .hierarchicalKeywords },
                            id: \.self) { field in
                        fieldEditor(field, title: field.title)
                    }
                }
            }
        }
        .onChange(of: captureID) { _, _ in recordRows.removeAll() }
    }

    private func fieldEditor(_ field: IPTCField, title: String) -> some View {
        let operation = templateOperation?(field)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                if let operation, let changeOperation {
                    IPTCTemplateActionMenu(field: field, operation: operation) {
                        changeOperation(field, $0)
                    }
                }
            }
            .padding(.horizontal, labelInset)
            if operation == .captureTime {
                Text("Frames without a capture time keep their Date Created.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if operation == .fixedDay {
                fixedDayInput(field)
            } else if operation == .today {
                Text("Uses today’s local date and keeps each frame’s available time of day.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                switch field.kind {
                case .orderedRecords, .unorderedRecords:
                    recordEditor(field)
                case .unorderedList where field == .personsShown && operation != nil:
                    if operation != .clear {
                        IPTCListRows(entryName: "Person", prompt: "Name", values: Binding(get: {
                            if case .list(let entries) = value(field) { return entries }
                            return []
                        }, set: { edit(field, .list($0)) }))
                    }
                default:
                    input(title, kind: field.kind, target: IPTCEditTarget(field: field),
                          get: { value(field) }, set: { edit(field, $0) })
                }
            }
        }
    }

    private func fixedDayInput(_ field: IPTCField) -> some View {
        let day = Binding(get: {
            if case .text(let value) = value(field) { return value }
            return ""
        }, set: { edit(field, .text($0)) })
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Fixed Date", text: day, prompt: Text("YYYY-MM-DD"))
                .textFieldStyle(.roundedBorder)
            if XMPDateCreatedSource.isValidFixedDay(day.wrappedValue) {
                Text("Keeps each frame’s time of day.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            } else {
                Text(CaptionTemplate.ValidationError.invalidFixedDay.localizedDescription)
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
        }
    }

    private func records(_ field: IPTCField) -> [IPTCRecord] {
        if case .records(let entries) = value(field) { return entries }
        return []
    }

    private func recordEditor(_ field: IPTCField) -> some View {
        let rows = recordRows[field, default: IPTCEditableRows()]
        let count = records(field).count + (rows.placeholder == nil ? 0 : 1)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(0..<count, id: \.self) { index in
                IPTCDisclosureGroup("Entry \(index + 1)") {
                    ForEach(field.recordFields, id: \.self) { member in
                        VStack(alignment: .leading, spacing: 3) {
                            if visibleField != nil {
                                Text(member.title)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, labelInset)
                            }
                            input(member.title, kind: member.kind, target: IPTCEditTarget(field: field, row: index, member: member), get: {
                                recordRows[field, default: IPTCEditableRows()].entry(at: index, in: records(field))?.fields[member]
                            }, set: { replacement in
                                let entries = records(field)
                                if let updated = recordRows[field, default: IPTCEditableRows()].editMember(
                                    member, to: replacement, in: entries, at: index
                                ) {
                                    edit(field, .records(updated))
                                }
                            })
                        }
                    }
                    Button("Remove Entry", role: .destructive) {
                        let entries = records(field)
                        if let updated = recordRows[field, default: IPTCEditableRows()].remove(at: index, from: entries) {
                            edit(field, .records(updated))
                        }
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, labelInset)
                }
            }
            Button("Add Entry", systemImage: "plus") {
                recordRows[field, default: IPTCEditableRows()].addPlaceholder(IPTCRecord())
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, labelInset)
            .disabled(rows.placeholder != nil || count >= (field.maximumRecordCount ?? Int.max))
            .accessibilityLabel("Add entry to \(field.title)")
        }
    }

    @ViewBuilder
    private func input(
        _ title: String, kind: IPTCFieldKind, target: IPTCEditTarget,
        get: @escaping () -> IPTCValue?, set: @escaping (IPTCValue) -> Void
    ) -> some View {
        let isList = kind == .orderedList || kind == .unorderedList
        let lines = isList || kind == .multilineText || kind == .localizedText
        let text = Binding<String>(get: {
            switch get() {
            case .text(let text): text
            case .list(let entries): entries.joined(separator: "\n")
            default: ""
            }
        }, set: {
            set(isList ? .list($0.isEmpty ? [] : $0.components(separatedBy: "\n")) : .text($0))
        })
        if target.field == .photoMechanicTag {
            Picker(title, selection: text) {
                Text("Empty").tag("")
                ForEach(PhotoMechanicMarkChoice.tags) { choice in
                    Text(choice.label).tag(choice.value)
                }
                if !["", "False", "True"].contains(text.wrappedValue) { Text(text.wrappedValue).tag(text.wrappedValue) }
            }
            .labelsHidden()
        } else if target.field == .photoMechanicColorClass {
            Picker(title, selection: text) {
                Text("Empty").tag("")
                ForEach(PhotoMechanicMarkChoice.colorClasses) { choice in
                    Text(choice.label).tag(choice.value)
                }
                if !text.wrappedValue.isEmpty, Int(text.wrappedValue).map({ (0...8).contains($0) }) != true {
                    Text(text.wrappedValue).tag(text.wrappedValue)
                }
            }
            .labelsHidden()
        } else if target.member == nil, !target.field.controlledValues.isEmpty {
            IPTCControlledValueEditor(title: title, target: target, values: target.field.controlledValues,
                                      uri: text, focus: focus)
        } else {
            let prompt: Text? = switch (isList, target.field) {
            case (true, _): Text("One entry per line")
            case (_, .captionWriter): Text("Separate names with semicolons")
            default: visibleField == nil ? nil : Text("")
            }
            let editor = TextField(title, text: text, prompt: prompt, axis: lines ? .vertical : .horizontal)
                .lineLimit(lines ? 2...5 : 1...1)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(title)
            if let focus { editor.focused(focus, equals: target) }
            else { editor }
        }
    }

}

struct IPTCTemplateActionMenu: View {
    let field: IPTCField
    let operation: IPTCTemplateAction
    let change: (IPTCTemplateAction) -> Void

    var body: some View {
        Menu {
            ForEach(IPTCTemplateAction.choices(for: field), id: \.self) { action in
                Button(title(for: action)) { change(action) }
            }
        } label: {
            Text(title(for: operation))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Template action for \(field.title)")
        .accessibilityValue(title(for: operation))
    }

    private func title(for action: IPTCTemplateAction) -> String {
        field == .hierarchicalKeywords && action == .set ? "Replace" : action.rawValue
    }
}

struct IPTCListRows: View {
    let entryName: String
    var prompt: String? = nil
    @Binding var values: [String]
    var showsEmptyEntry = false
    var focus: FocusState<Int?>.Binding? = nil
    var splitsKeywordsOnComma = false
    var addButtonInset: CGFloat = 0
    @State private var rows = IPTCEditableRows<String>()
    @State private var keywordInput: IPTCKeywordRowInput?
    @FocusState private var focusedRow: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            let count = values.count + (displayedRows.placeholder == nil ? 0 : 1)
            let input = currentKeywordInput
            ForEach((0..<count).filter { input?.hidesRow($0) != true }, id: \.self) { index in
                HStack(alignment: .firstTextBaseline) {
                    TextField("\(entryName) \(index + 1)", text: entry(at: index),
                              prompt: Text(prompt ?? entryName), axis: .vertical)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focused(rowFocus, equals: index)
                        .help(splitsKeywordsOnComma ? "Separate keywords with commas." : prompt ?? entryName)
                    if !showsEmptyEntry || !values.isEmpty {
                        Button {
                            remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(entryName) \(index + 1)")
                    }
                }
            }
            if !showsEmptyEntry || !values.isEmpty {
                Button("Add \(entryName)", systemImage: "plus") {
                    rows.addPlaceholder("")
                    rowFocus.wrappedValue = values.count
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, addButtonInset)
                .disabled(rows.placeholder != nil)
            }
        }
        .onChange(of: rowFocus.wrappedValue) { _, index in
            if keywordInput?.index != index { keywordInput = nil }
        }
        .onChange(of: values) { _, _ in
            if currentKeywordInput == nil { keywordInput = nil }
        }
    }

    private var rowFocus: FocusState<Int?>.Binding { focus ?? $focusedRow }

    private var currentKeywordInput: IPTCKeywordRowInput? {
        if let keywordInput, keywordInput.matches(values) { return keywordInput }
        return nil
    }

    private var displayedRows: IPTCEditableRows<String> {
        var displayed = rows
        if showsEmptyEntry, values.isEmpty { displayed.addPlaceholder("") }
        return displayed
    }

    private func entry(at index: Int) -> Binding<String> {
        Binding(get: {
            if let input = currentKeywordInput, input.index == index { return input.text }
            return displayedRows.entry(at: index, in: values) ?? ""
        }, set: { value in
            var edited = displayedRows
            let updated: [String]?
            if splitsKeywordsOnComma {
                let input = IPTCKeywordRowInput(value, at: index)
                updated = edited.editKeywords(input, in: values, replacing: keywordInput)
                // Keep the editor's text and caret intact while the model already holds the individual keywords.
                keywordInput = updated == nil ? nil : input
            } else {
                updated = edited.editEntry(value, at: index, in: values)
            }
            rows = edited
            if let updated { values = updated }
        })
    }

    private func remove(at index: Int) {
        let removed = currentKeywordInput.flatMap { $0.index == index ? $0.count : nil } ?? 1
        if rowFocus.wrappedValue.map({ $0 >= index }) == true { rowFocus.wrappedValue = nil }
        if let keywordInput, keywordInput.index >= index { self.keywordInput = nil }
        if let updated = rows.remove(at: index, from: values, count: removed) { values = updated }
    }
}

struct IPTCTemplateFields: View {
    @Binding var template: CaptionTemplate
    var activeOperations: Int? = nil

    var body: some View {
        IPTCFieldsEditor(
            value: { field in
                template.iptcValue(for: field)
            }, edit: { field, value in
                template.editIPTC(field, value: value)
            }, templateOperation: { template.iptcAction(for: $0) }, changeOperation: { field, action in
                template.setIPTCAction(action, for: field)
            }, activeTemplateOperations: activeOperations ?? CaptionTemplateSummary(template.xmpPatch).moreIPTCCount
        )
    }
}

struct TemplateReviewMarks: View {
    private enum MarkSelection: Hashable {
        case leaveAsIs
        case clear
        case unsupported
        case value(String)
    }

    @Binding var template: CaptionTemplate
    var activeOperations = 0

    var body: some View {
        IPTCDisclosureGroup("Review Marks", activeOperations: activeOperations) {
            Picker("Rating", selection: $template.rating) {
                Text("Leave As Is").tag(nil as Int?)
                Text("Unrated").tag(0 as Int?)
                ForEach(1...5, id: \.self) { number in
                    Text("\(number) \(number == 1 ? "star" : "stars")").tag(number as Int?)
                }
            }
            photoMechanicMark(.photoMechanicColorClass, choices: PhotoMechanicMarkChoice.colorClasses)
            photoMechanicMark(.photoMechanicTag, choices: PhotoMechanicMarkChoice.tags)
            HStack {
                TextField("XMP Label", text: Binding(get: {
                    if case .set(let value) = template.xmpLabel { return value }
                    return ""
                }, set: { text in
                    template.xmpLabel = text.isEmpty ? .clear : .set(text)
                }))
                Menu {
                    Button("Leave As Is") { template.xmpLabel = nil }
                    Button("Clear") { template.xmpLabel = .clear }
                } label: {
                    let status = switch template.xmpLabel {
                    case .clear: "Clear"
                    case .set: "Set"
                    default: "Leave As Is"
                    }
                    Text(status)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Template action for XMP Label")
            }
        }
    }

    private func photoMechanicMark(_ field: IPTCField, choices: [PhotoMechanicMarkChoice]) -> some View {
        let selection = Binding<MarkSelection>(get: {
            switch template.iptc[field] {
            case .set(.text(let value)): .value(value)
            case .set: .unsupported
            case .clear: .clear
            default: .leaveAsIs
            }
        }, set: { selection in
            switch selection {
            case .leaveAsIs: template.setIPTCAction(.leaveAsIs, for: field)
            case .value(let value): template.editIPTC(field, value: .text(value))
            case .clear, .unsupported: break
            }
        })
        return Picker(field.title, selection: selection) {
            Text("Leave As Is").tag(MarkSelection.leaveAsIs)
            ForEach(choices) { choice in
                Text(choice.label).tag(MarkSelection.value(choice.value))
            }
            switch selection.wrappedValue {
            case .clear:
                Text("Clear").tag(MarkSelection.clear)
            case .unsupported:
                Text("Unsupported Value").tag(MarkSelection.unsupported)
            case .value(let value) where !choices.contains(where: { $0.value == value }):
                Text(verbatim: value.isEmpty ? "Empty Value" : value).tag(MarkSelection.value(value))
            default:
                EmptyView()
            }
        }
    }
}

struct CaptionTemplateSummary {
    let reviewMarkCount: Int
    let moreIPTCCount: Int
    let reviewMarkValues: [String]
    let clearedFields: [String]
    let dateCreatedSource: XMPDateCreatedSource?
    let hasTemplateVariables: Bool

    init(_ patch: XMPPatch) {
        var markCount = 0
        var values: [String] = []
        var clears: [String] = []
        for (field, change) in [
            ("Caption", patch.caption), ("Headline", patch.headline), ("Creator", patch.creator),
            ("Credit", patch.credit), ("Copyright", patch.copyright)
        ] where Self.clearsText(change) {
            clears.append(field)
        }
        if patch.keywords == .clear || patch.keywords == .replace([]) { clears.append("Keywords") }

        if patch.rating != .unchanged { markCount += 1 }
        switch patch.rating {
        case .set(let rating):
            let value = rating == 0 ? "Unrated" : "\(rating) \(rating == 1 ? "star" : "stars")"
            values.append("rating to \(value)")
        case .clear:
            clears.append("Rating")
        case .unchanged:
            break
        }
        for (field, name, choices) in [
            (IPTCField.photoMechanicColorClass, "color class", PhotoMechanicMarkChoice.colorClasses),
            (.photoMechanicTag, "tag", PhotoMechanicMarkChoice.tags)
        ] {
            guard let change = patch.iptc[field], change != .unchanged else { continue }
            markCount += 1
            if case .set(.text(let value)) = change, !value.isEmpty {
                let label = choices.first(where: { $0.value == value })?.label ?? Self.shortValue(value)
                values.append("\(name) to \(label)")
            }
        }
        if patch.label != .unchanged { markCount += 1 }
        if Self.clearsText(patch.label) { clears.append("XMP Label") }
        else if case .set(let label) = patch.label { values.append("XMP Label to \(Self.shortValue(label))") }

        let iptc = patch.iptc
        for field in IPTCField.allCases {
            if let change = iptc[field], Self.clearsIPTC(change) { clears.append(field.title) }
        }
        reviewMarkCount = markCount
        reviewMarkValues = values
        clearedFields = clears
        dateCreatedSource = patch.dateCreatedSource
        hasTemplateVariables = patch.hasTemplateVariables
        var activeFields = Set(iptc.keys).union(patch.iptcAppends.keys)
        if dateCreatedSource != nil { activeFields.insert(.dateCreated) }
        moreIPTCCount = activeFields.filter {
            $0.group != .review && $0 != .hierarchicalKeywords
        }.count
    }

    var confirmationDetails: [String] {
        var details: [String] = []
        if !reviewMarkValues.isEmpty {
            details.append("Set " + reviewMarkValues.joined(separator: ", ") + ".")
        }
        switch dateCreatedSource {
        case .captureTime:
            details.append("Set Date Created from each frame’s capture time. Frames without a capture time keep their Date Created.")
        case .fixedDay(let day):
            details.append("Set the Date Created day to \(day) and keep each frame’s available time of day.")
        case .today:
            details.append("Use today’s local date for Date Created and keep each frame’s available time of day.")
        case nil:
            break
        }
        if hasTemplateVariables {
            details.append("Expand Photo Mechanic variables separately for each frame.")
        }
        if !clearedFields.isEmpty {
            let shown = clearedFields.prefix(5)
            let remaining = clearedFields.count - shown.count
            var names = shown.joined(separator: ", ")
            if remaining > 0 { names += " and \(remaining) more" }
            details.append("Clear " + names + ".")
        }
        return details
    }

    private static func clearsText(_ change: XMPChange<String>) -> Bool {
        change == .clear || change == .set("")
    }

    private static func clearsIPTC(_ change: XMPChange<IPTCValue>) -> Bool {
        switch change {
        case .clear: true
        case .set(.text(let text)): text.isEmpty
        case .set(.list(let entries)): entries.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        case .set(.records(let entries)): entries.allSatisfy { $0.fields.isEmpty }
        case .unchanged: false
        }
    }

    private static func shortValue(_ value: String) -> String {
        let oneLine = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        let prefix = oneLine.prefix(40)
        return prefix.count == oneLine.count ? String(prefix) : String(prefix) + "…"
    }
}

private struct IPTCDisclosureGroup<Content: View>: View {
    let title: String
    let activeOperations: Int
    let content: () -> Content
    @State private var expanded = false

    init(_ title: String, activeOperations: Int = 0, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.activeOperations = activeOperations
        self.content = content
    }

    var body: some View {
        DisclosureGroup(disclosureTitle, isExpanded: $expanded) {
            if expanded { content() }
        }
    }

    private var disclosureTitle: String {
        guard !expanded, activeOperations > 0 else { return title }
        return "\(title) (\(activeOperations) \(activeOperations == 1 ? "change" : "changes"))"
    }
}
